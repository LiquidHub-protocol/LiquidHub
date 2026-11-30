// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

interface IAuthorEscrowActivation {
    function startAuthorCoverage() external;
}
import {MerkleProof} from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {FactoryTypes as F, IPoolSuiteValidator} from "./FactoryTypes.sol";
import {NativeV3Dossier} from "./NativeV3Dossier.sol";

interface IInstallationVault {
    function setRangeManager(address manager) external;
    function setEmergencySafe(address safe) external;
    function setBotModule(address module) external;
    function setHedgeManager(address hedge) external;
    function setMaxDepositUsd(uint256 maximum) external;
    function setDnDepositParams(uint16 drift, uint256 dust, uint256 maximum, uint256 refundDelay) external;
    function setDepositMaxCacheAge(uint256 age) external;
    function setDepositRefundDelay(uint256 delay) external;
    function authorizeExecutorOnRangeManager(address actor, bool authorized) external;
    function executeSafetyAdjustment(bytes calldata data) external returns (bytes memory);
    function installEngineDepositorVoting(address voting, uint32[12] calldata bounds, bool stable) external;
    function finalizeFactoryInstallation(address safe) external;
}

interface IInstallationPause {
    function bindVault(address vault) external;
    function setMaxPoolTvlUsd(uint64 capUsd) external;
    function installGovernance(address, address, address, address, address) external;
    function installMarketRiskGate(address gate, bytes calldata config) external;
}

interface IInstallationHedge {
    function installFromFactory(
        address[4] calldata addrs,
        uint16[4] calldata params,
        address voting,
        uint16 criticalBps,
        uint32 cooldown
    ) external;
}

interface IInstallationTreasury {
    function installApprovedSource(bytes32 instanceId, address factory) external;
}



interface ICoreDependencyValidator {
    function dependencyRegistry() external view returns (address);
}

/// @notice Deterministic one-instance construction workspace. CREATE2 fixes the
/// workspace; native components use sequential CREATE so constructors may bind
/// to known future addresses without circular CREATE2 initcode hashes.
/// @dev Only the admitted factory can advance this exact suite. No calldata relay.
contract PoolSuiteInstaller {
    address public immutable factory;
    IPoolSuiteValidator public immutable validator;
    bytes32 public immutable templateRoot;
    G.Profile public immutable profile;
    bytes public configuration;
    uint8 public nextComponent;
    bool public configured;
    address[7] public components;
    error Unauthorized();
    error InvalidComponent();
    event ComponentCreated(uint8 indexed index, address indexed component, bytes32 creationCodeHash);
    event SuiteConfigured(address indexed vault);

    constructor(
        IPoolSuiteValidator validator_,
        bytes32 templateRoot_,
        G.Profile profile_,
        bytes memory configuration_
    ) {
        factory = msg.sender;
        validator = validator_;
        templateRoot = templateRoot_;
        profile = profile_;
        configuration = configuration_;
    }
    modifier onlyFactory() {
        if (msg.sender != factory) revert Unauthorized();
        _;
    }

    function componentCount() public view returns (uint8) {
        return profile == G.Profile.DN ? 7 : 6;
    }

    function predictComponent(uint8 index) public view returns (address) {
        if (index >= componentCount()) revert InvalidComponent();
        return F.predictedComponent(address(this), index+1);
    }

    function deployNext(bytes calldata creationCode, bytes32[] calldata proof)
        external
        onlyFactory
        returns (address component)
    {
        uint8 index = nextComponent;
        if (configured || index >= componentCount() || creationCode.length == 0) revert InvalidComponent();
        bytes32 codeHash = keccak256(creationCode);
        bytes32 leaf = keccak256(abi.encode(index, codeHash, validator.argumentSchema(profile, index)));
        if (!MerkleProof.verifyCalldata(proof, templateRoot, leaf)) revert InvalidComponent();
        bytes memory arguments = validator.expectedArguments(configuration, address(this), profile, index);
        bytes memory initCode = bytes.concat(creationCode, arguments);
        if (initCode.length > 49152) revert InvalidComponent();
        assembly ("memory-safe") { component := create(0, add(initCode, 32), mload(initCode)) }
        if (component == address(0) || component.code.length == 0 || component != F.predictedComponent(address(this), index + 1)) {
            revert InvalidComponent();
        }
        components[index] = component;
        nextComponent = index + 1;
        emit ComponentCreated(index, component, codeHash);
    }

    function suite() public view returns (F.Suite memory s) {
        s.pause = components[0];
        s.vault = components[1];
        s.rangeManager = components[2];
        uint8 offset = profile == G.Profile.DN ? 1 : 0;
        if (offset != 0) s.hedge = components[3];
        s.engine = components[3 + offset];
        s.module = components[4 + offset];
        s.rebate = components[5 + offset];
    }

    function configure() external onlyFactory {
        if (configured || nextComponent != componentCount()) revert InvalidComponent();
        bytes memory raw = configuration;
        F.PoolConfig memory c = abi.decode(raw, (F.PoolConfig));
        F.ChainBindings memory b = validator.chainBindings();
        address localSafe = b.localCompanySafe == address(0) ? b.founder : b.localCompanySafe;
        F.Suite memory s = suite();
        IInstallationVault v = IInstallationVault(s.vault);
        v.setEmergencySafe(localSafe);
        v.setRangeManager(s.rangeManager);
        v.setBotModule(s.module);
        if (profile == G.Profile.DN) {
            v.setDnDepositParams(NativeV3Dossier.DN_POST_DEPOSIT_MAX_DRIFT_BPS, 50e8, c.maxDepositUsdE8, c.refundDelay);
        } else {
            v.setMaxDepositUsd(c.maxDepositUsdE8);
            v.setDepositRefundDelay(c.refundDelay);
        }
        v.setDepositMaxCacheAge(c.depositMaxCacheAge);
        if (s.hedge != address(0)) v.setHedgeManager(s.hedge);
        v.executeSafetyAdjustment(abi.encodeWithSignature("setSafeAddress(address)", localSafe));
        v.authorizeExecutorOnRangeManager(s.module, true);
        v.executeSafetyAdjustment(abi.encodeWithSignature("setStrategyEngine(address,address)", s.engine, s.module));
        // configurePriceFeeds immediately validates a price cache. Install
        // the approved heartbeat policy first, so it uses these bounds rather
        // than the unconfigured one-hour default (e.g. a daily USD feed).
        v.executeSafetyAdjustment(
            abi.encodeWithSignature("setOracleParams(uint16,uint32,uint32)", NativeV3Dossier.INITIAL_ORACLE_DEVIATION_BPS, c.maxAge0, c.maxAge1)
        );
        v.executeSafetyAdjustment(
            abi.encodeWithSignature("configurePriceFeeds(address,address,address)", c.feed0, c.feed1, b.nativeUsdFeed)
        );
        if (c.liquidityRoutes.length != 0) {
            // The native RangeManager validates the pair, venues and bounds before sealing.
            v.executeSafetyAdjustment(abi.encodeWithSignature("configureLiquidityRoutes(bytes)", c.liquidityRoutes));
        }
        v.installEngineDepositorVoting(b.voting, c.stableVotingBounds, profile == G.Profile.STABLE);
        IInstallationPause(s.pause).bindVault(s.vault);
        IInstallationPause(s.pause).setMaxPoolTvlUsd(c.maxPoolTvlUsd);
        IInstallationPause(s.pause).installGovernance(b.governance, b.registry, b.voting, b.exposure, s.rebate);
        IInstallationPause(s.pause).installMarketRiskGate(address(validator), raw);
        if (s.hedge != address(0)) {
            address[4] memory addresses_ = [s.rangeManager, b.treasury, b.positionManager, c.dexPool];
            IInstallationHedge(s.hedge)
                .installFromFactory(addresses_, c.hedgeParameters, b.voting, c.hedgeCriticalBps, c.hedgeAdjustCooldown);
        }
        // One prepared source, immutable actor and asset routes; no owner role.
        IInstallationTreasury(b.treasury).installApprovedSource(c.instanceId, factory);
        // The validated native configuration reserves a zero operator for a member dossier.
        if (c.botOperator == address(0)) {
            IAuthorEscrowActivation(s.rebate).startAuthorCoverage();
        }
        v.finalizeFactoryInstallation(localSafe);
        if (!validator.validateInstallation(raw, s, profile, true)) revert InvalidComponent();
        configured = true;
        emit SuiteConfigured(s.vault);
    }
}

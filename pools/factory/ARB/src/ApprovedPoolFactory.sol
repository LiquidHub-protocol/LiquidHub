// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {FactoryTypes as F, IPoolSuiteValidator} from "./FactoryTypes.sol";
import {PoolSuiteInstaller} from "./PoolSuiteInstaller.sol";
import {PoolAuthorTerms} from "liquidhub-governance/PoolAuthorTerms.sol";

interface IFactoryGovernanceFinalizer {
    function finalizeApprovedInstallation(
        bytes32 instanceId,
        address vault,
        address engine,
        address hedge,
        bytes32 protocolId,
        uint32 interfaceVersion
    ) external;
}

/// @notice Public native-suite creation for individually adopted configurations.
/// Family publication follows the founder lane or the received constitutional
/// governance lane. Creation-code prefixes and constructor arguments are checked by
/// its immutable received validator. No signature or membership per executor.
contract ApprovedPoolFactory is ReentrancyGuard {
    function familyVersion()external pure returns(bytes32){return keccak256("LIQUIDHUB_NATIVE_V3_FACTORY_V1");}
    bytes32 public protocolId = bytes32("UNISWAP_V3");
    address public immutable publisher;
    bool public protocolFrozen;
    address public immutable governance;
    address public immutable founder;
    IPoolCatalogue public immutable catalogue;
    mapping(bytes32 => address) public installers;
    mapping(bytes32 => bytes32) public configurationHashes;
    error InvalidAuthorization();
    event InstallationStarted(bytes32 indexed instanceId, address indexed installer, address indexed firstComponent);
    event InstallationAdvanced(bytes32 indexed instanceId, uint8 nextComponent, address component);
    event AuthorKeeperReady(bytes32 indexed configurationHash, address indexed keeper, uint64 observedAt);

    /// The digest identifies a public capability report. Private endpoint URLs never enter calldata.
    event PoolRpcCoverageAttested(bytes32 indexed configurationHash, bytes32 indexed reportDigest, uint8 traceSources);

    // Index the first publication so receivers need only one bounded log query.
    mapping(bytes32 => uint256) public rpcReportBlock;
    event PublicRpcReport(bytes32 indexed digest, bytes report);

    /// Paid on the target chain by the operator, bound to the exact voted bytes.
    function attestKeeper(bytes calldata configuration, bytes calldata publicReport, uint8 traceSources) external {
        if (publicReport.length == 0 || publicReport.length > 2048 || traceSources < 2 || traceSources > 3) revert InvalidAuthorization();
        PoolAuthorTerms.Terms memory t = PoolAuthorTerms.read(configuration);
        if (msg.sender != t.keeper || msg.sender.balance < t.nativeGasBudget
            || t.nativeGasBudget < 1_000_000 * block.basefee) revert InvalidAuthorization();
        bytes32 hash = keccak256(configuration);
        bytes32 reportDigest = keccak256(publicReport);
        if (rpcReportBlock[reportDigest] == 0) {
            rpcReportBlock[reportDigest] = block.number;
            emit PublicRpcReport(reportDigest, publicReport);
        }
        bytes32 slot = PoolAuthorTerms.proofSlot(hash, msg.sender, reportDigest);
        assembly ("memory-safe") { sstore(slot, timestamp()) }
        emit PoolRpcCoverageAttested(hash, reportDigest, traceSources);
        emit AuthorKeeperReady(hash, msg.sender, uint64(block.timestamp));
    }

    function keeperObservation(bytes32 configurationHash, address keeper, bytes32 reportDigest) public view returns (uint256 observed) {
        bytes32 slot = PoolAuthorTerms.proofSlot(configurationHash, keeper, reportDigest);
        assembly ("memory-safe") { observed := sload(slot) }
    }
    event InstallationCompleted(
        bytes32 indexed instanceId, address indexed vault, address indexed engine, address hedge
    );

    constructor(address governance_, address founder_, IPoolCatalogue catalogue_) {
        require(governance_.code.length != 0 && founder_ != address(0) && address(catalogue_).code.length != 0);
        governance = governance_;
        founder = founder_;
        catalogue = catalogue_;
        publisher=msg.sender;
    }

    function configureProtocol(bytes32 id)external{
        if(msg.sender!=publisher||protocolFrozen||id==0)revert InvalidAuthorization();
        protocolId=id;protocolFrozen=true;
    }

    function start(bytes32 id, bytes calldata configuration, bytes calldata firstCreationCode, bytes32[] calldata proof)
        external
        nonReentrant
        returns (address installer)
    {
        protocolFrozen=true;
        G.InstanceAuthorization memory a = catalogue.assertCanStart(id);
        (G.ModelPublication memory p,,) = catalogue.model(a.request.modelId);
        if (
            installers[id] != address(0) || p.factory != address(this) || p.factoryCodeHash != address(this).codehash
                || p.protocolId != protocolId
                || p.validator.codehash != p.validatorCodeHash
                || keccak256(configuration) != a.request.configurationHash
        ) revert InvalidAuthorization();
        IPoolSuiteValidator v = IPoolSuiteValidator(p.validator);
        (bytes32 instanceId, bytes32 modelId, uint24 fee, bytes32 evidence, bytes32 economics) =
            v.configurationSummary(configuration);
        F.ChainBindings memory bindings = v.chainBindings();
        if (
            instanceId != id || modelId != a.request.modelId || fee != a.request.dexFeePips
                || evidence != a.request.evidenceDigest || bindings.governance != governance || bindings.founder != founder
                || (block.chainid == 42161 && bindings.localCompanySafe != founder)
                || p.configurationDomain != v.configurationDomain() || a.request.economicHash != economics
                || v.protocolId() != protocolId
        ) revert InvalidAuthorization();
        v.validateConfiguration(configuration, p.profile);
        bytes memory initCode = _installerCode(v, p.templateRoot, p.profile, configuration);
        assembly ("memory-safe") { installer := create2(0,add(initCode,32),mload(initCode),id) }
        if (installer == address(0)) revert InvalidAuthorization();
        installers[id] = installer;
        configurationHashes[id] = a.request.configurationHash;
        address first = PoolSuiteInstaller(installer).deployNext(firstCreationCode, proof);
        catalogue.reserve(id, bytes32(uint256(uint160(installer))), first);
        emit InstallationStarted(id, installer, first);
    }

    function advance(bytes32 id, bytes calldata creationCode, bytes32[] calldata proof)
        external
        nonReentrant
        returns (address component)
    {
        catalogue.assertCanContinue(id);
        PoolSuiteInstaller s = PoolSuiteInstaller(installers[id]);
        if (address(s) == address(0)) revert InvalidAuthorization();
        component = s.deployNext(creationCode, proof);
        emit InstallationAdvanced(id, s.nextComponent(), component);
    }

    function finish(bytes32 id) external nonReentrant {
        G.InstanceAuthorization memory a = catalogue.assertCanContinue(id);
        PoolSuiteInstaller s = PoolSuiteInstaller(installers[id]);
        if (address(s) == address(0)) revert InvalidAuthorization();
        // configure() enforces a complete, still unconfigured suite before any change.
        bytes memory configuration = s.configuration();
        PoolAuthorTerms.Terms memory t = PoolAuthorTerms.read(configuration);
        if ((t.keeper == address(0)) != (a.request.rpcReportDigest == 0)) revert InvalidAuthorization();
        if (t.keeper != address(0)) {
            PoolAuthorTerms.requireFresh(keeperObservation(configurationHashes[id], t.keeper, a.request.rpcReportDigest));
            if (t.keeper.balance < t.nativeGasBudget) revert InvalidAuthorization();
        }
        // Includes route/source installation, safe ownership, five bounded local
        // voting bindings and irreversible seals, all before public activation.
        s.validator().validateConfiguration(configuration, s.profile());
        s.configure();
        F.Suite memory suite = s.suite();
        catalogue.activate(id, suite.vault, a.request.installationHash);
        IFactoryGovernanceFinalizer(governance)
            .finalizeApprovedInstallation(id, suite.vault, suite.engine, suite.hedge, protocolId, 1);
        emit InstallationCompleted(id, suite.vault, suite.engine, suite.hedge);
    }

    function verifyFirstComponent(bytes32 id, bytes32 suiteId, address first) external view returns (bool) {
        address workspace = installers[id];
        return workspace != address(0) && suiteId == bytes32(uint256(uint160(workspace)))
            && PoolSuiteInstaller(workspace).nextComponent() == 1
            && PoolSuiteInstaller(workspace).components(0) == first
            && first == F.predictedComponent(workspace, 1);
    }

    function predictedVault(bytes32 id, bytes32 suiteId) external view returns (address) {
        address workspace=installers[id];
        if(workspace==address(0)||suiteId!=bytes32(uint256(uint160(workspace))))revert InvalidAuthorization();
        return F.predictedComponent(workspace, 2);
    }

    function verifyInstallation(bytes32 id, address vault, bytes32 installationHash) external view returns (bool) {
        PoolSuiteInstaller s = PoolSuiteInstaller(installers[id]);
        if (address(s) == address(0) || !s.configured()) return false;
        G.InstanceAuthorization memory a = catalogue.authorization(id);
        F.Suite memory suite = s.suite();
        if (a.request.installationHash != installationHash || suite.vault != vault) return false;
        // Identity includes every concrete component, its template/validator
        // provenance and the complete approved configuration, not a display id.
        return installationHash == _digest(id, suite);
    }

    function installationDigest(bytes32 id) public view returns (bytes32) {
        address workspace = installers[id];
        if (workspace == address(0)) return bytes32(0);
        return _digest(id, PoolSuiteInstaller(workspace).suite());
    }

    function _digest(bytes32 id, F.Suite memory suite) private view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), id, configurationHashes[id], suite));
    }

    function previewInstallationHash(bytes32 id, IPoolSuiteValidator validator, bytes32 root, G.Profile profile, bytes calldata raw)
        external view returns (bytes32) {
        return F.predictedInstallationHash(block.chainid, address(this), id, keccak256(raw), predictedInstaller(id,validator,root,profile,raw),profile);
    }

    function predictedInstaller(
        bytes32 id,
        IPoolSuiteValidator validator,
        bytes32 root,
        G.Profile profile,
        bytes calldata configuration
    ) public view returns (address) {
        bytes32 hash = keccak256(_installerCode(validator,root,profile,configuration));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), id, hash)))));
    }

    function _installerCode(IPoolSuiteValidator validator,bytes32 root,G.Profile profile,bytes calldata configuration)
        private pure returns (bytes memory) {
        return bytes.concat(type(PoolSuiteInstaller).creationCode,abi.encode(validator,root,profile,configuration));
    }

    function isPreparingSource(bytes32 id, address vault) external view returns (bool) {
        PoolSuiteInstaller s = PoolSuiteInstaller(installers[id]);
        if (address(s) == address(0)) return false;
        G.InstanceAuthorization memory a = catalogue.authorization(id);
        if (
            a.state != G.InstanceState.Installing || a.request.configurationHash != configurationHashes[id]
                || s.nextComponent() != s.componentCount() || s.suite().vault != vault || s.configured()
        ) return false;
        return s.validator().validateInstallation(s.configuration(), s.suite(), s.profile(), false);
    }

    function sourceActors(bytes32 id)
        external
        view
        returns (address vault, address rangeManager, address engine, address module, address hedge)
    {
        F.Suite memory s = PoolSuiteInstaller(installers[id]).suite();
        return (s.vault, s.rangeManager, s.engine, s.module, s.hedge);
    }

    function sourceRebate(bytes32 id) external view returns (address) {
        return PoolSuiteInstaller(installers[id]).suite().rebate;
    }

    /// Only the two immutable asset policies from the approved configuration are exposed.
    /// The final word selects the Treasury getter and the asset. The tuple decoder
    /// still validates every dynamic field it reads.
    function decodeSource(F.PoolConfig calldata c) external pure {
        uint256 query;
        assembly ("memory-safe") { query := calldataload(sub(calldatasize(),32)) }
        bytes memory result;
        if (query == 4) {
            result = abi.encode(c.token0, c.token1);
        } else if (query < 2) {
            result = query == 0
                ? abi.encode(c.token0,c.feed0,c.maxAge0,c.token0Route)
                : abi.encode(c.token1,c.feed1,c.maxAge1,c.token1Route);
        } else {
            if (query > 3) revert InvalidAuthorization();
            uint256 i = query - 2;
            result = abi.encode(c.conversionMaxInput[i],c.conversionMinUsdc[i],c.conversionCooldown[i],c.conversionSlippageBps[i]);
        }
        assembly ("memory-safe") { return(add(result,32),mload(result)) }
    }

    function _source(PoolSuiteInstaller installer, uint256 query) private view returns (bytes memory result) {
        bool ok;
        (ok,result) = address(this).staticcall(bytes.concat(this.decodeSource.selector,installer.configuration(),bytes32(query)));
        if (!ok) revert InvalidAuthorization();
    }

    function sourceInstallationAssets(bytes32 id) external view returns (address,address,address) {
        PoolSuiteInstaller installer = PoolSuiteInstaller(installers[id]);
        (address first,address second) = abi.decode(_source(installer,4),(address,address));
        return (installer.components(2),first,second);
    }

    function sourceAsset(bytes32 id, uint8 index) external view returns (address,address,uint32,bytes memory) {
        if (index > 1) revert InvalidAuthorization();
        bytes memory result = _source(PoolSuiteInstaller(installers[id]),index);
        assembly ("memory-safe") { return(add(result,32),mload(result)) }
    }

    function sourceAssetLimits(bytes32 id, uint8 index) external view returns (uint256,uint256,uint64,uint16) {
        if (index > 1) revert InvalidAuthorization();
        bytes memory result = _source(PoolSuiteInstaller(installers[id]),uint256(index)+2);
        assembly ("memory-safe") { return(add(result,32),mload(result)) }
    }
}

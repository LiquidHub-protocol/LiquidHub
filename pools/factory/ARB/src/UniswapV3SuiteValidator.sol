// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {PoolDependencyRotation} from "./PoolDependencyRotation.sol";
import {PoolAuthorTerms} from "liquidhub-governance/PoolAuthorTerms.sol";
import {NativeV3Dossier} from "./NativeV3Dossier.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {MerkleProof} from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {FactoryTypes as F, IPoolSuiteValidator} from "./FactoryTypes.sol";
import {PoolSuiteInstaller} from "./PoolSuiteInstaller.sol";
import {UniswapV3MarketRisk} from "./UniswapV3MarketRisk.sol";
import {LiquidityRoutes} from "standard/interfaces/ILiquidityRoutes.sol";

interface IV3RouterBinding {function factory()external view returns(address);}
interface IV3FactoryBinding {
    function getPool(address, address, uint24) external view returns (address);
}

interface IV3PeripheryBinding {
    function factory() external view returns (address);
}

interface IAaveAddressesProviderBinding {
    function getPool() external view returns (address);
}

interface IAavePoolProviderBinding {
    function ADDRESSES_PROVIDER() external view returns (address);
}
interface IAssetAdmissionRegistry {
    function admittedDependencies(bytes32 key) external view returns (bool);
    function externalDependenciesApproved(bytes32 protocolId, bytes calldata descriptor) external view returns (bool);
}

interface IUsdFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function underlyingFeed() external view returns (address);
    function sequencerUptimeFeed() external view returns (address);
    function gracePeriod() external view returns (uint256);
}

interface IInstanceBindings {
    function owner() external view returns (address);
    function rangeManager() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function treasuryAddress() external view returns (address);
    function pauseController() external view returns (address);
    function emergencySafe() external view returns (address);
    function commissionRate() external view returns (uint256);
    function minDepositUSD() external view returns (uint256);
    function maxDepositUsd() external view returns (uint256);
    function dnMaxDepositUsd() external view returns (uint256);
    function dnPostCheckMaxDriftBps() external view returns (uint16);
    function installationSealed() external view returns (bool);
    function technicalGovernance() external view returns (address);
    function depositorVoting() external view returns (address);
    function governanceExposureJournal() external view returns (address);
    function feeRebate() external view returns (address);
    function totalShares() external view returns (uint256);
}

interface IEngineBinding {
    function owner() external view returns (address);
    function rangeManager() external view returns (address);
    function hedgeManager() external view returns (address);
    function profile() external view returns (uint8);
    function depositorVoting() external view returns (address);
}

interface IRangeBinding {
    function owner() external view returns (address);
    function vault() external view returns (address);
    function pool() external view returns (address);
    function strategyEngine() external view returns (address);
    function protocolBotAddress() external view returns (address);
    function oracleFeeds() external view returns (address, address);
}

interface ITreasuryNativeBinding {
    function swapRouter()external view returns(address);
    function conversionRouters(address)external view returns(address);
    function wrappedNative() external view returns (address);
    function swapFeeds(address token) external view returns (address);
    function assetSealed(address token) external view returns (bool);
}

interface IPauseRiskBinding {
    function modelCapacityUsd() external view returns (uint64);
    function maxPoolTvlUsd() external view returns (uint64);
    function marketRiskGate() external view returns (address);
    function marketRiskConfiguration() external view returns (bytes memory);
}

interface IModuleBinding {
    function safe() external view returns (address);
    function owner() external view returns (address);
    function vault() external view returns (address);
    function strategyEngine() external view returns (address);
    function directExecution() external view returns (bool);
}

interface IHedgeBinding {
    function safe() external view returns (address);
    function vault() external view returns (address);
    function pool() external view returns (address);
    function installationSealed() external view returns (bool);
    function depositorVoting() external view returns (address);
    function adjustHedgeBps() external view returns (uint16);
    function criticalHedgeBps() external view returns (uint16);
    function hedgeAdjustCooldown() external view returns (uint32);
}

/// @notice Constructor schemas and funds-critical binding/risk checks for the
/// received native Standard/DN V3 families. Governed publications are separately
/// checked by the constitutional registry; candidate initcode alone grants no rights.
contract UniswapV3SuiteValidator is IPoolSuiteValidator {
    bytes32 public protocolId = bytes32("UNISWAP_V3");
    // Internal one-time publication latch; no unused public ABI getter.
    bool private protocolFrozen;
    F.ChainBindings private _bindings;
    bytes32 public immutable usdFeedsRoot;
    bytes32 public immutable stablePairsRoot;
    bytes32 public immutable configurationDomain;
    address public immutable sequencerFeed;
    address public immutable approvedAaveProvider;
    address public immutable approvedAavePool;
    bytes32 public immutable approvedVenuesHash;
    mapping(bytes32 => bool) public approvedVenues;
    struct ExternalRouteEnvelope {
        uint64 maxMarketCapitalUsd;
        uint32 maxSwapUsd;
        uint16 maxExternalTvlBps;
    }
    mapping(bytes32 => ExternalRouteEnvelope) public externalRouteEnvelopes;
    address public companyRunner;
    address public pendingCompanyRunner;
    event CompanyRunnerNominated(address indexed nominee);
    event CompanyRunnerAccepted(address indexed runner);

    /// Used only when constructing a new member pool. Existing modules retain independent Safe recovery.
    function nominateCompanyRunner(address nominee) external {
        if (msg.sender != _localSafe()) revert InvalidConfiguration();
        delete companyRunner;
        pendingCompanyRunner = nominee;
        emit CompanyRunnerNominated(nominee);
    }

    function acceptCompanyRunner() external {
        if (msg.sender != pendingCompanyRunner) revert InvalidConfiguration();
        delete pendingCompanyRunner;
        companyRunner = msg.sender;
        emit CompanyRunnerAccepted(msg.sender);
    }

    UniswapV3MarketRisk public immutable marketRisk;
    PoolDependencyRotation public immutable dependencyRotation;
    address private immutable publisher;
    IAssetAdmissionRegistry public dependencyRegistry;
    error InvalidConfiguration();
    error UnsupportedDNCollateral();
    error InvalidInstallation();
    event ExternalRouteEnvelopeSet(bytes32 indexed venue, uint24 indexed primaryFee, uint64 maxMarketCapitalUsd, uint32 maxSwapUsd, uint16 maxExternalTvlBps, bytes32 evidenceDigest);

    constructor(
        F.ChainBindings memory b,
        bytes32 feedRoot,
        bytes32 stableRoot,
        address sequencer,
        UniswapV3MarketRisk risk,
        address aaveProvider,
        address aavePool,
        bytes32[] memory venueLeaves
    ) {
        publisher = msg.sender;
        if (block.chainid == 42161) {
            require(b.localCompanySafe != address(0) && b.localCompanySafe == b.founder, "Arbitrum factory Safe mismatch");
        }
        require(
            b.founder != address(0) && b.governance.code.length != 0 && b.registry.code.length != 0
                && b.voting.code.length != 0 && b.exposure.code.length != 0 && b.treasury.code.length != 0
                && b.uniswapFactory.code.length != 0 && b.positionManager.code.length != 0
                && b.swapRouter.code.length != 0 && b.settlementUsdc.code.length != 0
                && b.nativeUsdFeed.code.length != 0 && (sequencer == address(0) || sequencer.code.length != 0) && feedRoot != bytes32(0)
                && address(risk).code.length != 0
                && (aaveProvider == address(0)) == (aavePool == address(0))
                && (aaveProvider == address(0) || (aaveProvider.code.length != 0 && aavePool.code.length != 0))
        );
        require(risk.registry() == b.registry, "Market registry mismatch");
        for (uint256 i; i < venueLeaves.length; ++i) {
            bytes32 leaf = venueLeaves[i];
            require(leaf != bytes32(0) && !approvedVenues[leaf], "Duplicate venue identity");
            approvedVenues[leaf] = true;
        }
        _bindings = b;
        usdFeedsRoot = feedRoot;
        stablePairsRoot = stableRoot;
        sequencerFeed = sequencer;
        approvedAaveProvider = aaveProvider;
        approvedAavePool = aavePool;
        approvedVenuesHash = keccak256(abi.encode(venueLeaves));
        marketRisk = risk;
        dependencyRotation = new PoolDependencyRotation();
        configurationDomain = keccak256(
            abi.encode(
                "LIQUIDHUB_NATIVE_V3_V3",
                block.chainid,
                b,
                feedRoot,
                stableRoot,
                sequencer,
                address(risk),
                address(risk).codehash,
                aaveProvider,
                aavePool,
                approvedVenuesHash
            )
        );
    }

    function configureDependencyRegistry(IAssetAdmissionRegistry registry_) external {
        if (msg.sender != publisher || address(dependencyRegistry) != address(0)
            || address(registry_).code.length == 0) revert InvalidConfiguration();
        dependencyRegistry = registry_;
        protocolFrozen=true;
    }

    function configureProtocol(bytes32 id)external{
        if(msg.sender!=publisher||protocolFrozen||id==0)revert InvalidConfiguration();
        protocolId=id;protocolFrozen=true;
    }

    /// @notice Reproducible exact dependency descriptor; no mutable allowlist
    /// can rewrite an installed pool. Pool-specific risk/calibration stays in c.
    function dependencyDescriptor(F.PoolConfig memory c, G.Profile profile) public view returns (bytes memory) {
        F.ChainBindings storage b = _bindings;
        return abi.encode(G.AssetDependencies("LIQUIDHUB_ASSETS_V1", block.chainid, profile, b.uniswapFactory, b.positionManager,
            b.swapRouter, b.treasury, c.token0, c.token1, c.dexPool, c.feed0, c.feed1, c.maxAge0, c.maxAge1,
            c.fee, c.decimals0, c.decimals1, c.aavePool, c.aTokenCollateral, c.variableDebtVolatile,
            c.token0Route, c.token1Route, c.liquidityRoutes));
    }

    function dependencyDescriptor(bytes calldata raw, G.Profile profile) external view returns (bytes memory) {
        return dependencyDescriptor(abi.decode(raw, (F.PoolConfig)), profile);
    }

    function _localSafe() private view returns (address) { return _bindings.localCompanySafe == address(0) ? _bindings.founder : _bindings.localCompanySafe; }

    /// @notice Qualify aggregate capital for one canonical primary V3 market and exact external venue
    /// identity. Route addresses alone are not evidence of available exit depth.
    /// A zero ceiling suspends the external capacity qualification; ordinary
    /// primary Uniswap depth remains available for new deposits.
    function setExternalRouteEnvelope(
        address token0, address token1, uint24 primaryFee, bytes calldata encodedRoutes,
        uint64 maxMarketCapitalUsd, uint32 maxSwapUsd, uint16 maxExternalTvlBps, bytes32 evidenceDigest
    ) external {
        if (msg.sender != _localSafe() || token0 >= token1 || evidenceDigest == bytes32(0)) revert InvalidConfiguration();
        bytes32 venue = routeCapacityKey(token0, token1, primaryFee, encodedRoutes);
        if (venueLeaf(token0, token1, encodedRoutes) == bytes32(0) || maxMarketCapitalUsd > 1_000_000_000
            || (maxMarketCapitalUsd != 0 && (maxSwapUsd == 0 || maxExternalTvlBps == 0 || maxExternalTvlBps > 10_000
                || IV3FactoryBinding(_bindings.uniswapFactory).getPool(token0, token1, primaryFee).code.length == 0)))
            revert InvalidConfiguration();
        externalRouteEnvelopes[venue] = ExternalRouteEnvelope(maxMarketCapitalUsd, maxSwapUsd, maxExternalTvlBps);
        emit ExternalRouteEnvelopeSet(venue, primaryFee, maxMarketCapitalUsd, maxSwapUsd, maxExternalTvlBps, evidenceDigest);
    }

    function chainBindings() external view returns (F.ChainBindings memory) {
        return _bindings;
    }

    function economicHash(F.PoolConfig memory c) public view returns (bytes32) {
        return F.economicHash(block.chainid,_bindings.founder,_bindings.treasury,c);
    }

    /// @dev Share the existing full decoder here rather than expanding the factory's embedded installer bytecode.
    function configurationSummary(bytes calldata raw)
        external view returns (bytes32, bytes32, uint24, bytes32, bytes32)
    {
        F.PoolConfig memory c = abi.decode(raw, (F.PoolConfig));
        return (c.instanceId, c.modelId, c.fee, c.calibrationDigest, economicHash(c));
    }

    function dossierConfigurationValid(bytes calldata raw, G.Profile profile) public view returns (bool) {
        F.PoolConfig memory c = abi.decode(raw,(F.PoolConfig));
        F.ChainBindings storage b = _bindings;
        return NativeV3Dossier.poolTerms(c,profile) && NativeV3Dossier.venueTerms(c)
            && IV3PeripheryBinding(b.positionManager).factory()==b.uniswapFactory
            && IV3PeripheryBinding(b.swapRouter).factory()==b.uniswapFactory
            && _oracle(c.feed0) && _oracle(c.feed1)
            && marketRisk.dossierConfigurationValid(raw,profile,b.settlementUsdc,b.uniswapFactory,b.treasury,approvedAaveProvider,approvedAavePool);
    }

    /// @notice Record the exact dossier only after the received native validator has read its destination market.
    function recordDossier(bytes calldata raw,G.Profile profile) external {
        if(!dossierConfigurationValid(raw,profile))revert InvalidConfiguration();
        bytes32 slot=NativeV3Dossier.receiptSlot(keccak256(raw),profile);
        assembly ("memory-safe") { sstore(slot,1) }
    }

    event ProtectionMarketObserved(bytes32 indexed configurationHash, G.Profile profile, uint64 observedAt);

    /// @notice Publish the destination time after rechecking the installed pool and current market.
    function recordProtectionMarket(bytes32 configurationHash, G.Profile profile) external {
        if (msg.sender != address(marketRisk.startupValidation())) revert InvalidConfiguration();
        bytes32 slot = G.protectionMarketSlot(configurationHash, profile);
        assembly ("memory-safe") { sstore(slot, timestamp()) }
        emit ProtectionMarketObserved(configurationHash, profile, uint64(block.timestamp));
    }

    function validateConfiguration(bytes calldata raw, G.Profile profile) external view {
        _validateConfiguration(raw,profile,msg.sender!=address(this));
    }
    /// @notice Dossier preparation may precede a new dependency's Safe approval.
    /// This read never authorizes a ballot, installation or deposit.
    function validateProposalConfiguration(bytes calldata raw, G.Profile profile) external view {
        this.validateConfiguration(raw,profile);
    }
    function _validateConfiguration(bytes calldata raw, G.Profile profile, bool approvalRequired) private view {
        F.PoolConfig memory c = abi.decode(raw, (F.PoolConfig));
        F.ChainBindings storage b = _bindings;
        bool governed = address(dependencyRegistry) != address(0);
        if (governed && approvalRequired) {
            bytes memory descriptor = dependencyDescriptor(c, profile);
            if (!dependencyRegistry.admittedDependencies(keccak256(descriptor))
                || !dependencyRegistry.externalDependenciesApproved(protocolId, descriptor)) revert InvalidConfiguration();
        }
        // This received hedge family shorts token0 only. Token1 must be the
        // canonical settlement stablecoin, otherwise an unhedged volatile leg
        // could be misleadingly labelled delta-neutral. Other collateral
        // families require a separately received validator, not a generic vote.
        if (profile == G.Profile.DN && c.token1 != b.settlementUsdc) revert UnsupportedDNCollateral();
        if (!dossierConfigurationValid(raw,profile)) revert InvalidConfiguration();
        if (c.liquidityRoutes.length != 0) {
            LiquidityRoutes memory routes = abi.decode(c.liquidityRoutes, (LiquidityRoutes));
            if (routes.alternativeFee != 0 && (routes.alternativeFee == c.fee
                || IV3FactoryBinding(b.uniswapFactory).getPool(c.token0,c.token1,routes.alternativeFee).code.length == 0))
                revert InvalidConfiguration();
            bytes32 leaf = venueLeaf(c.token0, c.token1, c.liquidityRoutes);
            if (leaf != bytes32(0) && !governed && !approvedVenues[leaf]) revert InvalidConfiguration();
        }
        if (
            !governed && profile == G.Profile.STABLE
                && (stablePairsRoot == bytes32(0)
                    || !MerkleProof.verify(
                        c.stablePairProof,
                        stablePairsRoot,
                        keccak256(abi.encode(block.chainid, c.token0, c.token1, bytes32("STABLE")))
                    ))
        ) revert InvalidConfiguration();
        if (!governed && (!_receivedFeed(c.token0,c.feed0,c.maxAge0,c.feed0Proof)
            || !_receivedFeed(c.token1,c.feed1,c.maxAge1,c.feed1Proof))) revert InvalidConfiguration();
        _capacity(c, c.maxDepositUsdE8);
    }

    /// @notice Remaining shared USD8 capacity before this deposit, and the prices used to value its queue.
    function validateAdditionalCapital(bytes calldata raw, uint256 incomingUsdE8) external view returns (uint256, uint256, uint256) {
        F.PoolConfig memory c = abi.decode(raw, (F.PoolConfig));
        return _capacity(c, incomingUsdE8);
    }

    function _capacity(F.PoolConfig memory c, uint256 additional) private view returns (uint256, uint256, uint256) {
        uint256 p0 = _price(c.feed0, c.maxAge0);
        uint256 p1 = _price(c.feed1, c.maxAge1);
        (, uint256 capacity, uint256 existing) =
            marketRisk.capacity(c.dexPool, c.token0, c.token1, c.decimals0, c.decimals1, p0, p1);
        // Market quality checks above remain mandatory (history, external LP, TWAP, TVL).
        uint256 allowed = Math.max(capacity / 2, _externalCapacity(c));
        // Both paths include active capital and the entire pending queue of this V3 market.
        if (existing > allowed || additional > allowed - existing) revert InvalidConfiguration();
        return (allowed - existing, p0, p1);
    }

    function _externalCapacity(F.PoolConfig memory c) private view returns (uint256) {
        if (c.liquidityRoutes.length == 0) return 0;
        LiquidityRoutes memory r = abi.decode(c.liquidityRoutes, (LiquidityRoutes));
        if (r.maxExternalSwapUsd == 0 || r.maxExternalTvlBps == 0
            || (r.curve == address(0) && r.fluid == address(0) && r.augustus == address(0))) return 0;
        // An installed governed configuration already passed the role-bound dependency review.
        if (address(dependencyRegistry) == address(0) && !approvedVenues[venueLeaf(c.token0, c.token1, c.liquidityRoutes)]
            && dependencyRotation.reviewedRoute(msg.sender) != keccak256(c.liquidityRoutes))
            return 0;
        ExternalRouteEnvelope storage envelope = externalRouteEnvelopes[routeCapacityKey(c.token0, c.token1, c.fee, c.liquidityRoutes)];
        if (r.maxExternalSwapUsd > envelope.maxSwapUsd || r.maxExternalTvlBps > envelope.maxExternalTvlBps) return 0;
        return uint256(envelope.maxMarketCapitalUsd) * 1e8;
    }

    /// @notice Identity of the external venues approved by the founder-published validator.
    /// Economic limits and canonical Uniswap V3 fee tiers remain per-instance inputs.
    function venueLeaf(address token0, address token1, bytes memory encoded) public view returns (bytes32) {
        return F.venueLeaf(block.chainid,token0,token1,encoded);
    }

    /// @notice Capacity qualification binds the primary V3 fee tier and every route parameter,
    /// including alternate fee tiers and the Velora activation threshold.
    /// The venue approval leaf intentionally has a different, reusable scope.
    function routeCapacityKey(address token0, address token1, uint24 primaryFee, bytes memory encoded) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, _bindings.uniswapFactory, token0, token1, primaryFee, encoded));
    }

    function argumentSchema(G.Profile p, uint8 index) external pure returns (bytes32) {
        return keccak256(abi.encode("LIQUIDHUB_NATIVE_V3_CONSTRUCTOR_V1", p, index));
    }

    function expectedArguments(bytes calldata raw, address suite, G.Profile profile, uint8 index)
        external
        view
        returns (bytes memory)
    {
        F.PoolConfig memory c = abi.decode(raw, (F.PoolConfig));
        F.ChainBindings storage b = _bindings;
        PoolSuiteInstaller s = PoolSuiteInstaller(suite);
        address vault = s.predictComponent(1);
        address rm = s.predictComponent(2);
        uint8 offset = profile == G.Profile.DN ? 1 : 0;
        address hedge = offset == 0 ? address(0) : s.predictComponent(3);
        address engine = s.predictComponent(3 + offset);
        if (index == 0) return abi.encode(_localSafe(), c.depositCooldown);
        if (index == 1) {
            return
                abi.encode(
                    rm, c.token0, c.token1, s.predictComponent(0), b.treasury, c.commissionBps, c.minDepositUsdE8
                );
        }
        if (index == 2) {
            return abi.encode(
                vault,
                s.predictComponent(0),
                b.positionManager,
                b.uniswapFactory,
                c.token0,
                c.token1,
                c.fee,
                c.decimals0,
                c.decimals1,
                b.swapRouter,
                b.treasury,
                c.initMultiSwapTvl
            );
        }
        if (offset != 0 && index == 3) {
            return abi.encode(
                _localSafe(),
                vault,
                c.aavePool,
                c.token1,
                c.token0,
                c.aTokenCollateral,
                c.variableDebtVolatile,
                b.swapRouter,
                c.fee
            );
        }
        if (index == 3 + offset) {
            return bytes.concat(abi.encode(rm, hedge, b.treasury, uint8(profile)), c.strategyConfig);
        }
        if (index == 4 + offset) {
            address safe = _localSafe();
            address initialSigner = c.botOperator == address(0) ? companyRunner : c.botOperator;
            if (initialSigner == address(0)) initialSigner = safe;
            if (offset != 0) {
                return abi.encode(
                    safe,
                    initialSigner,
                    rm,
                    engine,
                    vault,
                    s.predictComponent(0),
                    hedge,
                    b.treasury,
                    c.dailyBotLimit
                );
            }
            return
                abi.encode(
                    safe, initialSigner, rm, engine, vault, s.predictComponent(0), b.treasury, c.dailyBotLimit
                );
        }
        if (index == 5 + offset) {
            PoolAuthorTerms.Terms memory t = PoolAuthorTerms.read(raw);
            return abi.encode(vault, rm, b.governance, b.treasury, c.token0, c.token1, c.commissionBps, t.beneficiary, t.keeper);
        }
        revert InvalidConfiguration();
    }

    function validateInstallation(bytes calldata raw, F.Suite calldata s, G.Profile profile, bool finalSeal)
        external
        view
        returns (bool)
    {
        F.PoolConfig memory c = abi.decode(raw, (F.PoolConfig));
        F.ChainBindings storage b = _bindings;
        IInstanceBindings v = IInstanceBindings(s.vault);
        IRangeBinding r = IRangeBinding(s.rangeManager);
        IEngineBinding e = IEngineBinding(s.engine);
        IModuleBinding m = IModuleBinding(s.module);
        address localSafe=_localSafe();
        if (
            !_matchesAddress(address(v),IInstanceBindings.rangeManager.selector,s.rangeManager) || !_matchesAddress(address(v),IInstanceBindings.token0.selector,c.token0) || !_matchesAddress(address(v),IInstanceBindings.token1.selector,c.token1)
                || !_matchesAddress(address(v),IInstanceBindings.pauseController.selector,s.pause) || !_matchesAddress(address(v),IInstanceBindings.treasuryAddress.selector,b.treasury)
                || v.commissionRate() != c.commissionBps || !_matchesAddress(address(r),IRangeBinding.owner.selector,s.vault) || !_matchesAddress(address(r),IRangeBinding.vault.selector,s.vault)
                || !_matchesAddress(address(r),IRangeBinding.pool.selector,c.dexPool) || !_matchesAddress(address(e),IEngineBinding.owner.selector,s.vault) || !_matchesAddress(address(e),IEngineBinding.rangeManager.selector,s.rangeManager)
                || !_matchesAddress(address(e),IEngineBinding.hedgeManager.selector,s.hedge) || e.profile() != uint8(profile) || !_matchesAddress(address(m),IModuleBinding.safe.selector,localSafe)
                || !_matchesAddress(address(m),IModuleBinding.owner.selector,localSafe) || !_matchesAddress(address(m),IModuleBinding.vault.selector,s.vault) || !_matchesAddress(address(m),IModuleBinding.strategyEngine.selector,s.engine)
                || !m.directExecution()
        ) revert InvalidInstallation();
        if (finalSeal) {
            (address f0, address f1) = r.oracleFeeds();
            ITreasuryNativeBinding t = ITreasuryNativeBinding(b.treasury);
            address wrapped = t.wrappedNative();
            if (wrapped == address(0) || !t.assetSealed(wrapped) || t.swapFeeds(wrapped) != b.nativeUsdFeed) {
                revert InvalidInstallation();
            }
            if (
                f0 != c.feed0 || f1 != c.feed1 || IPauseRiskBinding(s.pause).marketRiskGate() != address(this)
                    || IPauseRiskBinding(s.pause).modelCapacityUsd() != c.maxPoolTvlUsd
                    || IPauseRiskBinding(s.pause).maxPoolTvlUsd() != c.maxPoolTvlUsd || v.minDepositUSD() != c.minDepositUsdE8
                    || (profile == G.Profile.DN ? v.dnMaxDepositUsd() : v.maxDepositUsd()) != c.maxDepositUsdE8
                    || keccak256(IPauseRiskBinding(s.pause).marketRiskConfiguration()) != keccak256(raw)
            ) revert InvalidInstallation();
            if (
                !v.installationSealed() || v.owner() != localSafe || v.emergencySafe() != localSafe
                    || v.technicalGovernance() != b.governance || v.depositorVoting() != b.voting
                    || v.governanceExposureJournal() != b.exposure || v.feeRebate() != s.rebate
                    || r.strategyEngine() != s.engine || r.protocolBotAddress() != s.module
                    || e.depositorVoting() != b.voting
            ) revert InvalidInstallation();
            if (s.hedge != address(0)) {
                IHedgeBinding h = IHedgeBinding(s.hedge);
                if (
                    h.safe() != localSafe || h.vault() != s.vault || h.pool() != c.aavePool || !h.installationSealed()
                        || v.dnPostCheckMaxDriftBps() != NativeV3Dossier.DN_POST_DEPOSIT_MAX_DRIFT_BPS
                        || h.depositorVoting() != b.voting || h.adjustHedgeBps() != c.hedgeParameters[0]
                        || h.criticalHedgeBps() != c.hedgeCriticalBps
                        || h.hedgeAdjustCooldown() != c.hedgeAdjustCooldown
                ) revert InvalidInstallation();
            }
        }
        return true;
    }

    /// @dev Applies to the pool's two feeds at receipt and activation. The Treasury selects its own settlement feed.
    function _oracle(address feed) private view returns (bool) {
        return feed.code.length != 0 && IUsdFeed(feed).underlyingFeed().code.length != 0
            && IUsdFeed(feed).sequencerUptimeFeed() == sequencerFeed && IUsdFeed(feed).gracePeriod() >= 1 hours
            && IUsdFeed(feed).decimals() == 8;
    }

    function _receivedFeed(address token,address feed,uint32 age,bytes32[] memory proof) private view returns (bool) {
        return MerkleProof.verify(proof,usdFeedsRoot,keccak256(abi.encode(block.chainid,token,feed,age,bytes32("USD"))));
    }

    function _price(address feed, uint32 age) private view returns (uint256) {
        (uint80 round, int256 answer,, uint256 updated, uint80 answered) = IUsdFeed(feed).latestRoundData();
        if (
            answer <= 0 || updated == 0 || updated > block.timestamp || block.timestamp - updated > age
                || answered < round
        ) {
            revert InvalidConfiguration();
        }
        return uint256(answer);
    }

    function _matchesAddress(address target, bytes4 selector, address expected) private view returns (bool matches) {
        assembly ("memory-safe") {
            mstore(0, selector)
            let ok := staticcall(gas(),target,0,4,0,32)
            matches := and(ok,and(iszero(lt(returndatasize(),32)),eq(mload(0),expected)))
        }
    }
}

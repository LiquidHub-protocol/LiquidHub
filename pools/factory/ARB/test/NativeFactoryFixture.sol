// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceExtensionRegistry} from "liquidhub-governance/GovernanceExtensionRegistry.sol";
import {GovernanceTreasuryInstallationGuard, RemoteTreasuryInstallationGuard}from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {ObjectivePoolSafety} from "liquidhub-governance/ObjectivePoolSafety.sol";
import {LPPrincipalWitness} from "liquidhub-governance/LPPrincipalWitness.sol";
import {IObjectivePoolSafety} from "liquidhub-governance/interfaces/IObjectivePoolSafety.sol";
import {Test, StdStorage, stdStorage} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {TechnicalGovernance} from "liquidhub-governance/TechnicalGovernance.sol";
import {GovernanceMembership} from "liquidhub-governance/GovernanceMembership.sol";
import {GovernanceExposureJournal} from "liquidhub-governance/GovernanceExposureJournal.sol";
import {GovernanceFeeRebate} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {PoolCatalogue} from "liquidhub-governance/PoolCatalogue.sol";
import {PoolExternalAddressReview} from "liquidhub-governance/PoolExternalAddressReview.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {
    IGovernanceExposureJournal,
    IGovernanceLifecycleRegistry,
    IPoolCatalogue,
    IGovernanceBountyRecipient
} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {DepositorVoting} from "depositor/DepositorVoting.sol";
import {MultiUserVault as StandardVault} from "standard/MultiUserVault.sol";
import {RangeManager as StandardRangeManager} from "standard/RangeManager.sol";
import {RangeStrategyEngine as StandardEngine} from "standard/RangeStrategyEngine.sol";
import {SecureBotModule as StandardModule} from "standard/SecureBotModule.sol";
import {PauseController as StandardPause} from "standard/PauseController.sol";
import {Treasury} from "standard/Treasury.sol";
import {SequencerCheckedAggregator} from "standard/SequencerCheckedAggregator.sol";
import {MultiUserVault as DNVault} from "dn/MultiUserVault.sol";
import {RangeManager as DNRangeManager} from "dn/RangeManager.sol";
import {RangeStrategyEngine as DNEngine} from "dn/RangeStrategyEngine.sol";
import {SecureBotModule as DNModule} from "dn/SecureBotModule.sol";
import {PauseController as DNPause} from "dn/PauseController.sol";
import {AaveHedgeManager} from "dn/AaveHedgeManager.sol";
import {FactoryTypes as F} from "../src/FactoryTypes.sol";
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";
import {PoolSuiteInstaller} from "../src/PoolSuiteInstaller.sol";
import {UniswapV3SuiteValidator} from "../src/UniswapV3SuiteValidator.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {NativeV3Dossier} from "../src/NativeV3Dossier.sol";
import {IStartupMarket,IStartupFeed} from "../src/NativeV3StartupValidation.sol";

contract BootstrapMarketFixture {
    address public immutable token0;
    address public immutable token1;

    constructor(address a, address b) {
        token0 = a;
        token1 = b;
    }
}

/// @dev Only the pre-existing qualification source is synthetic. The tested new
/// pool, Registry, Voting, Governor, Catalogue, Treasury and CREATE suite are native.
contract BootstrapQualificationFixture {
    address public immutable token0;
    address public immutable token1;
    address public immutable pool;
    address public immutable technicalGovernance;
    address public immutable governanceRegistry;
    address public immutable depositorVoting;
    GovernanceExposureJournal public immutable journal;
    uint256 public totalShares;
    mapping(address => uint256) public balances;
    uint256 public nav;

    constructor(address a, address b, address g, address r, address v, GovernanceExposureJournal j) {
        token0 = a;
        token1 = b;
        technicalGovernance = g;
        governanceRegistry = r;
        depositorVoting = v;
        journal = j;
        pool = address(new BootstrapMarketFixture(a, b));
    }

    function installationSealed() external pure returns (bool) {
        return true;
    }

    function initialPositionEstablished() external pure returns (bool) {
        return false;
    }

    function applyGovernanceLifecycle(uint8, bytes32) external view {
        require(msg.sender == governanceRegistry);
    }

    function governanceExposureJournal() external view returns (address) {
        return address(journal);
    }

    function checkpointAccountingBusy() external pure returns (bool) {
        return false;
    }

    function rangeManager() external view returns (address) {
        return address(this);
    }

    function vault() external view returns (address) {
        return address(this);
    }

    function owner() external view returns (address) {
        return address(this);
    }

    function strategyEngine() external view returns (address) {
        return address(this);
    }

    function hedgeManager() external pure returns (address) {
        return address(0);
    }

    // Synthetic qualification source exposes the minimum safety interface so
    // the real governor can register it. Real installed pools are checked
    // separately against their own native contracts.
    function treasuryAddress() external view returns (address) {
        return address(this);
    }

    function botModule() external view returns (address) {
        return address(this);
    }

    function feeRebate() external view returns (address) {
        return address(this);
    }

    function pauseController() external view returns (address) { return address(this); }
    function positionManager() external view returns (address) { return address(this); }
    function swapRouter() external view returns (address) { return address(this); }
    function safe() external view returns (address) { return address(this); }
    function company() external view returns (address) { return address(this); }
    function commissionRate() external pure returns (uint256) { return 1000; }
    function objectiveSafetyLayout() external pure returns (uint256, uint256, uint256) { return (1, 3, 16); }
    function liquidityRoutes() external pure returns (bytes memory) { return ""; }

    function profile() external pure returns (uint8) {
        return 0;
    }

    function depositorParameter(uint8) external pure returns (uint32, uint32, uint32, uint32) {
        return (10, 0, 100, 10);
    }

    function getCurrentPortfolioValue() external view returns (uint256) {
        return nav;
    }
    function marketPortfolioValueAtPrices(uint128, uint128) external view returns (uint256) { return nav; }
    function refreshPriceCache() external pure {}

    function invest(address user, uint256 amount) external {
        balances[user] += amount * 1e10;
        totalShares += amount * 1e10;
        nav += amount;
        journal.recordExposure(user, balances[user], amount, false);
    }

    function clear(address user) external {
        uint256 value = balances[user] / 1e10;
        totalShares -= balances[user];
        nav -= value;
        balances[user] = 0;
        journal.recordExposure(user, 0, 0, true);
    }
}

/// @notice Fork-local integration harness. No broadcast and no deployed network
/// state changes. Bootstrap qualification is a labelled fixture, never evidence
/// of fourteen days of market history. Every newly created suite is native code.
abstract contract NativeFactoryFixture is Test {
    using stdStorage for StdStorage;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant UNI_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address internal constant NPM = 0xC36442b4a4522E871399CD717aBDD847Ab11FE88;
    address internal constant ROUTER = 0xE592427A0AEce92De3Edee1F18E0157C05861564;
    address internal constant SEQUENCER = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;
    address internal constant ETH_FEED = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address internal constant USDC_FEED = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    address internal constant AAVE = 0x794a61358D6845594F94dc1DB02A252b5b4814aD;
    address internal founder;
    address internal founderVoter = address(0xF002);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal keeper = address(0x1EED);
    TechnicalGovernance internal gov;
    GovernanceMembership internal members;
    GovernanceExposureJournal internal journal;
    PoolCatalogue internal catalogue;
    LiquidHubVaultRegistry internal registry;
    DepositorVoting internal voting;
    Treasury internal treasury;
    ApprovedPoolFactory internal factory;
    UniswapV3SuiteValidator internal validator;
    UniswapV3MarketRisk internal marketRisk;
    BootstrapQualificationFixture internal bootstrapSource;
    F.PoolConfig internal config;
    F.Suite internal suite;
    G.Profile internal nativeProfile;
    bytes[] internal creationCodes;
    bytes32[][] internal componentProofs;
    bytes32 internal templateRoot;
    address internal t0 = WETH;
    address internal t1 = USDC;
    address[] private _quoteAccounts;
    mapping(address => bool) private _quoteAccountSeen;
    mapping(address => bytes32[]) private _quoteStorage;
    mapping(address => mapping(bytes32 => bool)) private _quoteSlotSeen;
    bool private _quoteRecording;
    uint256 internal _archiveTimestamp;
    int256[2] private _ballotPrices;

    // Keep constructor codegen out of the large fork-bootstrap stack frame.
    // This self-call preserves the test contract as Treasury owner; no prank is pending.
    function deployFixtureTreasury(uint256 cap, bool enabled, uint256 amount) external returns (Treasury instance) {
        require(msg.sender == address(this));
        instance = new Treasury(USDC, ROUTER, cap, enabled, amount);
        // Same deposit cooldowns as the bootstrap Safe batch.
        instance.setDepositBountyLimits(1800, 7200, 5e6);
        instance.setConversionBountyCooldown(6 hours, 100);
        instance.setConversionBounty(true, 500000);
    }

    function _nativeForkBlock() internal view virtual returns (uint256) {
        return 501800198;
    }

    function _externalSeatCount() internal pure virtual returns (uint256) {
        return 99;
    }

    function _setUpNative(G.Profile profile) internal {
        _setUpNative(profile, false);
    }

    function _setUpNative(G.Profile profile, bool exportGasQuote) internal {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "Factory fork requires AUDIT_FORK_RPC");
            vm.skip(true);
        }
        vm.createSelectFork(rpc, _nativeForkBlock());
        // State diffs belong to one fork. Only the quote exporters consume them.
        if (exportGasQuote && bytes(vm.envOr("FACTORY_GAS_FIXTURE_DIR", string(""))).length != 0) {
            _beginOverlayRecording();
        }
        _setUpOnSelectedNativeFork(profile);
    }

    function _setUpOnSelectedNativeFork(G.Profile profile) internal {
        uint256 forkTimestamp = vm.getBlockTimestamp();
        _prepareOnSelectedNativeFork(profile);
        _publishAndAdopt(profile);
        _checkpointQuoteState();
        assertEq(vm.getBlockTimestamp(), forkTimestamp);
    }

    function _prepareOnSelectedNativeFork(G.Profile profile) internal {
        _prepareOnSelectedNativeFork(profile, 25 days);
    }

    function _prepareOnSelectedNativeFork(G.Profile profile, uint256 bootstrapLeadTime) internal {
        vm.setEvmVersion("cancun");
        nativeProfile = profile;
        founder = address(this);
        uint256 forkTimestamp = vm.getBlockTimestamp();
        _archiveTimestamp = forkTimestamp;
        vm.warp(forkTimestamp - bootstrapLeadTime);
        journal = new GovernanceExposureJournal(address(this));
        catalogue = new PoolCatalogue(founder, address(this),new GovernanceTreasuryInstallationGuard());
        catalogue.admissionRegistry().configureExtensions(new GovernanceExtensionRegistry(address(catalogue.admissionRegistry())));
        uint256 externalSeats = _externalSeatCount();
        address[] memory nominees = new address[](externalSeats);
        for(uint256 i=2;i<externalSeats;++i)nominees[i]=address(uint160(0x60000+i));
        nominees[0] = alice;
        nominees[1] = bob;
        members = new GovernanceMembership(founderVoter, founder, address(this), IGovernanceExposureJournal(address(journal)));
        gov = new TechnicalGovernance(
            founder,
            address(this),
            IGovernanceExposureJournal(address(journal)),
            IPoolCatalogue(address(catalogue)),
            members,
            nominees
        );
        members.configureGovernance(address(gov));
        catalogue.configureGovernance(address(gov));
        journal.configureCatalogue(IPoolCatalogue(address(catalogue)));
        registry = new LiquidHubVaultRegistry(address(this));
        registry.transferOwnership(address(gov));
        vm.prank(address(gov));
        registry.acceptOwnership();
        voting = new DepositorVoting(address(registry));
        treasury = this.deployFixtureTreasury(1e6, false, 0);
        gov.configureSafetyVerifier(IObjectivePoolSafety(address(new ObjectivePoolSafety(address(gov),new LPPrincipalWitness()))));
        gov.configureProtocol(
            IGovernanceLifecycleRegistry(address(registry)),
            address(voting),
            IGovernanceBountyRecipient(address(treasury))
        );
        treasury.installGovernancePolicy(address(gov), address(catalogue), address(registry));
        treasury.setWrappedNative(WETH);
        _configureNativeTreasury();
        treasury.sealConfiguration();
        bootstrapSource =
            new BootstrapQualificationFixture(WETH, USDC, address(gov), address(registry), address(voting), journal);
        gov.registerBootstrapVault(
            address(bootstrapSource),
            address(bootstrapSource),
            address(0),
            bytes32("BOOTSTRAP_FIXTURE"),
            0,
            bytes32("QUALIFICATION_FIXTURE"),
            1
        );
        _checkpointQuoteState();
        bootstrapSource.invest(alice, 600e8);
        bootstrapSource.invest(bob, 600e8);
        for(uint256 i=2;i<externalSeats;++i){
            bootstrapSource.invest(nominees[i],600e8);
            _checkpointQuoteState();
        }
        _checkpointQuoteState();
        for (uint256 i; i < 3; ++i) {
            if (i != 0) {
                vm.warp(vm.getBlockTimestamp() + 7 days);
                vm.roll(vm.getBlockNumber() + 1);
            }
            members.observe(alice);
            members.observe(bob);
            for(uint256 j=2;j<externalSeats;++j){
                members.observe(nominees[j]);
                _checkpointQuoteState();
            }
            _checkpointQuoteState();
        }
        vm.prank(alice);
        gov.claimBootstrapSeat();
        vm.prank(bob);
        gov.claimBootstrapSeat();
        for(uint256 i=2;i<externalSeats;++i){
            vm.prank(nominees[i]);gov.claimBootstrapSeat();
            _checkpointQuoteState();
        }
        _checkpointQuoteState();
        journal.sealInstallation();
        catalogue.sealInstallation();
        for(uint256 i;i<4;++i)gov.prepareBootstrapElectorate(32);
        gov.sealInstallation();
        _checkpointQuoteState();
        _configuration(profile);
        _checkpointQuoteState();
    }

    function _assertCommissionChoices(G.Profile profile) internal {
        uint16[6] memory rates = [uint16(999), 1000, 1001, 1500, 2000, 2001];
        bytes32 modelTerms = validator.economicHash(config);
        for (uint256 i; i < rates.length; ++i) {
            config.commissionBps = rates[i];
            if (rates[i] < 1000 || rates[i] > 2000) vm.expectRevert();
            validator.validateConfiguration(_encodedConfig(), profile);
            assertEq(validator.economicHash(config), modelTerms, "same catalogue model");
        }
    }

    function _assertAuthorCollection(bool resumeKeeper) internal {
        GovernanceFeeRebate escrow = GovernanceFeeRebate(suite.rebate);
        uint256 rate = config.commissionBps;
        assertEq(StandardVault(payable(suite.vault)).commissionRate(), rate);
        assertEq(escrow.NORMAL_BPS(), rate);
        assertEq(escrow.AUTHOR_BPS(), 100);
        assertEq(escrow.MEMBER_BPS(), rate - 200);
        bool covered = escrow.authorCovered();
        uint256[2] memory oldCredit = [escrow.authorCredit0(), escrow.authorCredit1()];
        uint256[2] memory oldReserve = [escrow.reserved0(), escrow.reserved1()];
        address[2] memory tokens = [t0, t1];
        uint256[2] memory oldTreasury = [IERC20(t0).balanceOf(address(treasury)), IERC20(t1).balanceOf(address(treasury))];
        vm.recordLogs();
        vm.prank(keeper);
        if (resumeKeeper) escrow.confirmKeeper();
        else StandardVault(payable(suite.vault)).syncFeesForDeposits();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != suite.rangeManager || logs[j].topics[0] != keccak256("FeesCollectedForVault(uint256,uint256)")) continue;
            (uint256 gross0, uint256 gross1) = abi.decode(logs[j].data, (uint256,uint256));
            uint256[2] memory gross = [gross0,gross1];
            assertGt(gross0 / 100 + gross1 / 100, 0, "author share is measurable");
            for (uint256 i; i < 2; ++i) {
                uint256 share = covered ? gross[i] / 100 : 0;
                uint256 commission = gross[i] * rate / 10000;
                uint256 reserve = commission - gross[i] * (rate - 200) / 10000;
                assertEq((i == 0 ? escrow.authorCredit0() : escrow.authorCredit1()) - oldCredit[i], share);
                assertEq((i == 0 ? escrow.reserved0() : escrow.reserved1()) - oldReserve[i], reserve);
                assertEq(IERC20(tokens[i]).balanceOf(address(treasury)) - oldTreasury[i], commission - reserve - share);
            }
            return;
        }
        fail("no actual LP fee collection");
    }

    function _configureNativeTreasury() internal virtual {}

    function _configuration(G.Profile profile) internal virtual {
        SequencerCheckedAggregator f0 = new SequencerCheckedAggregator(ETH_FEED, SEQUENCER, 3600);
        SequencerCheckedAggregator f1 = new SequencerCheckedAggregator(USDC_FEED, SEQUENCER, 3600);
        bytes32 leaf0 = keccak256(abi.encode(block.chainid, WETH, address(f0), uint32(172800), bytes32("USD")));
        bytes32 leaf1 = keccak256(abi.encode(block.chainid, USDC, address(f1), uint32(172800), bytes32("USD")));
        bytes32 root = _pair(leaf0, leaf1);
        F.ChainBindings memory bindings = F.ChainBindings(
            founder,
            address(gov),
            address(registry),
            address(voting),
            address(journal),
            address(treasury),
            UNI_FACTORY,
            NPM,
            ROUTER,
            USDC,
            address(f0),
            founder
        );
        marketRisk = new UniswapV3MarketRisk(address(registry));
        validator = new UniswapV3SuiteValidator(
            bindings, root, bytes32(0), SEQUENCER, marketRisk,
            0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb, AAVE, new bytes32[](0)
        );
        factory = new ApprovedPoolFactory(address(gov), founder, IPoolCatalogue(address(catalogue)));
        config.instanceId = keccak256(abi.encode("NATIVE", profile));
        config.modelId = keccak256(abi.encode("NATIVE_MODEL", profile));
        config.token0 = WETH;
        config.token1 = USDC;
        config.dexPool = IV3FactoryFixture(UNI_FACTORY).getPool(WETH, USDC, 500);
        config.feed0 = address(f0);
        config.feed1 = address(f1);
        config.maxAge0 = 172800;
        config.maxAge1 = 172800;
        config.fee = 500;
        config.decimals0 = 18;
        config.decimals1 = 6;
        config.depositCooldown = 4 hours;
        config.depositMaxCacheAge = 900;
        config.refundDelay = 24 hours;
        config.dailyBotLimit = 200;
        config.minDepositUsdE8 = 10e8;
        config.maxDepositUsdE8 = 100e8;
        config.initMultiSwapTvl = 10000;
        config.commissionBps = 1000;
        config.botOperator = address(0xB07);
        StandardEngine.InitialConfig memory initial = StandardEngine.InitialConfig(
            900, 900, 3600, 900, 14400, 3600, 600, 600, 600, 800, 4000, 300, 4000, 2000, 2500, 1250, 5000, 30, 0
        );
        config.strategyConfig = abi.encode(initial);
        config.token0Route = abi.encodePacked(WETH, uint24(500), USDC);
        config.conversionMaxInput[0] = 1 ether;
        config.conversionMinUsdc[0] = 1e6;
        config.conversionCooldown[0] = 1 hours;
        config.conversionSlippageBps[0] = 100;
        config.feed0Proof.push(leaf1);
        config.feed1Proof.push(leaf0);
        config.calibrationDigest = keccak256("FORK_TEST_ONLY_NOT_CALIBRATION");
        config.operationalEvidenceDigest = keccak256("FORK_TEST_ONLY_NOT_AUDIT");
        config.maxPoolTvlUsd = 5_000_000;
        config.liquidityRoutes = _nativeLiquidityRoutes();
        if (profile == G.Profile.DN) _configureNativeHedge();
        _templates(profile);
    }

    function _configureNativeHedge() internal {
        DNEngine.InitialConfig memory dnInitial = DNEngine.InitialConfig(
            900,
            900,
            3600,
            900,
            14400,
            3600,
            600,
            600,
            600,
            800,
            2000,
            300,
            2500,
            2000,
            2500,
            1250,
            5000,
            30,
            12500,
            300,
            100
        );
        config.strategyConfig = abi.encode(dnInitial);
        config.aavePool = AAVE;
        (, config.aTokenCollateral,) = _reserve(AAVE, USDC);
        (,, config.variableDebtVolatile) = _reserve(AAVE, WETH);
        (uint256 reserve,,) = _reserve(AAVE, USDC);
        config.hedgeParameters = [uint16(2000), uint16(100), uint16(15000), uint16((reserve >> 16) & 65535)];
        config.hedgeCriticalBps = 2475;
        config.hedgeAdjustCooldown = 14400;
    }

    function _nativeLiquidityRoutes() internal view virtual returns (bytes memory) {
        return "";
    }

    function _templates(G.Profile profile) internal {
        if (profile == G.Profile.DN) {
            creationCodes.push(type(DNPause).creationCode);
            creationCodes.push(type(DNVault).creationCode);
            creationCodes.push(type(DNRangeManager).creationCode);
            creationCodes.push(type(AaveHedgeManager).creationCode);
            creationCodes.push(type(DNEngine).creationCode);
            creationCodes.push(type(DNModule).creationCode);
        } else {
            creationCodes.push(type(StandardPause).creationCode);
            creationCodes.push(type(StandardVault).creationCode);
            creationCodes.push(type(StandardRangeManager).creationCode);
            creationCodes.push(type(StandardEngine).creationCode);
            creationCodes.push(type(StandardModule).creationCode);
        }
        creationCodes.push(type(GovernanceFeeRebate).creationCode);
        bytes32[] memory layer = new bytes32[](8);
        for (uint8 i; i < creationCodes.length; ++i) {
            layer[i] = keccak256(abi.encode(i, keccak256(creationCodes[i]), validator.argumentSchema(profile, i)));
        }
        for (uint256 i; i < creationCodes.length; ++i) {
            bytes32[] memory proof = new bytes32[](3);
            bytes32[] memory work = new bytes32[](8);
            for (uint256 j; j < 8; ++j) {
                work[j] = layer[j];
            }
            uint256 index = i;
            uint256 size = 8;
            for (uint256 depth; depth < 3; ++depth) {
                proof[depth] = work[index ^ 1];
                for (uint256 j; j < size; j += 2) {
                    work[j / 2] = _pair(work[j], work[j + 1]);
                }
                index /= 2;
                size /= 2;
            }
            componentProofs.push(proof);
        }
        for (uint256 size = 8; size > 1; size /= 2) {
            for (uint256 j; j < size; j += 2) {
                layer[j / 2] = _pair(layer[j], layer[j + 1]);
            }
        }
        templateRoot = layer[0];
    }

    function _publishAndAdopt(G.Profile profile) internal {
        bool alreadyApproved=_preapproveDependencies();
        _publishModelForPool(profile);
        _authorizeConfiguration(profile,!alreadyApproved);
    }

    function _publishModelForPool(G.Profile profile) internal {
        catalogue.publishFactory(address(factory));
        _publishNativeModel(profile);
    }

    function _publishNativeModel(G.Profile profile) internal {
        F.PoolConfig memory modelDefaults = config;
        modelDefaults.commissionBps = 1000;
        G.ModelPublication memory publication = G.ModelPublication(
            config.modelId,
            block.chainid,
            factory.protocolId(),
            address(factory),
            address(factory).codehash,
            address(validator),
            address(validator).codehash,
            templateRoot,
            validator.economicHash(modelDefaults),
            validator.configurationDomain(),
            bytes32(0),
            keccak256("FORK_FIXTURE_AUDIT_ONLY"),
            profile
        );
        publication.technicalFingerprint = catalogue.publicationFingerprint(publication);
        catalogue.publishModel(publication);
    }

    function _preapproveDependencies() internal virtual returns(bool){return false;}

    function _authorizeConfiguration(G.Profile profile,bool approveNewDependencies) internal {
        uint256 id = _configurationReadyForExecution(profile, approveNewDependencies);
        gov.execute(id);
    }

    function _configurationReadyForExecution(G.Profile profile,bool approveNewDependencies) internal returns(uint256 id) {
        _prepareBallotMarket();
        G.InstanceRequest memory request=_publishPoolDossier(profile);
        PoolExternalAddressReview addressReview = catalogue.externalAddressReview();
        if(approveNewDependencies){
            vm.prank(founder);
            addressReview.approveDependencies(request.modelId,request.configurationHash);
        }
        id = _proposal(G.Action.AuthorizeInstance, abi.encode(request));
        vm.warp(vm.getBlockTimestamp()+7 days); vm.roll(vm.getBlockNumber()+1); _stampBallotPrices(); gov.finalize(id);
        vm.warp(vm.getBlockTimestamp()+2 days); vm.roll(vm.getBlockNumber()+1);
        vm.clearMockedCalls();
        delete _ballotPrices;
    }

    // The simulated discussion and vote advance eleven days on a single archived block.
    // Replay archived prices, exact V3 observations and indexed Aave supplies at the older
    // ballot clock. The validator, token precision and liquidity math execute normally. Execution/start/finish
    // read the genuine archive again once this historical ballot fixture is cleared.
    function _prepareBallotMarket() internal {
        uint256 discussion = vm.getBlockTimestamp();
        if (discussion < _archiveTimestamp) vm.warp(_archiveTimestamp);
        (,_ballotPrices[0],,,) = IStartupFeed(config.feed0).latestRoundData();
        (,_ballotPrices[1],,,) = IStartupFeed(config.feed1).latestRoundData();
        if (config.aavePool != address(0)) {
            // Aave calculates totalSupply from interest indices timestamped at the pinned block.
            uint256 collateralSupply = IERC20(config.aTokenCollateral).totalSupply();
            uint256 debtSupply = IERC20(config.variableDebtVolatile).totalSupply();
            vm.mockCall(config.aTokenCollateral,abi.encodeCall(IERC20.totalSupply,()),abi.encode(collateralSupply));
            vm.mockCall(config.variableDebtVolatile,abi.encodeCall(IERC20.totalSupply,()),abi.encode(debtSupply));
        }
        NativeV3Dossier.Strategy memory s = abi.decode(config.strategyConfig,(NativeV3Dossier.Strategy));
        uint32[] memory conversionWindows = new uint32[](4);
        conversionWindows[0] = 3600; conversionWindows[1] = 900; conversionWindows[2] = 300;
        _replayArchivedObservations(conversionWindows);
        uint32[] memory shortWindow = new uint32[](2);
        shortWindow[0] = 300;
        _replayArchivedObservations(shortWindow);
        uint256[3] memory phases = [discussion,discussion + 2 days,discussion + 9 days];
        for (uint256 i; i < phases.length; ++i) {
            uint32 endAgo = uint32(phases[i] % s.epoch);
            uint32[] memory windows = new uint32[](3);
            windows[0] = endAgo + s.strategic; windows[1] = endAgo + s.tactical; windows[2] = endAgo;
            _replayArchivedObservations(windows);
        }
        vm.warp(discussion);
        _stampBallotPrices();
    }

    function _replayArchivedObservations(uint32[] memory windows) private {
        (int56[] memory ticks,uint160[] memory depth) = IStartupMarket(config.dexPool).observe(windows);
        vm.mockCall(config.dexPool,abi.encodeCall(IStartupMarket.observe,(windows)),abi.encode(ticks,depth));
    }

    function _stampBallotPrices() internal {
        if (_ballotPrices[0] == 0) return;
        uint256 ts = vm.getBlockTimestamp();
        for (uint256 i; i < 2; ++i) {
            vm.mockCall(i == 0 ? config.feed0 : config.feed1,abi.encodeCall(IStartupFeed.latestRoundData,()),
                abi.encode(uint80(1),_ballotPrices[i],ts,ts,uint80(1)));
        }
    }

    function _encodedConfig() internal view virtual returns(bytes memory) { return abi.encode(config); }
    function _attestPoolKeeper() internal virtual {}

    function _publishPoolDossier(G.Profile profile) internal returns(G.InstanceRequest memory request) {
        bytes memory raw=_encodedConfig();
        catalogue.publishConfiguration(raw);
        _attestPoolKeeper();
        bytes32 installationHash = factory.previewInstallationHash(config.instanceId, validator, templateRoot, profile, raw);
        request = G.InstanceRequest(
            config.instanceId,
            config.modelId,
            keccak256(raw),
            validator.economicHash(config),
            installationHash,
            config.calibrationDigest,
            block.chainid,
            config.fee, config.botOperator == address(0) ? keccak256("tested RPC capabilities") : bytes32(0)
        );
    }

    function _proposalAuthor() internal virtual returns(address) { return founderVoter; }

    function _proposal(G.Action action, bytes memory payload) internal returns (uint256 id) {
        G.InstanceRequest memory prerequisite;
        if (G.poolPrerequisite(action)) prerequisite = _publishPoolDossier(G.Profile.EXPOSED);
        return _proposal(action,payload,_proposalAuthor(),prerequisite);
    }

    function _proposal(G.Action action, bytes memory payload, address author, G.InstanceRequest memory request)
        internal returns (uint256 id) {
        if(G.poolPrerequisite(action)){
            vm.prank(author);id=gov.proposeFactoryPrerequisite(action,payload,keccak256(payload),request);
        }else{
            vm.prank(author);id=gov.propose(action,payload,keccak256(payload));
        }
        if (action == G.Action.AuthorizeInstance || G.poolPrerequisite(action)) {
            vm.warp(vm.getBlockTimestamp() + 48 hours);
            vm.roll(vm.getBlockNumber() + 1);
            _stampBallotPrices();
        } else {
            uint256 recused = gov.proposal(id).recusedSeat;
            address[3] memory sponsors = [alice, bob, founderVoter];
            for (uint256 i; i < sponsors.length && gov.proposal(id).supportCount < 2; ++i) {
                if (sponsors[i] == author || gov.memberSeat(sponsors[i]) == recused) continue;
                vm.prank(sponsors[i]); gov.support(id);
            }
        }
        members.observe(alice);members.observe(bob);
        if (!gov.proposal(id).founderFactory) for(uint256 i=2;i<_externalSeatCount();++i){
            members.observe(address(uint160(0x60000+i)));
            _checkpointQuoteState();
        }
        _checkpointQuoteState();
        gov.openNextTechnical();
        for(uint256 i;i<6&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);
        assertGt(gov.proposal(id).start, 0, "validated dossier must open before casting votes");
        uint256 recusedSeat = gov.proposal(id).recusedSeat;
        if (!gov.proposal(id).founderFactory) for(uint256 i=2;i<_externalSeatCount();++i){
            _castFixtureVote(id, address(uint160(0x60000+i)), recusedSeat);
            _checkpointQuoteState();
        }
        _checkpointQuoteState();
        if (gov.proposal(id).founderFactory) {
            vm.prank(founderVoter);
            gov.castVote(id, 1);
        } else {
            if (gov.proposal(id).recusedSeat == gov.memberSeat(alice)) {
                vm.prank(alice); vm.expectRevert(TechnicalGovernance.NotEligible.selector); gov.castVote(id, 1);
                vm.prank(founderVoter);
            } else { vm.prank(alice); }
            gov.castVote(id, 1);
            vm.prank(bob);
            gov.castVote(id, 1);
        }
    }

    function _castFixtureVote(uint256 id, address voter, uint256 recusedSeat) internal {
        if (recusedSeat != 0 && gov.memberSeat(voter) == recusedSeat) {
            vm.expectRevert(TechnicalGovernance.NotEligible.selector);
        }
        vm.prank(voter);
        gov.castVote(id, 1);
    }

    function _assertPersistentDepositProtection() internal {
        _deploySuite();
        StandardPause control = StandardPause(suite.pause);
        StandardVault source = StandardVault(payable(suite.vault));
        assertEq(control.safe(), founder);
        vm.prank(keeper); vm.expectRevert(); control.pauseInflows();
        control.pauseInflows();
        vm.prank(address(gov)); vm.expectRevert(); control.unpauseInflows();
        vm.prank(address(voting)); vm.expectRevert(); control.unpauseInflows();
        vm.warp(vm.getBlockTimestamp() + 366 days);
        assertTrue(control.inflowsPaused());
        assertTrue(control.emergencyDepositsBlocked());
        assertFalse(control.exitOnly());
        assertEq(control.lifecycle(), 0);
        assertFalse(control.withdrawalsPaused());
        control.requireWithdrawalsActiveAfter(0);
        vm.prank(keeper); vm.expectRevert(StandardPause.E_PAUSED.selector); source.deposit(0, 0);
        control.pauseWithdrawals();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        assertFalse(control.withdrawalsPaused());
        assertTrue(control.emergencyDepositsBlocked());
        vm.expectRevert(); control.pauseWithdrawals();
        control.unpauseInflows();
        assertFalse(control.emergencyDepositsBlocked());
        assertFalse(control.inflowsPaused());
    }

    function _stageSecuritySuite() internal returns (PoolSuiteInstaller installer) {
        installer =
            PoolSuiteInstaller(
            factory.start(config.instanceId, _encodedConfig(), creationCodes[0], componentProofs[0])
        );
        for (uint256 i = 1; i < creationCodes.length; ++i) {
            factory.advance(config.instanceId, creationCodes[i], componentProofs[i]);
        }
        suite = installer.suite();
    }

    function _assertSourceSealedOnlyAtFinish() internal {
        PoolSuiteInstaller installer = _stageSecuritySuite();
        uint256 reserve = treasury.bountyReserveUsdc();
        address beneficiary = treasury.company();
        vm.prank(address(0xBAD));
        vm.expectRevert();
        treasury.installApprovedSource(config.instanceId, address(factory));
        assertEq(treasury.sourceOf(suite.rebate), address(0));
        factory.finish(config.instanceId);
        assertTrue(installer.configured());
        assertTrue(catalogue.isActivatedVault(suite.vault));
        assertEq(treasury.sourceOf(suite.rebate), suite.vault);
        assertEq(treasury.company(), beneficiary);
        assertEq(treasury.bountyReserveUsdc(), reserve);
        vm.prank(address(0xBAD));
        treasury.installApprovedSource(config.instanceId, address(factory));
        assertEq(treasury.bountyReserveUsdc(), reserve);
    }

    function _assertPermanentCompanyIntegration() internal {
        PoolSuiteInstaller installer = _stageSecuritySuite();
        vm.prank(address(factory));
        installer.configure();
        // A started installation cannot be cancelled. Let its fixed installation
        // window expire to exercise the company's independent integration path.
        vm.warp(block.timestamp + catalogue.INSTALL_BUDGET() + 1);
        assertTrue(catalogue.materializeExpiry(config.instanceId));
        assertFalse(catalogue.isActivatedVault(suite.vault));
        uint256 beforeRegistration = vm.snapshotState();
        stdstore.target(address(treasury)).sig("company()").enable_packed_slots().checked_write(alice);
        vm.expectRevert(RemoteTreasuryInstallationGuard.InvalidPublication.selector);
        gov.registerCompanyPool(suite.vault, suite.engine, suite.hedge, bytes32("COMPANY_MODEL"),
            uint8(nativeProfile), bytes32("UNISWAP_V3"), 1);
        assertFalse(gov.companyInstalled(suite.vault));
        assertFalse(registry.isRegistered(suite.vault));
        assertTrue(vm.revertToState(beforeRegistration));
        assertEq(treasury.company(), founder);
        vm.prank(alice);
        vm.expectRevert();
        gov.registerCompanyPool(
            suite.vault,
            suite.engine,
            suite.hedge,
            bytes32("COMPANY_MODEL"),
            uint8(nativeProfile),
            bytes32("UNISWAP_V3"),
            1
        );
        gov.registerCompanyPool(
            suite.vault,
            suite.engine,
            suite.hedge,
            bytes32("COMPANY_MODEL"),
            uint8(nativeProfile),
            bytes32("UNISWAP_V3"),
            1
        );
        assertTrue(gov.companyInstalled(suite.vault));
        assertTrue(registry.isRegistered(suite.vault));
        assertEq(journal.sourceCount(), 2);
        (address installedEngine,,,,,,,) = voting.pools(suite.vault);
        assertEq(installedEngine, suite.engine);
        assertEq(treasury.installer(), address(0));
        assertEq(treasury.sourceOf(suite.rebate), suite.vault);
        vm.expectRevert();
        gov.registerCompanyPool(
            suite.vault, suite.engine, suite.hedge, bytes32("OVERWRITE"), uint8(nativeProfile), bytes32("UNISWAP_V3"), 1
        );
        vm.expectRevert();
        factory.finish(config.instanceId);
    }

    function _checkInstalledSignerHandover() internal {
        _deploySuite();
        StandardModule installed = StandardModule(payable(suite.module));
        bytes32 receipt = factory.installationDigest(config.instanceId);
        address nextSigner = address(0xB072);
        assertEq(installed.owner(), founder);
        assertEq(installed.initialBotAddress(), config.botOperator);
        vm.expectRevert();
        vm.prank(keeper);
        installed.nominateBotSigner(nextSigner);
        vm.prank(founder);
        installed.nominateBotSigner(nextSigner);
        assertEq(installed.botAddress(), address(0));
        assertTrue(factory.verifyInstallation(config.instanceId, suite.vault, receipt));
        vm.prank(nextSigner);
        installed.acceptBotSigner();
        assertEq(installed.botAddress(), nextSigner);
        assertTrue(StandardRangeManager(payable(suite.rangeManager)).isProtocolBotCaller(nextSigner));
        assertEq(installed.initialBotAddress(), config.botOperator);
        assertEq(installed.pendingBotAddress(), address(0));
        assertTrue(factory.verifyInstallation(config.instanceId, suite.vault, receipt));
    }

    function _deploySuite() internal virtual {
        vm.prank(keeper);
        address installer = factory.start(config.instanceId, _encodedConfig(), creationCodes[0], componentProofs[0]);
        for (uint256 i = 1; i < creationCodes.length; ++i) {
            vm.prank(address(uint160(i + 0x100)));
            factory.advance(config.instanceId, creationCodes[i], componentProofs[i]);
        }
        _attestPoolKeeper();
        vm.prank(keeper);
        factory.finish(config.instanceId);
        suite = PoolSuiteInstaller(installer).suite();
    }

    function _assertCompanyFeeRecipient() internal view {
        GovernanceFeeRebate rebate = GovernanceFeeRebate(suite.rebate);
        assertEq(rebate.treasury(), address(treasury));
        assertEq(rebate.poolAuthor(), address(0));
        assertEq(rebate.authorKeeper(), address(0));
        assertFalse(rebate.authorCovered());
    }

    /// @dev Real native queue, registry, prices, keeper and mint. Only the measured exit depth
    /// is fixed after admission so the test can exercise the precise capacity boundary.
    function _assertReservedDepositMintsAtMarketLimit() internal {
        _deploySuite();
        StandardVault vault = StandardVault(payable(suite.vault));
        StandardRangeManager manager = StandardRangeManager(suite.rangeManager);
        manager.refreshPriceCache();
        (uint128 p0, uint128 p1,,,,) = manager.priceCache();
        uint256 amount1 = 50e8 * (10 ** uint256(config.decimals1)) / uint256(p1);
        deal(config.token1, alice, amount1);
        vm.startPrank(alice);
        IERC20(config.token1).approve(suite.vault, amount1);
        vault.deposit(0, amount1);
        vm.stopPrank();

        (uint256 pending0, uint256 pending1) = vault.pendingDepositTotals();
        assertEq(pending0, 0);
        assertEq(pending1, amount1);
        (uint256 tvl,, uint256 reserved) = marketRisk.capacity(config.dexPool, config.token0, config.token1,
            config.decimals0, config.decimals1, p0, p1);
        assertEq(reserved, amount1 * uint256(p1) / (10 ** uint256(config.decimals1)));
        vm.mockCall(address(marketRisk), abi.encodeWithSelector(marketRisk.capacity.selector),
            abi.encode(tvl, 2 * reserved, reserved));
        // Incoming capital has no remaining room. The existing queue is exactly at the limit.
        bytes memory receivedConfig = _encodedConfig();
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        validator.validateAdditionalCapital(receivedConfig, 1);

        if (StandardEngine(suite.engine).checkpointDue()) {
            vm.prank(keeper);
            StandardEngine(suite.engine).checkpointMarketState();
        }
        (bool zeroForOne, uint256 swap) = vault.getDepositSwapParams();
        uint256[] memory inputs = new uint256[](swap == 0 ? 0 : 1);
        uint256[] memory outputs = new uint256[](inputs.length);
        if (swap != 0) {
            inputs[0] = swap;
            uint256 scale0 = 10 ** uint256(config.decimals0);
            uint256 scale1 = 10 ** uint256(config.decimals1);
            uint256 quote = zeroForOne ? swap * p0 * scale1 / p1 / scale0 : swap * p1 * scale0 / p0 / scale1;
            outputs[0] = quote * 99 / 100;
        }
        vm.expectCall(address(validator), abi.encodeCall(validator.validateAdditionalCapital, (receivedConfig, 0)));
        vm.prank(keeper);
        vault.processDepositPermissionless(inputs, outputs, zeroForOne ? config.token0 : config.token1,
            zeroForOne ? config.token1 : config.token0);
        (pending0, pending1) = vault.pendingDepositTotals();
        assertEq(pending0 + pending1, 0);
        (uint256 shares,,,,,,,,) = vault.userInfo(alice);
        assertGt(shares, 0);
    }

    /// @dev Optional local-only export for sequential Anvil gas quotation. The
    /// caller must supply a new isolated directory and explicit write access.
    /// The snapshot precedes start; no later-step estimate assumes absent state.
    function _exportNativeQuote() internal {
        string memory dir = vm.envOr("FACTORY_GAS_FIXTURE_DIR", string(""));
        if (bytes(dir).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "Full factory suite requires gas quote exports");
            vm.skip(true);
            return;
        }
        require(_quoteRecording, "Native quote overlay was not recorded");
        string memory suffix = vm.toString(uint256(nativeProfile));
        string memory stateFile = string.concat(dir, "/state-", suffix, ".json");
        string memory fixtureFile = string.concat(dir, "/fixture-", suffix, ".json");
        require(!vm.exists(stateFile) && !vm.exists(fixtureFile), "Native quote evidence already exists");
        _exportForkOverlay(stateFile);
        string memory key = string.concat("native-quote-", suffix);
        vm.serializeString(key, "schema", "liquidhub.factory-native-quote-fixture.v1");
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeUint(key, "forkBlock", _nativeForkBlock());
        vm.serializeUint(key, "executionBlockNumber", vm.getBlockNumber());
        vm.serializeUint(key, "executionTimestamp", vm.getBlockTimestamp());
        vm.serializeAddress(key, "factory", address(factory));
        vm.serializeAddress(key, "validator", address(validator));
        vm.serializeBytes32(key, "factoryCodeHash", address(factory).codehash);
        vm.serializeBytes32(key, "validatorCodeHash", address(validator).codehash);
        vm.serializeAddress(key, "executor", keeper);
        vm.serializeUint(key, "profile", uint256(nativeProfile));
        vm.serializeBytes(key, "configuration", _encodedConfig());
        vm.serializeBytes32(key, "configurationHash", keccak256(_encodedConfig()));
        string memory metadata = vm.serializeString(key, "stateFile", stateFile);
        string memory steps = "[";
        for (uint256 i; i <= creationCodes.length; ++i) {
            string memory method = i == 0 ? "start" : i == creationCodes.length ? "finish" : "advance";
            bytes memory data = i == 0
                ? abi.encodeCall(
                    factory.start, (config.instanceId, _encodedConfig(), creationCodes[0], componentProofs[0])
                )
                : i == creationCodes.length
                    ? abi.encodeCall(factory.finish, (config.instanceId))
                    : abi.encodeCall(factory.advance, (config.instanceId, creationCodes[i], componentProofs[i]));
            string memory stepKey = string.concat(key, "-step-", vm.toString(i));
            vm.serializeString(stepKey, "method", method);
            vm.serializeAddress(stepKey, "to", address(factory));
            vm.serializeString(stepKey, "value", "0");
            string memory step = vm.serializeBytes(stepKey, "data", data);
            steps = string.concat(steps, i == 0 ? "" : ",", step);
        }
        steps = string.concat(steps, "]");
        vm.writeJson(metadata, fixtureFile);
        // Insert the array rather than quoting it as a string.
        vm.writeJson(steps, fixtureFile, ".steps");
    }

    function _quoteAccount(address account) private {
        if (account == address(vm) || _quoteAccountSeen[account]) return;
        _quoteAccountSeen[account] = true;
        _quoteAccounts.push(account);
    }

    /// @dev dumpState exports genesis allocations, not the active fork overlay
    /// in this Foundry version. Export the recorded writes and actual runtime
    /// code explicitly. Unmodified archive storage remains supplied by the
    /// same read-only frozen fork during Anvil replay.
    function _exportForkOverlay(string memory stateFile) internal {
        _finishQuoteState();
        // Linked libraries are created before setUp by Forge. Their addresses
        // appear as PUSH20 literals in the exact received creation bytecodes;
        // include their actual code even when first used only during finish.
        for (uint256 component; component < creationCodes.length; ++component) {
            bytes memory code = creationCodes[component];
            for (uint256 offset; offset + 20 < code.length; ++offset) {
                if (uint8(code[offset]) != 0x73) continue;
                address candidate;
                assembly ("memory-safe") { candidate := shr(96, mload(add(add(code, 33), offset))) }
                if (candidate.code.length != 0) _quoteAccount(candidate);
            }
        }
        // The state diff is consumed in bounded checkpoints during setUp.
        // The complete bootstrap exceeds the EVM memory/gas limit if returned
        // as a single array by the cheatcode.
        vm.writeFile(
            stateFile, '{"schema":"liquidhub.native-test-state.v1","harnessStorageAndCodeOmitted":true,"accounts":['
        );
        for (uint256 i; i < _quoteAccounts.length; ++i) {
            address account = _quoteAccounts[i];
            this.writeQuoteAccountHeader(stateFile, i);
            uint256 count = _quoteStorage[account].length;
            for (uint256 start; start < count; start += 16) {
                this.writeQuoteStorageChunk(stateFile, account, start, count - start < 16 ? count : start + 16);
            }
            vm.writeLine(stateFile, "]}");
        }
        vm.writeLine(stateFile, "]}");
    }

    function writeQuoteAccountHeader(string calldata stateFile, uint256 i) external {
        require(msg.sender == address(this));
        address account = _quoteAccounts[i];
        string memory key = string.concat("native-quote-account-", vm.toString(account));
        vm.serializeAddress(key, "address", account);
        vm.serializeUint(key, "nonce", vm.getNonce(account));
        vm.serializeString(key, "balance", vm.toString(account.balance));
        // The founder is this test harness; the quoted calls bind its address
        // but never execute its code or storage.
        bytes memory code = account == address(this) ? bytes("") : account.code;
        string memory metadata = vm.serializeBytes(key, "code", code);
        bytes memory prefix = bytes(metadata);
        assembly ("memory-safe") { mstore(prefix, sub(mload(prefix), 1)) }
        vm.writeLine(stateFile, string.concat(i == 0 ? "" : ",", string(prefix), ',"storage":['));
    }

    function writeQuoteStorageChunk(string calldata stateFile, address account, uint256 start, uint256 end) external {
        require(msg.sender == address(this) && end <= _quoteStorage[account].length && end - start <= 16);
        for (uint256 j = start; j < end; ++j) {
            bytes32 slot = _quoteStorage[account][j];
            vm.writeLine(
                stateFile,
                string.concat(
                    j == 0 ? "" : ",", '{"slot":"', vm.toString(slot), '","value":"',
                    vm.toString(vm.load(account, slot)), '"}'
                )
            );
        }
    }

    function _beginOverlayRecording() internal {
        vm.startStateDiffRecording();
        _quoteRecording = true;
    }

    function _checkpointQuoteState() internal {
        if (!_quoteRecording) return;
        // Each checkpoint needs a fresh EVM memory frame. Repeatedly returning
        // AccountAccess[] in the single setUp frame eventually exhausts memory
        // even when the individual diffs are small.
        this.flushQuoteState();
    }

    function flushQuoteState() external {
        require(msg.sender == address(this));
        _consumeQuoteState();
        vm.startStateDiffRecording();
    }

    function _finishQuoteState() private {
        if (!_quoteRecording) return;
        _consumeQuoteState();
        _quoteRecording = false;
    }

    function _consumeQuoteState() private {
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        for (uint256 i; i < accesses.length; ++i) {
            Vm.AccountAccess memory access = accesses[i];
            _quoteAccount(access.account);
            _quoteAccount(access.accessor);
            for (uint256 j; j < access.storageAccesses.length; ++j) {
                Vm.StorageAccess memory slot = access.storageAccesses[j];
                // Test-harness fields are not called by the quoted native
                // sequence. Preserve its address, code and nonce for bindings.
                if (
                    !slot.isWrite || slot.reverted || slot.account == address(this)
                        || _quoteSlotSeen[slot.account][slot.slot]
                ) continue;
                _quoteAccount(slot.account);
                _quoteSlotSeen[slot.account][slot.slot] = true;
                _quoteStorage[slot.account].push(slot.slot);
            }
        }
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _createAddress(address deployer, uint8 nonce) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", deployer, bytes1(nonce))))));
    }

    function _reserve(address pool, address token) internal view returns (uint256 cfg, address aToken, address debt) {
        (bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSignature("getReserveData(address)", token));
        require(ok && data.length >= 11 * 32);
        assembly ("memory-safe") {
            cfg := mload(add(data, 32))
            aToken := mload(add(data, 288))
            debt := mload(add(data, 352))
        }
    }
}

interface IV3FactoryFixture {
    function getPool(address, address, uint24) external view returns (address);
}

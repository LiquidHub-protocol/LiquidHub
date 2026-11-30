// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {FactoryTypes as F, IPoolSuiteValidator} from "../src/FactoryTypes.sol";
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {UniswapV3SuiteValidator, IAssetAdmissionRegistry} from "../src/UniswapV3SuiteValidator.sol";
import {V3TickMath} from "../src/V3TickMath.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {NativeV3Dossier} from "../src/NativeV3Dossier.sol";
import {NativeV3StartupValidation,IStartupMarket} from "../src/NativeV3StartupValidation.sol";
import {DeployV3Validator} from "../script/DeployV3Validator.s.sol";
import {LiquidityRoutes} from "standard/interfaces/ILiquidityRoutes.sol";



contract IdentityCode {}
contract IdentityTreasury {
    // Historical immutable Treasury interface, predating the fallback module.
    // Configuration-only boundary: these tests install a new token policy.
    // Actual sealed routes are exercised by the native Treasury fork suites.
    function assetSealed(address)external pure returns(bool){return false;}
}
contract DependencyBoundaryMock is IAssetAdmissionRegistry {
    mapping(bytes32 => bool) private approved;
    function approve(bytes calldata descriptor) external {approved[keccak256(descriptor)]=true;}
    function externalDependenciesApproved(bytes32,bytes calldata descriptor) external view returns(bool){return approved[keccak256(descriptor)];}
    function executionProgram(bytes32)external pure returns(address,address,bytes32){return(address(0),address(0),bytes32(0));}
    mapping(bytes32 => bool) public admittedDependencies;
    function admit(bytes calldata descriptor) external { admittedDependencies[keccak256(descriptor)] = true; }
}

contract IdentityToken is ERC20 {
    constructor() ERC20("Identity test", "ID") {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract IdentityFeed {
    address public immutable underlyingFeed;
    address public immutable sequencerUptimeFeed;
    uint256 public constant gracePeriod = 3600;
    uint8 public constant decimals = 8;
    int256 public immutable answer;
    constructor(address raw, int256 price) { underlyingFeed = raw; sequencerUptimeFeed = raw; answer = price; }
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, 0, block.timestamp, 1);
    }
}

contract IdentityV3Pool {
    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    uint128 public liquidity = 1e26;
    uint32 public availableHistory = type(uint32).max;
    function setAvailableHistory(uint32 duration) external { availableHistory = duration; }
    int24 public priceTick = 76012;
    function setPriceTick(int24 value) external { priceTick = value; }
    int24 public constant tickSpacing = 10;
    function setLiquidity(uint128 amount) external { liquidity = amount; }
    function slot0() external view returns(uint160,int24,uint16,uint16,uint16,uint8,bool) {
        return (V3TickMath.getSqrtRatioAtTick(priceTick),priceTick,0,0,0,0,true);
    }
    function ticks(int24) external pure returns(uint128,int128,uint256,uint256,int56,uint160,uint32,bool) {
        return (0,0,0,0,0,0,0,false);
    }
    function observe(uint32[] calldata windows) external view returns(int56[] memory ticks_,uint160[] memory sums) {
        ticks_=new int56[](windows.length); sums=new uint160[](windows.length);
        for(uint256 i;i<windows.length;++i) {
            require(windows[i] <= availableHistory,"OLD");
            ticks_[i]=-int56(uint56(windows[i]))*priceTick;
            sums[i]=type(uint160).max-uint160((uint256(windows[i])<<128)/liquidity);
        }
    }
    constructor(address a, address b, uint24 f) { token0 = a; token1 = b; fee = f; }
}

contract IdentityV3Factory {
    address public immutable pool;
    constructor(address p) { pool = p; }
    function getPool(address, address, uint24) external view returns (address) { return pool; }
    function feeAmountTickSpacing(uint24) external pure returns (int24) { return 10; }
}

contract IdentityPeriphery {
    address public immutable factory;
    constructor(address f) { factory = f; }
}

contract IdentityAaveProvider {
    address public pool;
    function setPool(address value) external { pool = value; }
    function getPool() external view returns (address) { return pool; }
}

contract IdentityAavePool {
    address public immutable ADDRESSES_PROVIDER;
    IdentityToken public immutable stable;
    IdentityToken public immutable volatileToken;
    IdentityToken public immutable aToken;
    IdentityToken public immutable debtToken;
    IdentityToken public immutable volatileAToken;
    uint16 public collateralLtv = 8000;
    function setCollateralLtv(uint16 value) external { collateralLtv = value; }
    constructor(address provider, IdentityToken stable_, IdentityToken volatile_, IdentityToken a_, IdentityToken debt_, IdentityToken volatileA_) {
        ADDRESSES_PROVIDER = provider;
        stable = stable_; volatileToken = volatile_; aToken = a_; debtToken = debt_; volatileAToken = volatileA_;
    }
    function getReserveData(address asset) external view returns
        (uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256, address, uint256, address)
    {
        if (asset == address(stable)) {
            uint256 flags = uint256(collateralLtv) | (uint256(8500) << 16) | (uint256(1) << 56);
            return (flags, 0, 0, 0, 0, 0, 0, 0, address(aToken), 0, address(debtToken));
        }
        if (asset == address(volatileToken)) {
            uint256 flags = (uint256(1) << 56) | (uint256(1) << 58) | (uint256(1) << 63);
            return (flags, 0, 0, 0, 0, 0, 0, 0, address(volatileAToken), 0, address(debtToken));
        }
        revert("unknown token");
    }
}

contract IdentityCurve {
    address public immutable token0;
    address public immutable token1;
    constructor(address a, address b) { token0 = a; token1 = b; }
    function coins(uint256 i) external view returns (address) { return i == 0 ? token0 : token1; }
}

contract FactoryDependencyIdentityTest is Test {
    F.ChainBindings internal bindings;
    F.PoolConfig internal config;
    UniswapV3MarketRisk internal risk;
    IdentityAaveProvider internal provider;
    IdentityAavePool internal genuine;
    IdentityAavePool internal rogue;
    IdentityCurve internal reviewedCurve;
    IdentityCurve internal rogueCurve;
    bytes32 internal feedRoot;
    address internal sequencer;

    function _pair(bytes32 a, bytes32 b) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function setUp() public {
        IdentityCode dummy = new IdentityCode();
        IdentityToken a = new IdentityToken();
        IdentityToken b = new IdentityToken();
        IdentityToken volatileToken = address(a) < address(b) ? a : b;
        IdentityToken stable = address(a) < address(b) ? b : a;
        IdentityToken aToken = new IdentityToken();
        IdentityToken debt = new IdentityToken();
        IdentityToken volatileAToken = new IdentityToken();
        volatileToken.mint(address(volatileAToken), 100e18);
        provider = new IdentityAaveProvider();
        genuine = new IdentityAavePool(address(provider), stable, volatileToken, aToken, debt, volatileAToken);
        rogue = new IdentityAavePool(address(provider), stable, volatileToken, aToken, debt, volatileAToken);
        provider.setPool(address(genuine));
        IdentityV3Pool v3 = new IdentityV3Pool(address(volatileToken), address(stable), 500);
        IdentityV3Factory uni = new IdentityV3Factory(address(v3));
        IdentityPeriphery periphery = new IdentityPeriphery(address(uni));
        IdentityFeed f0 = new IdentityFeed(address(dummy), 2000e8);
        IdentityFeed f1 = new IdentityFeed(address(dummy), 1e8);
        bytes32 l0 = keccak256(abi.encode(block.chainid, address(volatileToken), address(f0), uint32(3600), bytes32("USD")));
        bytes32 l1 = keccak256(abi.encode(block.chainid, address(stable), address(f1), uint32(3600), bytes32("USD")));
        feedRoot = _pair(l0, l1);
        sequencer = address(dummy);
        bindings = F.ChainBindings(address(this), address(dummy), address(dummy), address(dummy), address(dummy), address(new IdentityTreasury()),
            address(uni), address(periphery), address(periphery), address(stable), address(f0), address(this));
        risk = new UniswapV3MarketRisk(address(dummy));
        vm.mockCall(address(risk), abi.encodeWithSelector(UniswapV3MarketRisk.capacity.selector),
            abi.encode(uint256(100000e8), uint256(10000e8), uint256(0)));
        config.instanceId = keccak256("INSTANCE"); config.modelId = keccak256("MODEL");
        config.token0 = address(volatileToken); config.token1 = address(stable); config.dexPool = address(v3);
        config.feed0 = address(f0); config.feed1 = address(f1); config.maxAge0 = 3600; config.maxAge1 = 3600;
        config.fee = 500; config.decimals0 = 18; config.decimals1 = 18;
        config.depositCooldown = 4 hours; config.depositMaxCacheAge = 900; config.refundDelay = 24 hours;
        config.dailyBotLimit = 200; config.minDepositUsdE8 = 10e8; config.maxDepositUsdE8 = 100e8;
        config.initMultiSwapTvl = 10000; config.commissionBps = 1000; config.botOperator = address(this);
        config.strategyConfig = _strategy(true);
        config.aavePool = address(genuine); config.aTokenCollateral = address(aToken); config.variableDebtVolatile = address(debt);
        config.hedgeParameters = [uint16(2000), uint16(100), uint16(15000), uint16(8500)];
        config.hedgeCriticalBps = 2475; config.hedgeAdjustCooldown = 14400;
        config.token0Route = abi.encodePacked(address(volatileToken), uint24(500), address(stable));
        config.conversionMaxInput[0] = 1e18; config.conversionMinUsdc[0] = 1e18;
        config.conversionCooldown[0] = 1 hours; config.conversionSlippageBps[0] = 100;
        config.feed0Proof.push(l1); config.feed1Proof.push(l0);
        config.calibrationDigest = keccak256("CAL"); config.operationalEvidenceDigest = keccak256("OPS");
        config.maxPoolTvlUsd = 5_000_000;
        reviewedCurve = new IdentityCurve(config.token0, config.token1);
        rogueCurve = new IdentityCurve(config.token0, config.token1);
    }

    function _validator(bytes32[] memory leaves) private returns (UniswapV3SuiteValidator) {
        return new UniswapV3SuiteValidator(
            bindings, feedRoot, bytes32(0), sequencer, risk, address(provider), address(genuine), leaves
        );
    }

    function testArbitrumValidatorRejectsDifferentLocalSafeButRemoteCanUseItsOwnSafe() public {
        F.ChainBindings memory b = bindings;
        b.localCompanySafe = address(0xBEEF);
        vm.chainId(42161);
        vm.expectRevert(bytes("Arbitrum factory Safe mismatch"));
        new UniswapV3SuiteValidator(b, feedRoot, bytes32(0), sequencer, risk,
            address(provider), address(genuine), new bytes32[](0));

        b.localCompanySafe = b.founder;
        UniswapV3SuiteValidator native = new UniswapV3SuiteValidator(b, feedRoot, bytes32(0), sequencer, risk,
            address(provider), address(genuine), new bytes32[](0));
        assertEq(native.chainBindings().localCompanySafe, b.founder);

        vm.chainId(8453);
        b.localCompanySafe = address(0xBEEF);
        UniswapV3SuiteValidator remote = new UniswapV3SuiteValidator(b, feedRoot, bytes32(0), sequencer, risk,
            address(provider), address(genuine), new bytes32[](0));
        assertEq(remote.chainBindings().localCompanySafe, address(0xBEEF));
    }

    function testArbitrumValidatorScriptRejectsDifferentSafeBeforeBroadcast() public {
        vm.chainId(42161);
        vm.setEnv("CHAINID", "42161");
        vm.setEnv("FOUNDER_SAFE_ADDRESS", vm.toString(address(0xF001)));
        vm.setEnv("SAFE_ADDRESS", vm.toString(address(0xF002)));
        DeployV3Validator deployment = new DeployV3Validator();
        vm.expectRevert(bytes("Arbitrum factory Safe mismatch"));
        deployment.run();
    }

    function testArbitrumFactoryRejectsAlternateValidatorWithDifferentLocalSafe() public {
        vm.chainId(42161);
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        IPoolCatalogue catalogue = IPoolCatalogue(address(new IdentityCode()));
        ApprovedPoolFactory factory = new ApprovedPoolFactory(bindings.governance, bindings.founder, catalogue);
        bytes memory raw = abi.encode(config);
        bytes32 economics = v.economicHash(config);
        G.InstanceAuthorization memory authorization;
        authorization.request.instanceId = config.instanceId;
        authorization.request.modelId = config.modelId;
        authorization.request.configurationHash = keccak256(raw);
        authorization.request.economicHash = economics;
        authorization.request.evidenceDigest = config.calibrationDigest;
        authorization.request.dexFeePips = config.fee;
        G.ModelPublication memory publication;
        publication.modelId = config.modelId;
        publication.factory = address(factory);
        publication.factoryCodeHash = address(factory).codehash;
        publication.protocolId = factory.protocolId();
        publication.validator = address(v);
        publication.validatorCodeHash = address(v).codehash;
        publication.configurationDomain = v.configurationDomain();
        vm.mockCall(address(catalogue), abi.encodeWithSelector(IPoolCatalogue.assertCanStart.selector, config.instanceId),
            abi.encode(authorization));
        vm.mockCall(address(catalogue), abi.encodeWithSelector(IPoolCatalogue.model.selector, config.modelId),
            abi.encode(publication, true, uint64(1)));
        F.ChainBindings memory wrongBindings = bindings;
        wrongBindings.localCompanySafe = address(0xBEEF);
        vm.mockCall(address(v), abi.encodeWithSelector(IPoolSuiteValidator.chainBindings.selector),
            abi.encode(wrongBindings));
        vm.expectRevert(ApprovedPoolFactory.InvalidAuthorization.selector);
        factory.start(config.instanceId, raw, new bytes(0), new bytes32[](0));
    }

    function _strategy(bool dn) private pure returns (bytes memory) {
        uint32[19] memory values = [uint32(900),900,3600,900,14400,3600,600,600,600,800,
            dn ? uint32(2000) : 4000,300,4000,2000,2500,1250,5000,30,dn ? uint32(12500) : 0];
        return dn ? abi.encode(values,uint16(300),uint16(100)) : abi.encode(values);
    }

    function testInstanceDossierCommitsBothCapacityDirectionsToApprovedModelEconomics() public {
        UniswapV3SuiteValidator validator = _validator(new bytes32[](0));
        bytes32 original = validator.economicHash(config);
        (,,,,bytes32 exact) = validator.configurationSummary(abi.encode(config));
        assertEq(exact, original);
        config.maxPoolTvlUsd = 2_000_000;
        (,,,,bytes32 lowered) = validator.configurationSummary(abi.encode(config));
        config.maxPoolTvlUsd = 10_000_000;
        (,,,,bytes32 raised) = validator.configurationSummary(abi.encode(config));
        assertNotEq(lowered, original);
        assertNotEq(raised, original);
    }

    function testDossierChecksConstructorAndBallotBoundsAcrossProfiles() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.DN));
        v.recordDossier(abi.encode(config),G.Profile.DN);
        assertEq(vm.load(address(v),NativeV3Dossier.receiptSlot(keccak256(abi.encode(config)),G.Profile.DN)),bytes32(uint256(1)));
        config.hedgeCriticalBps = 300;
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.DN));
        _exposed();
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.STABLE));
        config.stableVotingBounds = [uint32(200),500,50,7200,28800,7200,1000,2500,500,2000,4000,500];
        _stableParityOracle();
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.STABLE));
        v.recordDossier(abi.encode(config),G.Profile.STABLE);
        assertEq(vm.load(address(v),NativeV3Dossier.receiptSlot(keccak256(abi.encode(config)),G.Profile.STABLE)),bytes32(uint256(1)));
        config.depositCooldown = 1 hours;
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
        config.depositCooldown = 4 hours;
        config.strategyConfig = new bytes(19 * 32);
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
    }

    function testStableDossierNeedsTwoDistinctChoicesForEachSetting() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        _exposed();
        _stableParityOracle();
        uint32[12] memory grid = [uint32(200),500,50,7200,28800,7200,1000,2500,500,2000,4000,500];
        uint32[4] memory current = [uint32(300),14400,2000,4000];
        for (uint256 i; i < 4; ++i) {
            config.stableVotingBounds = grid;
            config.stableVotingBounds[i * 3] = current[i];
            config.stableVotingBounds[i * 3 + 1] = current[i];
            assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.STABLE));
        }
        config.stableVotingBounds = grid;
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.STABLE));
    }

    function testDossierChecksConversionForSharedTokensAndVenueConfiguration() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        _exposed();
        bytes memory canonicalPath = config.token0Route;
        config.token0Route = abi.encodePacked(config.token0,uint24(500),address(99));
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
        config.token0Route = canonicalPath;
        config.conversionMaxInput[1] = 1;
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
        config.conversionMaxInput[1] = 0;
        LiquidityRoutes memory routes;
        routes.hedgeBridgeFee0 = 500;
        config.liquidityRoutes = abi.encode(routes);
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
        routes.hedgeBridgeFee0 = 0;
        config.liquidityRoutes = abi.encode(routes);
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
    }

    function testDnDossierSharesTheInstalledVaultDriftBoundary() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        config.hedgeParameters[0] = 299;
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.DN));
        config.hedgeParameters[0] = 300;
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.recordDossier(abi.encode(config),G.Profile.DN);
        config.hedgeParameters[0] = 301;
        v.recordDossier(abi.encode(config),G.Profile.DN);
        v.validateProposalConfiguration(abi.encode(config),G.Profile.DN);
    }

    function testDnReceiptRequiresEnoughAaveLtvForItsInitialBorrow() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        bytes memory raw = abi.encode(config);
        // Installed HF base 1.50 plus buffer 0.50, with an 85% liquidation threshold.
        genuine.setCollateralLtv(4250);
        v.recordDossier(raw,G.Profile.DN);
        v.validateProposalConfiguration(raw,G.Profile.DN);
        genuine.setCollateralLtv(4249);
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        v.recordDossier(raw,G.Profile.DN);
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        v.validateProposalConfiguration(raw,G.Profile.DN);
        genuine.setCollateralLtv(4250);
        v.recordDossier(raw,G.Profile.DN);
    }

    function testExactCheckpointHistoryMustBeAvailableAgainForEachProfile() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        vm.warp(10 days + 197);
        for (uint256 i; i < 3; ++i) {
            G.Profile profile = _startupProfile(i);
            NativeV3Dossier.Strategy memory s = abi.decode(config.strategyConfig,(NativeV3Dossier.Strategy));
            s.strategic = 12 hours;
            config.strategyConfig = profile == G.Profile.DN ? abi.encode(s,uint16(300),uint16(100)) : abi.encode(s);
            bytes memory raw = abi.encode(config);
            uint32[] memory windows = new uint32[](3);
            windows[0] = s.strategic + 197; windows[1] = s.tactical + 197; windows[2] = 197;
            IdentityV3Pool(config.dexPool).setAvailableHistory(windows[0]);
            vm.expectCall(config.dexPool,abi.encodeCall(IStartupMarket.observe,(windows)));
            v.recordDossier(raw,profile);
            // Five, fifteen and sixty minutes, and even twelve hours, would still succeed here.
            IdentityV3Pool(config.dexPool).setAvailableHistory(windows[0] - 1);
            vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
            v.validateProposalConfiguration(raw,profile);
            vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
            v.recordDossier(raw,profile);
        }
    }

    function testSixDecimalInitialDepositMustFundPositiveLiquidityForEachProfile() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        config.decimals0 = 6; config.decimals1 = 6; config.conversionMinUsdc[0] = 1e6;
        config.conversionMaxInput[0] = 100e6;
        vm.mockCall(config.token0,abi.encodeWithSignature("decimals()"),abi.encode(uint8(6)));
        vm.mockCall(config.token1,abi.encodeWithSignature("decimals()"),abi.encode(uint8(6)));
        vm.mockCall(config.feed0,abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1),int256(1e8),block.timestamp,block.timestamp,uint80(1)));
        IdentityV3Pool(config.dexPool).setPriceTick(0);
        for (uint256 i; i < 3; ++i) {
            G.Profile profile = _startupProfile(i);
            config.minDepositUsdE8 = 1;
            config.maxDepositUsdE8 = 99;
            vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
            v.recordDossier(abi.encode(config),profile);
            // A single token atom can enter the vault's interval, but cannot fund an in-range NFT.
            config.maxDepositUsdE8 = 100;
            vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
            v.recordDossier(abi.encode(config),profile);
            config.minDepositUsdE8 = 10e8; config.maxDepositUsdE8 = 20e8;
            v.recordDossier(abi.encode(config),profile);
        }
    }

    function testFirstDepositUsesTheInstalledFiveMinuteDeviationLimitForEachProfile() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        uint32[] memory windows = new uint32[](2);
        windows[0] = 300;
        int56[] memory ticks = new int56[](2);
        for (uint256 i; i < 3; ++i) {
            G.Profile profile = _startupProfile(i);
            int56 spot = IdentityV3Pool(config.dexPool).priceTick();
            ticks[1] = (spot + 50) * 300;
            vm.mockCall(config.dexPool,abi.encodeCall(IStartupMarket.observe,(windows)),abi.encode(ticks,new uint160[](2)));
            v.recordDossier(abi.encode(config),profile);
            ticks[1] += 300;
            vm.mockCall(config.dexPool,abi.encodeCall(IStartupMarket.observe,(windows)),abi.encode(ticks,new uint160[](2)));
            vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
            v.recordDossier(abi.encode(config),profile);
        }
    }

    function testOnlyTokenOneCanWitnessANarrowDnDepositInterval() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        config.decimals1 = 6; config.conversionMinUsdc[0] = 1e6;
        vm.mockCall(config.token1,abi.encodeWithSignature("decimals()"),abi.encode(uint8(6)));
        IdentityV3Pool(config.dexPool).setPriceTick(-200311);
        config.minDepositUsdE8 = 30e8 + 1; config.maxDepositUsdE8 = 30e8 + 99;
        vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
        v.recordDossier(abi.encode(config),G.Profile.DN);
        config.maxDepositUsdE8 += 1;
        v.recordDossier(abi.encode(config),G.Profile.DN);
        --config.maxDepositUsdE8;
        _exposed();
        v.recordDossier(abi.encode(config),G.Profile.EXPOSED);
    }

    function testARecordedStableDossierMustStillMeetItsEnginePriceGuard() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        _startupProfile(2);
        bytes memory raw = abi.encode(config);
        v.recordDossier(raw,G.Profile.STABLE);
        // Both independent markets agree at 1.05, outside the stable engine's two-percent depeg guard.
        vm.mockCall(config.feed0,abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1),int256(105e6),block.timestamp,block.timestamp,uint80(1)));
        IdentityV3Pool(config.dexPool).setPriceTick(488);
        assertTrue(v.dossierConfigurationValid(raw,G.Profile.EXPOSED));
        vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
        v.recordDossier(raw,G.Profile.STABLE);
        _stableParityOracle();
        v.recordDossier(raw,G.Profile.STABLE);
    }

    function _startupProfile(uint256 index) private returns (G.Profile) {
        if (index == 0) return G.Profile.DN;
        _exposed();
        if (index == 1) return G.Profile.EXPOSED;
        config.stableVotingBounds = [uint32(200),500,50,7200,28800,7200,1000,2500,500,2000,4000,500];
        _stableParityOracle();
        return G.Profile.STABLE;
    }

    function _stableParityOracle() private {
        config.conversionMaxInput[0] = uint128(100 * 10 ** uint256(config.decimals0));
        vm.mockCall(config.feed0,abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1),int256(1e8),block.timestamp,block.timestamp,uint80(1)));
        IdentityV3Pool(config.dexPool).setPriceTick(0);
    }

    function testDossierBindsMarketReservesAndReachableFirstDeposit() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.DN));
        address genuineDebt = config.variableDebtVolatile;
        config.variableDebtVolatile = config.aTokenCollateral;
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.DN));
        config.variableDebtVolatile = genuineDebt;
        config.maxPoolTvlUsd = 50_000;
        config.maxDepositUsdE8 = uint256(config.maxPoolTvlUsd) * 1e8 + 2;
        config.minDepositUsdE8 = config.maxDepositUsdE8 - 2;
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.DN));
        ++config.minDepositUsdE8;
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.DN));
        _exposed();
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
        config.stableVotingBounds = [uint32(200),500,50,7200,28800,7200,1000,2500,500,2000,4000,500];
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.STABLE));
        --config.minDepositUsdE8;
        _stableParityOracle();
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.STABLE));
        --config.decimals0;
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.STABLE));
        ++config.decimals0;
        vm.mockCall(bindings.uniswapFactory, abi.encodeWithSignature("getPool(address,address,uint24)",config.token0,config.token1,config.fee),abi.encode(address(0)));
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.STABLE));
    }

    function testDossierHonorsSealedAssetWithoutSharingSourceLimit() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        _exposed();
        address t=bindings.treasury;
        vm.mockCall(t,abi.encodeWithSignature("assetSealed(address)",config.token0),abi.encode(true));
        vm.mockCall(t,abi.encodeWithSignature("conversionPath(address)",config.token0),abi.encode(bytes("")));
        vm.mockCall(t,abi.encodeWithSignature("swapPoolFees(address)",config.token0),abi.encode(config.fee));
        vm.mockCall(t,abi.encodeWithSignature("swapFeeds(address)",config.token0),abi.encode(config.feed0));
        vm.mockCall(t,abi.encodeWithSignature("effectiveConversionFeed(address)",config.token0),abi.encode(config.feed0));
        vm.mockCall(t,abi.encodeWithSignature("conversionRouters(address)",config.token0),abi.encode(bindings.swapRouter));
        vm.mockCall(t,abi.encodeWithSignature("swapFeedMaxAges(address)",config.token0),abi.encode(config.maxAge0));
        vm.mockCall(t,abi.encodeWithSignature("swapFeedSlippageBps(address)",config.token0),abi.encode(config.conversionSlippageBps[0]));
        config.conversionMaxInput[0] *= 2;
        assertTrue(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
        ++config.conversionSlippageBps[0];
        assertFalse(v.dossierConfigurationValid(abi.encode(config),G.Profile.EXPOSED));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.recordDossier(abi.encode(config),G.Profile.EXPOSED);
    }

    function testNativeSourceReceiptReadsFeeSpacingAndSettlementDecimalsOutsideThePair() public {
        UniswapV3SuiteValidator v=_validator(new bytes32[](0));
        _exposed();
        config.token1=address(type(uint160).max);
        config.decimals1=6;
        IdentityV3Pool(config.dexPool).setPriceTick(-200311);
        vm.etch(config.token1,hex"00");
        vm.mockCall(config.token1,abi.encodeWithSignature("decimals()"),abi.encode(uint8(6)));
        vm.mockCall(config.dexPool,abi.encodeWithSignature("token1()"),abi.encode(config.token1));
        IdentityV3Pool volatileSettlement = new IdentityV3Pool(config.token0,bindings.settlementUsdc,config.fee);
        IdentityV3Pool stableSettlement = new IdentityV3Pool(bindings.settlementUsdc,config.token1,config.fee);
        stableSettlement.setPriceTick(-276325);
        vm.mockCall(bindings.uniswapFactory,abi.encodeWithSignature("getPool(address,address,uint24)",config.token0,bindings.settlementUsdc,config.fee),abi.encode(address(volatileSettlement)));
        vm.mockCall(bindings.uniswapFactory,abi.encodeWithSignature("getPool(address,address,uint24)",config.token1,bindings.settlementUsdc,config.fee),abi.encode(address(stableSettlement)));
        vm.mockCall(bindings.treasury,abi.encodeWithSignature("swapFeeds(address)",bindings.settlementUsdc),abi.encode(config.feed1));
        vm.mockCall(bindings.treasury,abi.encodeWithSignature("swapFeedMaxAges(address)",bindings.settlementUsdc),abi.encode(config.maxAge1));
        config.token1Route=abi.encodePacked(config.token1,config.fee,bindings.settlementUsdc);
        config.conversionMaxInput[1]=100e6;
        config.conversionCooldown[1]=1 hours;
        config.conversionSlippageBps[1]=100;
        config.conversionMinUsdc[1]=1e6;
        bytes memory raw=abi.encode(config);
        assertFalse(v.dossierConfigurationValid(raw,G.Profile.EXPOSED));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);v.recordDossier(raw,G.Profile.EXPOSED);
        assertEq(vm.load(address(v),NativeV3Dossier.receiptSlot(keccak256(raw),G.Profile.EXPOSED)),0);
        config.conversionMinUsdc[1]=1 ether;
        raw=abi.encode(config);
        bytes32 slot=NativeV3Dossier.receiptSlot(keccak256(raw),G.Profile.EXPOSED);
        vm.mockCall(bindings.uniswapFactory,abi.encodeWithSignature("feeAmountTickSpacing(uint24)",config.fee),abi.encode(int24(200)));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);v.recordDossier(raw,G.Profile.EXPOSED);
        assertEq(vm.load(address(v),slot),0);
        vm.mockCall(bindings.uniswapFactory,abi.encodeWithSignature("feeAmountTickSpacing(uint24)",config.fee),abi.encode(int24(10)));
        v.recordDossier(raw,G.Profile.EXPOSED);
        assertEq(vm.load(address(v),slot),bytes32(uint256(1)));
        assertEq(vm.load(address(v),NativeV3Dossier.receiptSlot(keccak256(raw),G.Profile.STABLE)),0);
    }

    function _exposed() private {
        config.strategyConfig = _strategy(false);
        config.aavePool = address(0); config.aTokenCollateral = address(0); config.variableDebtVolatile = address(0);
        config.hedgeCriticalBps = 0; config.hedgeAdjustCooldown = 0;
    }
    function testManualBindingCommitsRegistryPoolPairFeesFeedsAndExternalRouteBudget() public {
        config.liquidityRoutes = "";
        bytes32 expected = keccak256(abi.encode(bindings.registry, config.dexPool, config.token0, config.token1,
            config.fee, config.decimals0, config.decimals1, config.feed0, config.feed1, config.maxAge0, config.maxAge1,
            keccak256(new bytes(512))));
        assertEq(risk.marketBinding(abi.encode(config)), expected);
        UniswapV3MarketRisk otherRegistry = new UniswapV3MarketRisk(address(this));
        assertNotEq(otherRegistry.marketBinding(abi.encode(config)), expected);
        config.liquidityRoutes = new bytes(512);
        assertEq(risk.marketBinding(abi.encode(config)), expected);
        config.dexPool = address(0x1234);
        bytes32 otherMarket = risk.marketBinding(abi.encode(config));
        assertNotEq(otherMarket, expected);
        config.liquidityRoutes[255] = bytes1(uint8(1)); // maxExternalSwapUsd
        assertNotEq(risk.marketBinding(abi.encode(config)), otherMarket);
    }

    function testPublisherAndOneTimeProtocolLatchStayClosedWithRuntimeMargin()public{
        UniswapV3SuiteValidator v=_validator(new bytes32[](0));
        assertLe(address(v).code.length,23552,"keep one KiB for future changes");
        vm.prank(address(0xBEEF));vm.expectRevert();v.configureProtocol(bytes32("OTHER_V3"));
        v.configureProtocol(bytes32("SUSHISWAP_V3"));assertEq(v.protocolId(),bytes32("SUSHISWAP_V3"));
        vm.expectRevert();v.configureProtocol(bytes32("OTHER_V3"));
        DependencyBoundaryMock dependencies=new DependencyBoundaryMock();v.configureDependencyRegistry(dependencies);
        assertEq(address(v.dependencyRegistry()),address(dependencies));
        vm.expectRevert();v.configureDependencyRegistry(dependencies);
    }

    function testRogueAaveMarketRejectedAndApprovedMarketAccepted() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        v.validateConfiguration(abi.encode(config), G.Profile.DN);
        config.aavePool = address(rogue);
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config), G.Profile.DN);
        provider.setPool(address(rogue));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config), G.Profile.DN);
        config.aavePool = address(genuine);
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config), G.Profile.DN);
    }

    function testGovernedDependenciesAreExactAndAppendOnlyWithoutNewValidator() public {
        _exposed();
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        DependencyBoundaryMock dependencies = new DependencyBoundaryMock();
        v.configureDependencyRegistry(dependencies);
        vm.expectRevert(); v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        v.validateProposalConfiguration(abi.encode(config),G.Profile.EXPOSED);
        bytes memory descriptor = v.dependencyDescriptor(config, G.Profile.EXPOSED);
        dependencies.admit(descriptor);
        dependencies.approve(descriptor);
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        // A governance descriptor alone must not make a new oracle trusted.
        address original = config.feed0;
        config.feed0 = address(new IdentityFeed(IdentityFeed(original).underlyingFeed(),2000e8));
        vm.expectRevert(); v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        dependencies.admit(v.dependencyDescriptor(config, G.Profile.EXPOSED));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        dependencies.approve(v.dependencyDescriptor(config,G.Profile.EXPOSED));
        v.validateConfiguration(abi.encode(config),G.Profile.EXPOSED); // New approved wrapper needs no replacement validator.
        config.feed0 = original;
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        // An admitted but mismatched token/feed pair cannot reuse either proof.
        config.feed0 = config.feed1;
        dependencies.admit(v.dependencyDescriptor(config, G.Profile.EXPOSED));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        config.feed0 = original;
        DependencyBoundaryMock replacement = new DependencyBoundaryMock();
        vm.expectRevert(); v.configureDependencyRegistry(replacement);
    }

    function testGovernedFeeBoundsWithAdmittedDependencies() public {
        _exposed();
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        DependencyBoundaryMock dependencies = new DependencyBoundaryMock();
        v.configureDependencyRegistry(dependencies);
        dependencies.admit(v.dependencyDescriptor(config, G.Profile.EXPOSED));
        config.commissionBps = 1000;
        dependencies.approve(v.dependencyDescriptor(config, G.Profile.EXPOSED));
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        config.commissionBps = 2000;
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        config.commissionBps = 2001;
        vm.expectRevert(); v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
    }

    function testDependencyVoteCannotSubstituteReceivedLendingOrExternalSpenders() public {
        UniswapV3SuiteValidator v=_validator(new bytes32[](0));
        DependencyBoundaryMock dependencies=new DependencyBoundaryMock();
        v.configureDependencyRegistry(dependencies);
        dependencies.admit(v.dependencyDescriptor(config,G.Profile.DN));
        dependencies.approve(v.dependencyDescriptor(config,G.Profile.DN));
        v.validateConfiguration(abi.encode(config),G.Profile.DN);
        config.aavePool=address(rogue);
        dependencies.admit(v.dependencyDescriptor(config,G.Profile.DN));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config),G.Profile.DN);
        _exposed();
        LiquidityRoutes memory routes;routes.curve=address(rogueCurve);
        config.liquidityRoutes=abi.encode(routes);
        dependencies.admit(v.dependencyDescriptor(config,G.Profile.EXPOSED));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config),G.Profile.EXPOSED);
    }

    function testUnpinnedAaveProviderCannotAdmitDn() public {
        UniswapV3SuiteValidator v = new UniswapV3SuiteValidator(
            bindings, feedRoot, bytes32(0), sequencer, risk, address(0), address(0), new bytes32[](0)
        );
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config), G.Profile.DN);
    }

    function testUnlistedCurveAndOtherExternalTargetsRejected() public {
        _exposed();
        UniswapV3SuiteValidator temporary = _validator(new bytes32[](0));
        LiquidityRoutes memory routes;
        routes.curve = address(reviewedCurve);
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = temporary.venueLeaf(config.token0, config.token1, abi.encode(routes));
        UniswapV3SuiteValidator v = _validator(leaves);
        config.liquidityRoutes = abi.encode(routes);
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        routes.curve = address(rogueCurve);
        config.liquidityRoutes = abi.encode(routes);
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        address attacker = address(new IdentityCode());
        for (uint256 i; i < 7; ++i) {
            LiquidityRoutes memory changed;
            changed.curve = address(reviewedCurve);
            if (i == 0) changed.fluid = attacker;
            if (i == 1) changed.augustus = attacker;
            if (i == 2) changed.executor = attacker;
            if (i == 3) changed.executor2 = attacker;
            if (i == 4) changed.executor3 = attacker;
            if (i == 5) changed.executor4 = attacker;
            if (i == 6) changed.hedgeBridgeToken = attacker;
            config.liquidityRoutes = abi.encode(changed);
            vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
            v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        }
    }

    function testNoExternalVenueAndCanonicalAlternativeFeeRemainAllowed() public {
        _exposed();
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        LiquidityRoutes memory routes;
        routes.alternativeFee = 3000;
        config.liquidityRoutes = abi.encode(routes);
        v.validateConfiguration(abi.encode(config), G.Profile.EXPOSED);
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateAdditionalCapital(abi.encode(config), 10_000e8);
    }

    function testNewSourceCanUseTheQualifiedApprovedBackupOfASealedAsset() public {
        _exposed();
        UniswapV3SuiteValidator validator = _validator(new bytes32[](0));
        address t = bindings.treasury;
        address token = config.token0;
        address feed = config.feed0;
        bytes memory primary = config.token0Route;
        config.token0Route = "";
        config.conversionSlippageBps[0] = 0;
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,t,bindings.settlementUsdc);
        vm.mockCall(t,abi.encodeWithSignature("assetSealed(address)",token),abi.encode(true));
        vm.mockCall(t,abi.encodeWithSignature("effectiveConversionFeed(address)",token),abi.encode(feed));
        vm.mockCall(t,abi.encodeWithSignature("swapFeedMaxAges(address)",token),abi.encode(config.maxAge0));
        vm.mockCall(t,abi.encodeWithSignature("conversionPath(address)",token),abi.encode(primary));
        vm.mockCall(t,abi.encodeWithSignature("swapFeedSlippageBps(address)",token),abi.encode(uint16(100)));
        address unusable = address(new IdentityCode());
        vm.mockCall(t,abi.encodeWithSignature("conversionRouters(address)",token),abi.encode(unusable));
        address backupPolicy = address(new IdentityCode());
        vm.mockCall(t,abi.encodeWithSignature("conversionFallback()"),abi.encode(backupPolicy));
        bytes memory lookup = abi.encodeWithSignature("backups(address)",token);
        address approved = address(new IdentityPeriphery(bindings.uniswapFactory));
        vm.mockCall(backupPolicy,lookup,abi.encode(address(0),address(0),uint32(0),approved,config.fee));
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,t,bindings.settlementUsdc);
        validator.recordDossier(abi.encode(config),G.Profile.EXPOSED);
        IdentityV3Pool(config.dexPool).setLiquidity(1e8);
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,t,bindings.settlementUsdc);
        IdentityV3Pool(config.dexPool).setLiquidity(1e26);
        vm.mockCall(backupPolicy,lookup,abi.encode(address(0),address(0),uint32(0),address(0),uint24(0)));
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,t,bindings.settlementUsdc);
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        validator.recordDossier(abi.encode(config),G.Profile.EXPOSED);
        vm.mockCall(t,abi.encodeWithSignature("conversionRouters(address)",token),abi.encode(approved));
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,t,bindings.settlementUsdc);
    }

    function testNewSharedConversionPolicyNeedsSourceSizedThresholdAndLiquidRoute() public {
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,bindings.treasury,bindings.settlementUsdc);
        config.conversionMinUsdc[0] = 30e18;
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,bindings.treasury,bindings.settlementUsdc);
        config.conversionMinUsdc[0] = 1e18;
        config.conversionMaxInput[0] = 1e15;
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,bindings.treasury,bindings.settlementUsdc);
        config.conversionMaxInput[0] = 1e18;
        IdentityV3Pool(config.dexPool).setLiquidity(1e8);
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,bindings.treasury,bindings.settlementUsdc);
    }

    function testEachHopMustCoverTheSourceConversion() public {
        address middle = address(new IdentityToken());
        IdentityV3Pool first = new IdentityV3Pool(config.token0, middle, 500);
        IdentityV3Pool second = new IdentityV3Pool(middle, config.token1, 500);
        second.setPriceTick(0);
        vm.mockCall(bindings.uniswapFactory, abi.encodeWithSignature("getPool(address,address,uint24)",
            config.token0,middle,uint24(500)), abi.encode(address(first)));
        vm.mockCall(bindings.uniswapFactory, abi.encodeWithSignature("getPool(address,address,uint24)",
            middle,config.token1,uint24(500)), abi.encode(address(second)));
        config.token0Route = abi.encodePacked(config.token0,uint24(500),middle,uint24(500),config.token1);
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,bindings.treasury,bindings.settlementUsdc);
        second.setLiquidity(1e8);
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(config),bindings.uniswapFactory,bindings.treasury,bindings.settlementUsdc);
    }

    function testVenueLeafMatchesOfflineDeploymentTool() public {
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        LiquidityRoutes memory routes;
        routes.curve = address(10);
        uint256[3] memory chains = [uint256(31337),42161,8453];
        bytes32[3] memory expected = [
            bytes32(0xcb2772f1951a7f1830a2beb380b04ded466834566a1142fb9ae14146199f7db8),
            bytes32(0x80851dc9aa21c29f3b44e3a60ee1c631bec1b694a550679c533f42845bbfe9df),
            bytes32(0x318c86a5a6cc2d3c015673007c74ab1b4edab437f3f6ed99ff43221974501980)
        ];
        for (uint256 i; i < chains.length; ++i) {
            vm.chainId(chains[i]);
            assertEq(v.venueLeaf(address(1),address(2),abi.encode(routes)),expected[i]);
        }
    }

    function testExternalVenueNeedsSafeQualifiedCapacityAndCannotExceedIt() public {
        _exposed();
        UniswapV3SuiteValidator v = _validator(new bytes32[](0));
        LiquidityRoutes memory routes;
        routes.curve = address(reviewedCurve);
        routes.maxExternalSwapUsd = 1_000_000;
        routes.maxExternalTvlBps = 5_000;
        config.liquidityRoutes = abi.encode(routes);
        vm.mockCall(address(risk), abi.encodeWithSelector(UniswapV3MarketRisk.capacity.selector),
            abi.encode(uint256(10_000_000e8), uint256(1_000e8), uint256(0)));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateAdditionalCapital(abi.encode(config), 5_000_000e8);
        bytes32 evidence = keccak256("route stress review");
        vm.prank(address(0xBAD));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.setExternalRouteEnvelope(config.token0, config.token1, config.fee, config.liquidityRoutes,
            5_000_000, 1_000_000, 5_000, evidence);
        v.setExternalRouteEnvelope(config.token0, config.token1, config.fee, config.liquidityRoutes,
            5_000_000, 1_000_000, 5_000, evidence);
        // A governed validator can accept a registered venue identity. The
        // live factory still verifies the complete approved descriptor.
        DependencyBoundaryMock dependencies = new DependencyBoundaryMock();
        v.configureDependencyRegistry(dependencies);
        v.validateAdditionalCapital(abi.encode(config), 5_000_000e8);
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateAdditionalCapital(abi.encode(config), 5_000_001e8);
        uint24 firstFee = config.fee;
        address firstMarket = config.dexPool;
        config.fee = 3000;
        address secondMarket = address(new IdentityV3Pool(config.token0, config.token1, config.fee));
        config.dexPool = secondMarket;
        vm.mockCall(bindings.uniswapFactory, abi.encodeWithSignature("getPool(address,address,uint24)",
            config.token0, config.token1, config.fee), abi.encode(config.dexPool));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateAdditionalCapital(abi.encode(config), 5_000_000e8);
        v.setExternalRouteEnvelope(config.token0, config.token1, config.fee, config.liquidityRoutes,
            2_000_000, 1_000_000, 5_000, evidence);
        v.validateAdditionalCapital(abi.encode(config), 2_000_000e8);
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateAdditionalCapital(abi.encode(config), 2_000_001e8);
        config.fee = firstFee;
        config.dexPool = firstMarket;
        v.validateAdditionalCapital(abi.encode(config), 5_000_000e8);
        routes.maxExternalSwapUsd = 1_000_001;
        config.liquidityRoutes = abi.encode(routes);
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateAdditionalCapital(abi.encode(config), 5_000_000e8);
        routes.maxExternalSwapUsd = 1_000_000;
        config.liquidityRoutes = abi.encode(routes);
        v.setExternalRouteEnvelope(config.token0, config.token1, config.fee, config.liquidityRoutes, 0, 0, 0, evidence);
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.validateAdditionalCapital(abi.encode(config), 5_000_000e8);
        config.fee = 3000;
        config.dexPool = secondMarket;
        v.validateAdditionalCapital(abi.encode(config), 2_000_000e8);
        vm.mockCall(bindings.uniswapFactory, abi.encodeWithSignature("getPool(address,address,uint24)",
            config.token0, config.token1, uint24(100)), abi.encode(address(0)));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        v.setExternalRouteEnvelope(config.token0, config.token1, 100, config.liquidityRoutes,
            2_000_000, 1_000_000, 5_000, evidence);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {LiquidityRoutes} from "standard/interfaces/ILiquidityRoutes.sol";
import {PoolDependencyRotation} from "../src/PoolDependencyRotation.sol";
import {ExternalDependencyLib as RotationKeys} from "liquidhub-governance/ExternalDependencyLib.sol";
import {PoolExternalAddressReview} from "liquidhub-governance/PoolExternalAddressReview.sol";

import {GovernanceTreasuryInstallationGuard}from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";

import {SharedMarketDepositAssertions} from "./SharedMarketDepositAssertions.sol";
import {ObjectivePoolSafety} from "liquidhub-governance/ObjectivePoolSafety.sol";
import {LPPrincipalWitness} from "liquidhub-governance/LPPrincipalWitness.sol";
import {IObjectivePoolSafety} from "liquidhub-governance/interfaces/IObjectivePoolSafety.sol";
import {NativeFactoryFixture, StandardVault, StandardRangeManager, StandardEngine, StandardModule, StandardPause,
    DNVault, DNRangeManager, DNEngine, DNModule, DNPause, AaveHedgeManager, Treasury, SequencerCheckedAggregator,
    TechnicalGovernance, GovernanceMembership, GovernanceExposureJournal, GovernanceFeeRebate, PoolCatalogue,
    LiquidHubVaultRegistry, DepositorVoting, UniswapV3SuiteValidator, UniswapV3MarketRisk, F} from "./NativeFactoryFixture.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {IGovernanceExposureJournal, IGovernanceLifecycleRegistry, IPoolCatalogue, IGovernanceBountyRecipient}
    from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {IRangeStrategyEngine as IStandardStrategy} from "standard/interfaces/IRangeStrategyEngine.sol";
import {IRangeStrategyEngine as IDnStrategy} from "dn/interfaces/IRangeStrategyEngine.sol";
import {TreasuryPolicyLib} from "standard/TreasuryPolicyLib.sol";
import {MultiUserVault as StableVault} from "stable/MultiUserVault.sol";
import {RangeManager as StableRangeManager} from "stable/RangeManager.sol";
import {RangeStrategyEngine as StableEngine} from "stable/RangeStrategyEngine.sol";
import {SecureBotModule as StableModule} from "stable/SecureBotModule.sol";
import {PauseController as StablePause} from "stable/PauseController.sol";
import {IRangeStrategyEngine as IStableStrategy} from "stable/interfaces/IRangeStrategyEngine.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {AggregatorV3Interface} from "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {ISwapRouter} from "v3-periphery/contracts/interfaces/ISwapRouter.sol";

interface IBootstrapVault {
    function setRangeManager(address) external;
    function setHedgeManager(address) external;
    function setEmergencySafe(address) external;
    function setBotModule(address) external;
    function setupRangeManagerSafeAuthorization() external;
    function authorizeExecutorOnRangeManager(address,bool) external;
    function executeSafetyAdjustment(bytes calldata) external returns(bytes memory);
    function setMaxDepositUsd(uint256) external;
    function setDepositRefundDelay(uint256) external;
    function setDnDepositParams(uint16,uint256,uint256,uint256) external;
    function setDepositMaxCacheAge(uint256) external;
    function installEngineDepositorVoting(address,uint32[12] calldata,bool) external;
    function sealInstallation() external;
}

/// @notice Real Arbitrum markets/tokens/Aave, three manually installed suites,
/// one Treasury, and real position-based J0/J7/J14. No factory is deployed or
/// admitted. Wallet funding and future oracle timestamp refreshes are fixtures.
contract NativeInitialPoolsBootstrapForkTest is NativeFactoryFixture, SharedMarketDepositAssertions {
    address private constant USDT0 = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;
    address private constant USDT_FEED = 0x3f3f5dF88dC9F13eac63DF89EC16ef6e7E25DdE7;
    address private constant STABLE_POOL = 0xbE3aD6a5669Dc0B8b12FeBC03608860C31E2eef6;
    F.Suite[3] internal initial;
    F.PoolConfig[3] internal settings;
    address private wethFeed;
    address private usdcFeed;
    address private usdtFeed;
    int256 private ethPrice;
    int256 private usdPrice;
    int256 private usdtPrice;
    string private strategies;

    function setUp() public {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC",string(""));
        if(bytes(rpc).length==0){require(!vm.envOr("LIQUIDHUB_FULL_TESTS",false),"Initial pools fork RPC required");vm.skip(true);}
        vm.createSelectFork(rpc,516951710); vm.setEvmVersion("cancun");
        if (bytes(vm.envOr("POOL_COLLECTION_EXPORT", string(""))).length != 0) _beginOverlayRecording();
        strategies=vm.readFile(vm.envString("INITIAL_POOL_STRATEGIES_FILE"));
        founder=address(this);
        journal=new GovernanceExposureJournal(address(this));
        catalogue=new PoolCatalogue(founder,address(this),new GovernanceTreasuryInstallationGuard());
        address[] memory nominees=new address[](2);nominees[0]=alice;nominees[1]=bob;
        members=new GovernanceMembership(address(0xF002),founder,address(this),IGovernanceExposureJournal(address(journal)));
        gov=new TechnicalGovernance(founder,address(this),IGovernanceExposureJournal(address(journal)),IPoolCatalogue(address(catalogue)),members,nominees);
        members.configureGovernance(address(gov));catalogue.configureGovernance(address(gov));journal.configureCatalogue(IPoolCatalogue(address(catalogue)));
        registry=new LiquidHubVaultRegistry(address(this));registry.transferOwnership(address(gov));
        vm.prank(address(gov));registry.acceptOwnership();voting=new DepositorVoting(address(registry));
        treasury=this.deployFixtureTreasury(6e6,true,2e6);
        gov.configureSafetyVerifier(IObjectivePoolSafety(address(new ObjectivePoolSafety(address(gov),new LPPrincipalWitness()))));
        gov.configureProtocol(IGovernanceLifecycleRegistry(address(registry)),address(voting),IGovernanceBountyRecipient(address(treasury)));
        treasury.setRescueSafe(founder);treasury.setCompany(founder);
        treasury.installGovernancePolicy(address(gov),address(catalogue),address(registry));
        wethFeed=address(new SequencerCheckedAggregator(ETH_FEED,SEQUENCER,3600));
        usdcFeed=address(new SequencerCheckedAggregator(USDC_FEED,SEQUENCER,3600));
        usdtFeed=address(new SequencerCheckedAggregator(USDT_FEED,SEQUENCER,3600));
        (,ethPrice,,,)=AggregatorV3Interface(ETH_FEED).latestRoundData();
        (,usdPrice,,,)=AggregatorV3Interface(USDC_FEED).latestRoundData();
        (,usdtPrice,,,)=AggregatorV3Interface(USDT_FEED).latestRoundData();
        bytes32 ethLeaf=_leaf(WETH,wethFeed);bytes32 usdLeaf=_leaf(USDC,usdcFeed);bytes32 usdtLeaf=_leaf(USDT0,usdtFeed);
        marketRisk=new UniswapV3MarketRisk(address(registry));
        F.ChainBindings memory bindings=F.ChainBindings(founder,address(gov),address(registry),address(voting),address(journal),address(treasury),UNI_FACTORY,NPM,ROUTER,USDC,wethFeed,founder);
        validator=new UniswapV3SuiteValidator(bindings,_pair(_pair(ethLeaf,usdLeaf),usdtLeaf),keccak256(abi.encode(block.chainid,USDC,USDT0,bytes32("STABLE"))),SEQUENCER,marketRisk,0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb,AAVE,new bytes32[](0));
        _checkpointQuoteState();
        for(uint8 i;i<3;++i){settings[i]=_configurationFor(i);initial[i]=_deployDirect(i,settings[i]);_source(initial[i],i==1);_checkpointQuoteState();}
        _asset(WETH,wethFeed,500,1 ether);_asset(USDC,usdcFeed,0,0);_asset(USDT0,usdtFeed,100,1000e6);
        treasury.setWrappedNative(WETH);treasury.sealConfiguration();
        for(uint8 i;i<3;++i){_configureDirect(initial[i],settings[i],i);gov.registerBootstrapVault(initial[i].vault,initial[i].engine,initial[i].hedge,settings[i].modelId,i==1?1:i==2?2:0,bytes32("UNISWAP_V3"),1);_checkpointQuoteState();}
    }

    function _leaf(address token,address feed) private view returns(bytes32){return keccak256(abi.encode(block.chainid,token,feed,uint32(172800),bytes32("USD")));}
    function _u(string memory prefix,string memory field) private view returns(uint256){return vm.parseJsonUint(strategies,string.concat(".",prefix,".",field));}
    function _initial(string memory p) private view returns(StandardEngine.InitialConfig memory c){
        c=StandardEngine.InitialConfig(uint32(_u(p,"epochSeconds")),uint32(_u(p,"tacticalHorizonSeconds")),uint32(_u(p,"strategicHorizonSeconds")),uint32(_u(p,"decisionValiditySeconds")),uint32(_u(p,"rebalanceCooldownSeconds")),uint32(_u(p,"maxOutOfRangeSeconds")),uint16(_u(p,"fallbackRangeUpTicks")),uint16(_u(p,"fallbackRangeDownTicks")),uint16(_u(p,"minHalfRangeTicks")),uint16(_u(p,"maxHalfRangeTicks")),uint16(_u(p,"maxSkewBps")),uint16(_u(p,"minEdgeBps")),uint16(_u(p,"tailRiskBps")),uint16(_u(p,"learningInfluenceBps")),uint16(_u(p,"maxLearningInfluenceBps")),uint16(_u(p,"maxCenterMoveBps")),uint16(_u(p,"maxWidthChangeBps")),uint16(_u(p,"transitionCostBps")),uint16(_u(p,"dnMinStressHfBps")));
    }
    function _configurationFor(uint8 index) private view returns(F.PoolConfig memory c){
        bool stable=index==2;bool dn=index==1;
        c.instanceId=keccak256(abi.encode("INITIAL_ONLY",index));c.modelId=keccak256(abi.encode("INITIAL_MODEL",index));
        c.token0=stable?USDC:WETH;c.token1=stable?USDT0:USDC;c.dexPool=stable?STABLE_POOL:IV3BootstrapFactory(UNI_FACTORY).getPool(WETH,USDC,500);
        c.feed0=stable?usdcFeed:wethFeed;c.feed1=stable?usdtFeed:usdcFeed;c.maxAge0=172800;c.maxAge1=172800;c.fee=stable?100:500;c.decimals0=stable?6:18;c.decimals1=6;
        c.depositCooldown=4 hours;c.depositMaxCacheAge=900;c.refundDelay=24 hours;c.dailyBotLimit=200;c.minDepositUsdE8=10e8;c.maxDepositUsdE8=2000e8;c.initMultiSwapTvl=10000;c.commissionBps=1000;c.botOperator=address(0xB07);
        StandardEngine.InitialConfig memory cfg=_initial(stable?"STABLE":dn?"DN":"EXPOSED");c.strategyConfig=abi.encode(cfg);
        if(stable)c.stableVotingBounds=[uint32(200),500,50,7200,28800,7200,1000,2500,500,2000,4000,500];
        if(dn){
            DNEngine.InitialConfig memory d=DNEngine.InitialConfig(cfg.epochSeconds,cfg.tacticalHorizonSeconds,cfg.strategicHorizonSeconds,cfg.decisionValiditySeconds,cfg.rebalanceCooldownSeconds,cfg.maxOutOfRangeSeconds,cfg.fallbackRangeUpTicks,cfg.fallbackRangeDownTicks,cfg.minHalfRangeTicks,cfg.maxHalfRangeTicks,cfg.maxSkewBps,cfg.minEdgeBps,cfg.tailRiskBps,cfg.learningInfluenceBps,cfg.maxLearningInfluenceBps,cfg.maxCenterMoveBps,cfg.maxWidthChangeBps,cfg.transitionCostBps,cfg.dnMinStressHfBps,uint16(_u("DN","dnHedgeOnlyMinEdgeBps")),uint16(_u("DN","dnMinHedgeDeltaBps")));
            c.strategyConfig=abi.encode(d);c.aavePool=AAVE;(,c.aTokenCollateral,)=_reserve(AAVE,USDC);(,,c.variableDebtVolatile)=_reserve(AAVE,WETH);
            (uint256 reserve,,)=_reserve(AAVE,USDC);c.hedgeParameters=[uint16(2000),100,15000,uint16((reserve>>16)&65535)];c.hedgeCriticalBps=2475;c.hedgeAdjustCooldown=14400;
        }
        c.token0Route=stable?bytes(""):abi.encodePacked(WETH,uint24(500),USDC);c.token1Route=stable?abi.encodePacked(USDT0,uint24(100),USDC):bytes("");
        uint8 t=stable?1:0;c.conversionMaxInput[t]=stable?1000e6:1 ether;c.conversionMinUsdc[t]=1e6;c.conversionCooldown[t]=1 hours;c.conversionSlippageBps[t]=100;
        bytes32 e=_leaf(WETH,wethFeed);bytes32 u=_leaf(USDC,usdcFeed);bytes32 t0=_leaf(USDT0,usdtFeed);
        if(stable){c.feed0Proof=new bytes32[](2);c.feed0Proof[0]=e;c.feed0Proof[1]=t0;c.feed1Proof=new bytes32[](1);c.feed1Proof[0]=_pair(e,u);}
        else{c.feed0Proof=new bytes32[](2);c.feed0Proof[0]=u;c.feed0Proof[1]=t0;c.feed1Proof=new bytes32[](2);c.feed1Proof[0]=e;c.feed1Proof[1]=t0;}
        c.calibrationDigest=sha256(bytes(strategies));c.operationalEvidenceDigest=keccak256("INITIAL_THREE_LOCAL_TEST");
        c.maxPoolTvlUsd=5000000;
        validator.validateConfiguration(abi.encode(c),stable?G.Profile.STABLE:dn?G.Profile.DN:G.Profile.EXPOSED);
    }
    function _deployDirect(uint8 index,F.PoolConfig memory c) private returns(F.Suite memory s){
        if(index==2){
            s.pause=address(new StablePause(founder,c.depositCooldown));
            s.vault=address(new StableVault(address(1),c.token0,c.token1,s.pause,address(treasury),c.commissionBps,c.minDepositUsdE8));
            s.rangeManager=address(new StableRangeManager(s.vault,s.pause,NPM,UNI_FACTORY,c.token0,c.token1,c.fee,c.decimals0,c.decimals1,ROUTER,WETH,address(treasury),c.initMultiSwapTvl));
            s.engine=address(new StableEngine(s.rangeManager,address(0),address(treasury),IStableStrategy.StrategyProfile.STABLE,abi.decode(c.strategyConfig,(StableEngine.InitialConfig))));
            s.module=address(new StableModule(founder,c.botOperator,s.rangeManager,s.engine,s.vault,s.pause,address(treasury),c.dailyBotLimit));
            assertEq(StableRangeManager(s.rangeManager).swapBridgeToken(),WETH);
        }else if(index==0){
            s.pause=address(new StandardPause(founder,c.depositCooldown));
            s.vault=address(new StandardVault(address(1),c.token0,c.token1,s.pause,address(treasury),c.commissionBps,c.minDepositUsdE8));
            s.rangeManager=address(new StandardRangeManager(s.vault,s.pause,NPM,UNI_FACTORY,c.token0,c.token1,c.fee,c.decimals0,c.decimals1,ROUTER,address(treasury),c.initMultiSwapTvl));
            s.engine=address(new StandardEngine(s.rangeManager,address(0),address(treasury),IStandardStrategy.StrategyProfile.EXPOSED,abi.decode(c.strategyConfig,(StandardEngine.InitialConfig))));
            s.module=address(new StandardModule(founder,c.botOperator,s.rangeManager,s.engine,s.vault,s.pause,address(treasury),c.dailyBotLimit));
        }else{
            s.pause=address(new DNPause(founder,c.depositCooldown));
            s.vault=address(new DNVault(address(1),WETH,USDC,s.pause,address(treasury),c.commissionBps,c.minDepositUsdE8));
            s.hedge=address(new AaveHedgeManager(founder,s.vault,AAVE,USDC,WETH,c.aTokenCollateral,c.variableDebtVolatile,ROUTER,500));
            s.rangeManager=address(new DNRangeManager(s.vault,s.pause,NPM,UNI_FACTORY,WETH,USDC,500,18,6,ROUTER,address(treasury),c.initMultiSwapTvl));
            s.engine=address(new DNEngine(s.rangeManager,s.hedge,address(treasury),IDnStrategy.StrategyProfile.DELTA_NEUTRAL,abi.decode(c.strategyConfig,(DNEngine.InitialConfig))));
            s.module=address(new DNModule(founder,c.botOperator,s.rangeManager,s.engine,s.vault,s.pause,s.hedge,address(treasury),c.dailyBotLimit));
        }
        s.rebate=address(new GovernanceFeeRebate(s.vault,s.rangeManager,address(gov),address(treasury),IERC20(c.token0),IERC20(c.token1),c.commissionBps, address(0), address(0)));
        IBootstrapVault(s.vault).setRangeManager(s.rangeManager);if(s.hedge!=address(0))IBootstrapVault(s.vault).setHedgeManager(s.hedge);
        IBootstrapVault(s.vault).executeSafetyAdjustment(abi.encodeWithSignature("setStrategyEngine(address,address)",s.engine,s.module));
    }
    function _source(F.Suite memory s,bool dn) private{
        address[] memory actors=new address[](dn?6:5);actors[0]=s.vault;actors[1]=s.rangeManager;actors[2]=s.engine;actors[3]=s.module;actors[4]=s.rebate;if(dn)actors[5]=s.hedge;
        treasury.installRevenueSource(s.vault,actors);treasury.authorizeRangeManager(s.rangeManager,true);treasury.authorizeStrategyEngine(s.engine,true);treasury.authorizeVault(s.vault,true);if(dn)treasury.authorizeHedgeManager(s.hedge,true);
        treasury.sealRevenueSource(s.vault);treasury.setSourceBounty(s.vault,0,2e6,6e6);treasury.setSourceBounty(s.vault,1,1e5,1e6);treasury.setSourceBounty(s.vault,2,25e4,5e6);if(dn)treasury.setSourceBounty(s.vault,3,25e4,3e6);
    }
    function _asset(address token,address feed,uint24 fee,uint256 cap) private{
        treasury.setSwapFeed(token,feed,100,172800);
        if(token!=USDC){treasury.setSwapPoolFee(token,fee);treasury.setPublicConversion(token,cap,1e6,1 hours);}
        treasury.sealAsset(token);
    }
    function _configureDirect(F.Suite memory s,F.PoolConfig memory c,uint8 index) private{
        IBootstrapVault v=IBootstrapVault(s.vault);v.setBotModule(s.module);v.setEmergencySafe(founder);v.setupRangeManagerSafeAuthorization();
        v.authorizeExecutorOnRangeManager(s.module,true);v.authorizeExecutorOnRangeManager(founder,false);
        v.executeSafetyAdjustment(abi.encodeWithSignature("configureSlippage(uint24)",uint24(100)));
        v.executeSafetyAdjustment(abi.encodeWithSignature("configureTolerance(uint16)",uint16(50)));
        v.executeSafetyAdjustment(abi.encodeWithSignature("configurePriceFeeds(address,address,address)",c.feed0,c.feed1,wethFeed));
        v.executeSafetyAdjustment(abi.encodeWithSignature("setOracleParams(uint16,uint32,uint32)",uint16(100),c.maxAge0,c.maxAge1));
        if(c.liquidityRoutes.length!=0)v.executeSafetyAdjustment(abi.encodeWithSignature("configureLiquidityRoutes(bytes)",c.liquidityRoutes));
        v.setDepositMaxCacheAge(c.depositMaxCacheAge);
        if(index==1)v.setDnDepositParams(300,50e8,c.maxDepositUsdE8,c.refundDelay);else{v.setMaxDepositUsd(c.maxDepositUsdE8);v.setDepositRefundDelay(c.refundDelay);}
        StandardPause pc=StandardPause(s.pause);pc.bindVault(s.vault);pc.installGovernance(address(gov),address(registry),address(voting),address(journal),s.rebate);
        _installMatchingMarket(pc,c);
        v.installEngineDepositorVoting(address(voting),c.stableVotingBounds,index==2);
        if(index==1){
            AaveHedgeManager h=AaveHedgeManager(s.hedge);v.authorizeExecutorOnRangeManager(s.hedge,true);
            h.setCriticalHedgeBps(c.hedgeCriticalBps);h.setAdjustHedgeConfig([s.rangeManager,address(treasury),NPM,c.dexPool],c.hedgeParameters);
            h.setOperationalHfBufferBps(5000);h.setHfRepairConfig(14000,1e8);h.setHedgeAdjustCooldown(c.hedgeAdjustCooldown);h.installDepositorVoting(address(voting));h.sealInstallation();
        }
        v.sealInstallation();
    }
    function _installMatchingMarket(StandardPause control, F.PoolConfig memory config) private {
        address realMarket = config.dexPool;
        config.dexPool = realMarket == STABLE_POOL ? IV3BootstrapFactory(UNI_FACTORY).getPool(WETH,USDC,500) : STABLE_POOL;
        assertNotEq(config.dexPool, realMarket);
        vm.expectRevert(StandardPause.MarketBindingMismatch.selector);
        control.installMarketRiskGate(address(validator),abi.encode(config));
        assertEq(control.marketRiskGate(), address(0));
        config.dexPool = realMarket;
        control.installMarketRiskGate(address(validator),abi.encode(config));
        assertEq(control.marketRiskGate(), address(validator));
    }
    function _fresh() internal{
        address[3] memory feeds=[ETH_FEED,USDC_FEED,USDT_FEED];int256[3] memory prices=[ethPrice,usdPrice,usdtPrice];
        for(uint8 i;i<3;++i)vm.mockCall(feeds[i],abi.encodeWithSignature("latestRoundData()"),abi.encode(uint80(1),prices[i],block.timestamp,block.timestamp,uint80(1)));
        for(uint8 i;i<3;++i)StandardRangeManager(initial[i].rangeManager).refreshPriceCache();
    }
    function _invest(uint8 i,address user,uint256 usdcAmount) private{
        _investInSuite(initial[i],settings[i],user,usdcAmount);
    }
    function _investInSuite(F.Suite memory s,F.PoolConfig memory c,address user,uint256 stableAmount) private {
        address asset = c.token0 == USDC || c.token1 == USDC ? USDC : USDT0;
        deal(asset,user,stableAmount);
        vm.startPrank(user);IERC20(asset).approve(s.vault,stableAmount);StandardVault(payable(s.vault)).deposit(c.token0==asset?stableAmount:0,c.token1==asset?stableAmount:0);vm.stopPrank();
        if(StandardEngine(s.engine).checkpointDue()){vm.prank(keeper);StandardEngine(s.engine).checkpointMarketState();}
        (bool zero,uint256 amount)=StandardVault(payable(s.vault)).getDepositSwapParams();
        uint256[] memory ins=new uint256[](amount==0?0:1);uint256[] memory outs=new uint256[](amount==0?0:1);
        if(amount!=0){(uint128 p0,uint128 p1,,,,)=StandardRangeManager(s.rangeManager).priceCache();ins[0]=amount;outs[0]=zero?amount*uint256(p0)*10**c.decimals1/uint256(p1)/10**c.decimals0*99/100:amount*uint256(p1)*10**c.decimals0/uint256(p0)/10**c.decimals1*99/100;}
        vm.prank(keeper);StandardVault(payable(s.vault)).processDepositPermissionless(ins,outs,zero?c.token0:c.token1,zero?c.token1:c.token0);
    }
    function _mintAll() private{_invest(0,bob,600e6);_invest(1,alice,50e6);_invest(2,alice,600e6);}

    function _advanceToLiveFloorQuotes() private {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.roll(vm.getBlockNumber() + 1);
        _fresh();
        _refreshFloorPeers(registry, keeper);
    }

    function testRotationArbitrumLostOracleRequiresIndependentFreshConfirmation() public {
        PoolDependencyRotation rotation=validator.dependencyRotation();
        PoolExternalAddressReview review=catalogue.externalAddressReview();
        address next=address(new SequencerCheckedAggregator(USDC_FEED,SEQUENCER,3600));
        address same=address(new SequencerCheckedAggregator(USDC_FEED,SEQUENCER,3600));
        address secondary=makeAddr("independent price feed");
        vm.etch(secondary,hex"60006000fd");
        vm.mockCall(secondary,abi.encodeWithSignature("decimals()"),abi.encode(uint8(8)));
        address confirmation=address(new SequencerCheckedAggregator(secondary,SEQUENCER,3600));
        review.approveToken(42161,USDC);
        review.approveUsdOracle(42161,USDC,next,172800,6);
        review.approveUsdOracle(42161,USDC,same,172800,6);
        review.approveUsdOracle(42161,USDC,confirmation,172800,6);
        address v=initial[0].vault;
        vm.etch(usdcFeed,hex"");
        vm.expectRevert();rotation.scheduleReplacement(v,1,next,address(0),bytes32("outage"));
        vm.expectRevert();rotation.scheduleReplacement(v,1,next,same,bytes32("outage"));
        vm.mockCall(secondary,abi.encodeWithSignature("latestRoundData()"),abi.encode(uint80(1),usdPrice*101/100,block.timestamp,block.timestamp,uint80(1)));
        vm.expectRevert();rotation.scheduleReplacement(v,1,next,confirmation,bytes32("outage"));
        vm.mockCall(secondary,abi.encodeWithSignature("latestRoundData()"),abi.encode(uint80(1),usdPrice,block.timestamp,block.timestamp,uint80(1)));
        bytes32 id=rotation.scheduleReplacement(v,1,next,confirmation,bytes32("outage"));
        vm.warp(vm.getBlockTimestamp()+48 hours+1);vm.roll(vm.getBlockNumber()+1);_fresh();
        vm.expectRevert();rotation.executeReplacement(v,id);
        vm.mockCall(secondary,abi.encodeWithSignature("latestRoundData()"),abi.encode(uint80(2),usdPrice,block.timestamp,block.timestamp,uint80(2)));
        rotation.executeReplacement(v,id);
        (,address actual)=StandardRangeManager(initial[0].rangeManager).oracleFeeds();
        assertEq(actual,next);
    }

    function testRotationArbitrumVeloraRequiresPairedApprovalAndEqualCapacity() public {
        LiquidityRoutes memory r;
        r.augustus=makeAddr("reviewed augustus");r.executor=makeAddr("old executor");
        r.minVeloraTvlUsd=10000;r.maxExternalSwapUsd=20000;r.maxExternalTvlBps=200;
        address next=makeAddr("new executor");
        vm.etch(r.augustus,hex"00");vm.etch(r.executor,hex"00");vm.etch(next,hex"00");
        bytes32[] memory leaves=new bytes32[](1);
        leaves[0]=validator.venueLeaf(USDC,USDT0,abi.encode(r));
        validator=new UniswapV3SuiteValidator(validator.chainBindings(),validator.usdFeedsRoot(),validator.stablePairsRoot(),
            SEQUENCER,marketRisk,validator.approvedAaveProvider(),AAVE,leaves);
        PoolDependencyRotation rotation=validator.dependencyRotation();
        PoolExternalAddressReview review=catalogue.externalAddressReview();
        validator.setExternalRouteEnvelope(USDC,USDT0,100,abi.encode(r),500000,20000,200,bytes32("qualified"));
        F.Suite memory peer=_addExposedPeer(true,abi.encode(r));
        review.approveVelora(42161,r.augustus);
        vm.expectRevert();rotation.scheduleReplacement(peer.vault,6,next,address(0),bytes32("swap"));
        review.approveVeloraExecutor(42161,r.augustus,next);
        r.executor=next;
        validator.setExternalRouteEnvelope(USDC,USDT0,100,abi.encode(r),600000,20000,200,bytes32("different"));
        vm.expectRevert();rotation.scheduleReplacement(peer.vault,6,next,address(0),bytes32("swap"));
        validator.setExternalRouteEnvelope(USDC,USDT0,100,abi.encode(r),500000,20000,200,bytes32("qualified"));
        bytes32 id=rotation.scheduleReplacement(peer.vault,6,next,address(0),bytes32("swap"));
        vm.warp(vm.getBlockTimestamp()+48 hours);vm.roll(vm.getBlockNumber()+1);_fresh();
        rotation.executeReplacement(peer.vault,id);
        assertEq(StandardRangeManager(peer.rangeManager).liquidityRoutes().executor,next);
        assertEq(rotation.reviewedRoute(peer.pause),keccak256(abi.encode(r)));
        _investInSuite(peer,abi.decode(StandardPause(peer.pause).marketRiskConfiguration(),(F.PoolConfig)),alice,100e6);
    }

    function testRotationArbitrumOracleAcrossAllProfilesWithLpExits() public {
        _mintAll();
        PoolDependencyRotation rotation=validator.dependencyRotation();
        PoolExternalAddressReview review=catalogue.externalAddressReview();
        assertEq(address(review),address(uint160(uint256(keccak256(abi.encodePacked(hex"d694",address(catalogue),hex"02"))))));
        assertEq(review.suspensionMappingSlot(),2);
        address next=address(new SequencerCheckedAggregator(USDC_FEED,SEQUENCER,3600));
        vm.expectRevert(); rotation.scheduleReplacement(initial[0].vault,1,next,address(0),bytes32("USD"));
        review.approveToken(42161,USDC);
        review.approveUsdOracle(42161,USDC,next,172800,6);
        bytes32 key=RotationKeys.dependencyKey(42161,1,USDC,next,keccak256(abi.encode(uint32(172800),uint8(6))));
        assertEq(uint256(vm.load(address(review),keccak256(abi.encode(key,uint256(0))))),1);
        bytes32[3] memory ids;
        for(uint8 i;i<3;i++){
            address v=initial[i].vault;
            uint8 role=i==2?0:1;
            vm.prank(bob);vm.expectRevert(PoolDependencyRotation.Unauthorized.selector);
            rotation.scheduleReplacement(v,role,next,address(0),bytes32("USD"));
            ids[i]=rotation.scheduleReplacement(v,role,next,address(0),bytes32("USD"));
            vm.expectRevert();rotation.scheduleReplacement(v,role,next,address(0),bytes32("USD"));
            vm.prank(address(gov));vm.expectRevert();StandardPause(initial[i].pause).applyReviewedDependency(role,next,"","");
            StandardPause(initial[i].pause).pauseInflows();
        }
        vm.warp(vm.getBlockTimestamp()+48 hours-1);
        vm.expectRevert(PoolDependencyRotation.NotReady.selector);rotation.executeReplacement(initial[0].vault,ids[0]);
        vm.warp(vm.getBlockTimestamp()+1);vm.roll(vm.getBlockNumber()+1);_fresh();
        vm.prank(bob);vm.expectRevert(PoolDependencyRotation.Unauthorized.selector);rotation.executeReplacement(initial[0].vault,ids[0]);
        review.setDependencySuspended(key,true,bytes32("suspended"));
        vm.expectRevert(abi.encodeWithSelector(PoolDependencyRotation.MissingApproval.selector,key));
        rotation.executeReplacement(initial[0].vault,ids[0]);
        review.setDependencySuspended(key,false,bytes32("cleared"));
        for(uint8 i;i<3;i++){
            F.Suite memory s=initial[i];
            rotation.executeReplacement(s.vault,ids[i]);
            (address first,address second)=StandardRangeManager(s.rangeManager).oracleFeeds();
            assertEq(i==2?first:second,next);
            F.PoolConfig memory c=abi.decode(StandardPause(s.pause).marketRiskConfiguration(),(F.PoolConfig));
            assertEq(c.commissionBps,settings[i].commissionBps);
            assertEq(c.feed0,first);assertEq(c.feed1,second);
            assertTrue(StandardPause(s.pause).emergencyDepositsBlocked());
            vm.expectRevert();rotation.executeReplacement(s.vault,ids[i]);
            StandardVault source=StandardVault(payable(s.vault));
            vm.prank(keeper);source.syncFeesForDeposits();
            vm.prank(i==0?bob:alice);source.withdrawPercentage(100);
            assertEq(source.totalShares(),1_000_000);
        }
        assertEq(address(treasury.swapFeeds(USDC)),usdcFeed);
    }

    function testRotationArbitrumRouterCancellationAndDnAtomicity() public {
        PoolDependencyRotation rotation=validator.dependencyRotation();
        PoolExternalAddressReview review=catalogue.externalAddressReview();
        address next=makeAddr("replacement-router");
        vm.etch(next,ROUTER.code);
        address v=initial[1].vault;
        vm.prank(bob);vm.expectRevert();review.approveReplacementRouter(42161,UNI_FACTORY,next);
        review.approveReplacementRouter(42161,UNI_FACTORY,next);
        vm.expectRevert();rotation.scheduleReplacement(v,10,next,address(0),bytes32("assets"));
        vm.expectRevert();rotation.scheduleReplacement(v,2,next,address(0),0);
        bytes32 id=rotation.scheduleReplacement(v,2,next,address(0),bytes32("verified router"));
        vm.prank(bob);vm.expectRevert();rotation.cancelReplacement(v,id);
        rotation.cancelReplacement(v,id);
        bytes32 replacementId=rotation.scheduleReplacement(v,2,next,address(0),bytes32("verified router"));
        assertNotEq(id,replacementId);
        vm.warp(vm.getBlockTimestamp()+48 hours);vm.roll(vm.getBlockNumber()+1);_fresh();
        vm.expectRevert();rotation.executeReplacement(v,id);
        vm.etch(next,bytes.concat(ROUTER.code,hex"00"));
        vm.expectRevert();rotation.executeReplacement(v,replacementId);
        vm.etch(next,ROUTER.code);
        rotation.executeReplacement(v,replacementId);
        (address originalRouter,address currentRouter)=rotation.changes(v,2);
        assertEq(originalRouter,ROUTER);assertEq(currentRouter,next);
        assertEq(address(AaveHedgeManager(initial[1].hedge).swapRouter()),next);
        assertEq(address(StandardRangeManager(initial[1].rangeManager).swapRouter()),next);
        assertEq(address(StandardRangeManager(initial[0].rangeManager).swapRouter()),ROUTER);
        _invest(1,alice,50e6);
        assertGt(StandardVault(payable(v)).totalShares(),1_000_000);
        for(uint8 i;i<2;++i){
            address spender=i==0?next:ROUTER;
            assertEq(IERC20(WETH).allowance(initial[1].rangeManager,spender),0);
            assertEq(IERC20(USDC).allowance(initial[1].rangeManager,spender),0);
            assertEq(IERC20(WETH).allowance(initial[1].hedge,spender),0);
            assertEq(IERC20(USDC).allowance(initial[1].hedge,spender),0);
        }
    }

    function testAllThreeProfilesRequireFreshInRangeFloorWitnesses() public {
        _mintAll();
        _advanceToLiveFloorQuotes();
        for (uint8 i; i < 3; ++i) _assertFloorRangeOnFork(registry, initial[i].vault, keeper);
    }

    function testThreeNativeProfilesInstalledBeforeGovernanceWithoutFactory() public view{
        assertFalse(gov.installationSealed());assertEq(gov.openedAt(),0);assertEq(address(factory),address(0));assertEq(journal.sourceCount(),3);
        assertTrue(treasury.configurationSealed());assertEq(treasury.installer(),address(0));
        for(uint8 i;i<3;++i){assertTrue(StandardVault(payable(initial[i].vault)).installationSealed());assertTrue(registry.isRegistered(initial[i].vault));assertEq(treasury.sourceOf(initial[i].rebate),initial[i].vault);assertEq(uint8(StandardEngine(initial[i].engine).profile()),i==1?1:i==2?2:0);}
    }
    function testInitialThreePoolsDepositBlockKeepsPublicMaintenanceRefundsAndLpExits() public {
        _mintAll();
        _advanceToLiveFloorQuotes();
        address queued = address(0xB10C);
        for (uint8 i; i < 3; ++i) {
            StandardVault source = StandardVault(payable(initial[i].vault));
            assertFalse(StandardPause(address(source)).inflowsPaused());
            assertTrue(StandardPause(address(source)).acceptsMinimumDeposit());
            (uint256 units, uint256 token, uint256 p0, uint256 p1, uint256 room) = StandardPause(address(source)).minimumDepositQuote();
            uint256 minimum = units * (token == 0 ? p0 : p1) / 1e18;
            assertGe(minimum, source.minDepositUSD());
            assertGe(room, minimum);
            deal(USDC, queued, 50e6);
            vm.startPrank(queued);
            IERC20(USDC).approve(address(source), 50e6);
            source.deposit(i == 2 ? 50e6 : 0, i == 2 ? 0 : 50e6);
            vm.stopPrank();
            StandardPause(initial[i].pause).pauseInflows();
            assertTrue(StandardPause(address(source)).inflowsPaused());
            assertFalse(StandardPause(address(source)).acceptsMinimumDeposit());
            StandardPause(initial[i].pause).pauseWithdrawals();
        }
        vm.warp(vm.getBlockTimestamp() + 8 days);
        vm.roll(vm.getBlockNumber() + 1);
        _fresh();
        for (uint8 i; i < 3; ++i) {
            F.Suite memory s = initial[i];
            StandardVault source = StandardVault(payable(s.vault));
            StandardPause control = StandardPause(s.pause);
            assertTrue(control.emergencyDepositsBlocked());
            assertFalse(control.withdrawalsPaused());
            assertFalse(control.exitOnly());
            assertEq(control.lifecycle(), 0);
            vm.prank(keeper); vm.expectRevert(StandardPause.E_PAUSED.selector); source.deposit(0, 0);
            (bool zero, uint256 amount) = source.getDepositSwapParams();
            uint256[] memory inputs = new uint256[](amount == 0 ? 0 : 1);
            uint256[] memory outputs = new uint256[](inputs.length);
            if (amount != 0) {
                (uint128 p0, uint128 p1,,,,) = StandardRangeManager(s.rangeManager).priceCache();
                inputs[0] = amount;
                uint256 unit0 = 10 ** uint256(settings[i].decimals0);
                uint256 unit1 = 10 ** uint256(settings[i].decimals1);
                outputs[0] = zero ? amount * uint256(p0) * unit1 / uint256(p1) / unit0 * 99 / 100
                    : amount * uint256(p1) * unit0 / uint256(p0) / unit1 * 99 / 100;
            }
            vm.prank(keeper); vm.expectRevert(StandardPause.E_PAUSED.selector);
            source.processDepositPermissionless(inputs, outputs, zero ? settings[i].token0 : settings[i].token1,
                zero ? settings[i].token1 : settings[i].token0);
            vm.prank(keeper); source.refundStaleHeadDeposit();
            assertFalse(source.hasPendingDeposit(queued));
            assertEq(IERC20(USDC).balanceOf(queued), uint256(i + 1) * 50e6);
            StandardRangeManager(s.rangeManager).refreshPriceCache();
            vm.prank(keeper); StandardEngine(s.engine).checkpointMarketState();
            vm.prank(keeper); source.syncFeesForDeposits();
            vm.prank(i == 0 ? bob : alice); source.withdrawPercentage(100);
            assertEq(source.totalShares(), 1_000_000);
            assertTrue(control.inflowsPaused());
            assertFalse(control.withdrawalsPaused());
            control.unpauseInflows();
            assertFalse(StandardPause(address(source)).inflowsPaused());
        }
    }

    function testSharedMarketMinimumDepositsAndDuplicateProtectionAcrossInitialProfiles() public {
        _mintAll();
        _advanceToLiveFloorQuotes();
        F.PoolConfig memory c = settings[0];
        c.instanceId = keccak256("another name for the same EXPOSED market");
        F.Suite memory duplicate = _deployDirect(0,c);
        TreasuryPolicyLib.CompanyAsset[2] memory assets;
        assets[0] = TreasuryPolicyLib.CompanyAsset(WETH,wethFeed,c.maxAge0,c.token0Route,c.conversionMaxInput[0],
            c.conversionMinUsdc[0],c.conversionCooldown[0],c.conversionSlippageBps[0]);
        assets[1] = TreasuryPolicyLib.CompanyAsset(USDC,usdcFeed,c.maxAge1,hex"",0,0,0,0);
        treasury.installCompanySource([duplicate.vault,duplicate.rangeManager,duplicate.engine,duplicate.module,duplicate.hedge,duplicate.rebate],assets);
        _configureDirect(duplicate,c,0);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.DuplicatePool.selector,initial[0].vault));
        gov.registerBootstrapVault(duplicate.vault,duplicate.engine,duplicate.hedge,c.modelId,0,bytes32("UNISWAP_V3"),1);
        assertEq(registry.vaultCount(),3);
        assertEq(registry.activePoolsOnChain(block.chainid),3);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(initial[2].vault);
        AaveHedgeManager hedge=AaveHedgeManager(initial[1].hedge);
        uint256 debtBefore=hedge.variableDebtWeth().balanceOf(address(hedge));
        uint256 collateralBefore=hedge.aTokenUsdc().balanceOf(address(hedge));
        _investQuotedMinimums(registry,c.dexPool,keeper,2);
        assertGt(hedge.variableDebtWeth().balanceOf(address(hedge)),debtBefore);
        assertGt(hedge.aTokenUsdc().balanceOf(address(hedge)),collateralBefore);
    }

    function _addExposedPeer(bool stablePair) private { _addExposedPeer(stablePair,""); }
    function _addExposedPeer(bool stablePair,bytes memory routes) private returns(F.Suite memory peer) {
        F.PoolConfig memory c = settings[stablePair ? 2 : 0];
        c.liquidityRoutes=routes;
        c.modelId = settings[0].modelId;
        c.instanceId = keccak256(abi.encode("Arbitrum deposit floor", stablePair));
        c.strategyConfig = settings[0].strategyConfig;
        c.maxDepositUsdE8 = 200e8;
        delete c.stableVotingBounds;
        F.PoolConfig memory stable = settings[2];
        if (!stablePair) {
            c.token1 = USDT0;
            c.feed1 = stable.feed1;
            c.feed1Proof = stable.feed1Proof;
            c.token1Route = stable.token1Route;
            c.conversionMaxInput[1] = stable.conversionMaxInput[1];
            c.conversionMinUsdc[1] = stable.conversionMinUsdc[1];
            c.conversionCooldown[1] = stable.conversionCooldown[1];
            c.conversionSlippageBps[1] = stable.conversionSlippageBps[1];
            c.dexPool = IV3BootstrapFactory(UNI_FACTORY).getPool(WETH, USDT0, c.fee);
        }
        assertGt(c.dexPool.code.length, 0);
        validator.validateConfiguration(abi.encode(c), G.Profile.EXPOSED);
        peer = _deployDirect(0, c);
        TreasuryPolicyLib.CompanyAsset[2] memory assets;
        assets[0] = TreasuryPolicyLib.CompanyAsset(c.token0,c.feed0,c.maxAge0,c.token0Route,c.conversionMaxInput[0],
            c.conversionMinUsdc[0],c.conversionCooldown[0],c.conversionSlippageBps[0]);
        assets[1] = TreasuryPolicyLib.CompanyAsset(c.token1,c.feed1,c.maxAge1,c.token1Route,c.conversionMaxInput[1],
            c.conversionMinUsdc[1],c.conversionCooldown[1],c.conversionSlippageBps[1]);
        treasury.installCompanySource([peer.vault,peer.rangeManager,peer.engine,peer.module,peer.hedge,peer.rebate],assets);
        _configureDirect(peer,c,0);
        gov.registerBootstrapVault(peer.vault,peer.engine,peer.hedge,c.modelId,0,bytes32("UNISWAP_V3"),1);
        _investInSuite(peer,c,bob,150e6);
    }

    function testFiveArbitrumPoolsKeepMintingAfterDepositorVote() public {
        _mintAll();
        _addExposedPeer(true);
        _addExposedPeer(false);
        assertEq(registry.activePoolsOnChain(42161), 5);
        address vault = initial[0].vault;
        _advanceToLiveFloorQuotes();
        uint256 id = _acceptFloorTestVote(voting, vault, bob, keeper);
        _fresh();
        _assertFivePoolVoteAndSafePause(voting, vault, founder, id);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(vault);
        _refreshFloorPeers(registry, keeper);
        _investFiveQuotedMinimums(registry, address(0), keeper);
    }

    function testInstalledMarketRiskGateCanBeReadForEachNativeProfile() public view {
        for (uint8 i; i < 3; ++i) {
            validator.validateAdditionalCapital(abi.encode(settings[i]), 0);
        }
    }
    function testObjectiveVerifierUsesRealNativeGettersAndSafeKeepsEmergencyClosure() public{
        _mintAll();ObjectivePoolSafety verifier=ObjectivePoolSafety(address(gov.safetyVerifier()));
        for(uint8 i;i<3;++i){
            F.Suite memory s=initial[i];(bool ok,bytes memory data)=address(verifier).staticcall(abi.encodeWithSignature("sources(address)",s.vault));
            assertTrue(ok);ObjectivePoolSafety.Source memory source=abi.decode(data,(ObjectivePoolSafety.Source));
            assertTrue(source.supported);assertEq(source.manager,s.rangeManager);
            vm.prank(keeper);vm.expectRevert();StandardVault(payable(s.vault)).withdrawPercentage(100);
            address holder=i==0?bob:alice;
            (bool sharesOk,bytes memory sharesData)=s.vault.staticcall(abi.encodeWithSignature("userInfo(address)",holder));
            assertTrue(sharesOk);uint256 heldShares=abi.decode(sharesData,(uint256));assertGt(heldShares,0);
            assertEq(uint256(vm.load(s.vault,keccak256(abi.encode(holder,uint256(3))))),heldShares,"witness shares layout must match compiled native source");
            for(uint8 k=1;k<7;++k)assertFalse(verifier.checkFault(s.vault,ObjectivePoolSafety.Kind(k),address(0),address(0)));
            uint256 nft=StandardRangeManager(s.rangeManager).getOwnerPositions()[0];
            assertEq(uint256(vm.load(s.rangeManager,keccak256(abi.encode(uint256(0),uint256(16))))),nft,"witness position layout must match compiled native source");
            vm.mockCall(NPM,abi.encodeWithSignature("ownerOf(uint256)",nft),abi.encode(address(0xBAD)));
            assertTrue(verifier.checkFault(s.vault,ObjectivePoolSafety.Kind.NftCustody,address(0),address(0)));
            bytes32 incident=verifier.observe(s.vault,ObjectivePoolSafety.Kind.NftCustody,address(0),address(0));
            verifier.assertEvidence(s.vault,1,incident);vm.clearMockedCalls();
            vm.expectRevert();verifier.assertEvidence(s.vault,1,incident);
            vm.prank(keeper);vm.expectRevert();StandardPause(s.pause).closeForSafety(1,keccak256("safe-only"));
            StandardPause(s.pause).closeForSafety(1,keccak256("native emergency fixture"));
            assertTrue(StandardPause(s.pause).exitOnly());assertEq(registry.activeVaultCount(),2-i);
        }
        vm.warp(vm.getBlockTimestamp()+4 hours+1);vm.roll(vm.getBlockNumber()+1);_fresh();
        vm.prank(bob);StandardVault(payable(initial[0].vault)).withdrawPercentage(100);
        vm.prank(alice);DNVault(payable(initial[1].vault)).withdrawPercentage(100);
        vm.prank(alice);StandardVault(payable(initial[2].vault)).withdrawPercentage(100);
        for(uint8 i;i<3;++i)assertEq(StandardRangeManager(initial[i].rangeManager).getOwnerPositions().length,0);
    }
    function testPublicFirstMintAllThreeBeforeGovernanceOpens() public{
        _mintAll();assertEq(registry.activeVaultCount(),3);assertEq(gov.openedAt(),0);
        for(uint8 i;i<3;++i){assertTrue(StandardVault(payable(initial[i].vault)).initialPositionEstablished());assertEq(StandardRangeManager(initial[i].rangeManager).getOwnerPositions().length,1);assertTrue(registry.isCanonicalActive(initial[i].vault));}
        (,uint256 debt,,,,)=AaveHedgeManager(initial[1].hedge).pool().getUserAccountData(initial[1].hedge);assertGt(debt,0);
    }
    function testRealPositionsQualifyJ0J7J14ThenOpenGovernance() public{
        _mintAll();
        for(uint8 i;i<3;++i){if(i!=0){vm.warp(block.timestamp+7 days);vm.roll(block.number+1);_fresh();}members.observe(alice);members.observe(bob);}
        assertTrue(members.qualified(alice));assertTrue(members.qualified(bob));vm.prank(alice);gov.claimBootstrapSeat();vm.prank(bob);gov.claimBootstrapSeat();
        journal.sealInstallation();catalogue.sealInstallation();gov.sealInstallation();assertGt(gov.openedAt(),0);assertEq(members.activeMemberCount(),3);
        vm.expectRevert();gov.registerBootstrapVault(initial[2].vault,initial[2].engine,address(0),settings[2].modelId,2,bytes32("UNISWAP_V3"),1);
    }
    function testStableExactCalibrationAndSharedUsdNativeBindings() public view{
        (bool ok,bytes memory data)=initial[2].engine.staticcall(abi.encodeWithSignature("strategyConfig()"));assertTrue(ok);StandardEngine.StrategyConfig memory c=abi.decode(data,(StandardEngine.StrategyConfig));assertEq(c.minHalfRangeTicks,9);assertEq(c.maxHalfRangeTicks,30);assertEq(c.maxOutOfRangeSeconds,14400);
        assertEq(address(SequencerCheckedAggregator(settings[2].feed0).underlyingFeed()),USDC_FEED);assertEq(address(SequencerCheckedAggregator(settings[2].feed1).underlyingFeed()),USDT_FEED);
        assertEq(settings[0].feed1,settings[2].feed0);assertEq(treasury.wrappedNative(),WETH);assertEq(address(treasury.swapFeeds(WETH)),wethFeed);assertTrue(wethFeed!=settings[2].feed0);
        (uint32 edge,uint32 minEdge,uint32 maxEdge,uint32 step)=StandardEngine(initial[2].engine).depositorParameter(0);assertEq(edge,200);assertEq(minEdge,200);assertEq(maxEdge,500);assertEq(step,50);
    }
    function testLastDepositorsExitAllThreeAndDnDebtIsRepaid() public{
        _mintAll();vm.warp(block.timestamp+4 hours+1);vm.roll(block.number+1);_fresh();
        vm.prank(bob);StandardVault(payable(initial[0].vault)).withdrawPercentage(100);
        vm.prank(alice);DNVault(payable(initial[1].vault)).withdrawPercentage(100);
        vm.prank(alice);StandardVault(payable(initial[2].vault)).withdrawPercentage(100);
        for(uint8 i;i<3;++i)assertEq(StandardRangeManager(initial[i].rangeManager).getOwnerPositions().length,0);
        (,uint256 debt,,,,)=AaveHedgeManager(initial[1].hedge).pool().getUserAccountData(initial[1].hedge);assertEq(debt,0);
    }
    function testSharedTreasuryConvertsUsdt0PubliclyAndPreservesPrincipals() public{
        _mintAll();uint256 shares=StandardVault(payable(initial[2].vault)).totalShares();
        // Separate treasury test funding, explicitly not claimed as historical LP fees.
        deal(USDT0,address(treasury),10e6);vm.prank(keeper);uint256 received=treasury.convertFeesToUSDC(USDT0);assertGt(received,0);
        assertEq(StandardVault(payable(initial[2].vault)).totalShares(),shares);assertEq(registry.activeVaultCount(),3);
    }
    function testInitialSourcesRemainSeparatedAndCannotBeReinstalledAfterSeal() public{
        assertEq(treasury.sourceOf(initial[0].rangeManager),initial[0].vault);assertEq(treasury.sourceOf(initial[1].hedge),initial[1].vault);assertEq(treasury.sourceOf(initial[2].rangeManager),initial[2].vault);
        address[] memory actors=new address[](1);actors[0]=address(0x123);vm.expectRevert();treasury.installRevenueSource(address(0x123),actors);
        vm.expectRevert();StandardPause(initial[2].pause).installGovernance(address(gov),address(registry),address(voting),address(journal),initial[2].rebate);
    }
    function testRealThreePoolCapitalHistoryAndObjectiveAdmission() public {
        _mintAll();address candidate=address(0xCA110);_invest(2,candidate,600e6);
        vm.prank(candidate);vm.expectRevert();members.submitApplication(bytes32("before seal"));
        for(uint8 stage;stage<3;++stage){if(stage!=0){vm.warp(block.timestamp+7 days);vm.roll(block.number+1);_fresh();}members.observe(alice);members.observe(bob);members.observe(candidate);}
        vm.prank(alice);gov.claimBootstrapSeat();vm.prank(bob);gov.claimBootstrapSeat();
        journal.sealInstallation();catalogue.sealInstallation();gov.sealInstallation();
        vm.prank(candidate);uint256 app=members.submitApplication(bytes32("public motivation"));
        _fresh();members.observe(candidate);
        members.queueAdmission(app);members.processAdmissions(32);
        assertTrue(gov.isEligibleMember(candidate));assertEq(gov.proposalCount(),0);assertEq(gov.MIN_BINDING_MEMBERS(),100);
        members.observe(alice);members.observe(bob);
        uint64 revision=journal.votingRevision();uint64 timestamp=uint64(block.timestamp);
        (uint256 a,bool va)=journal.votingCapitalAt(alice,revision,timestamp);
        (uint256 b,bool vb)=journal.votingCapitalAt(bob,revision,timestamp);
        (uint256 c,bool vc)=journal.votingCapitalAt(candidate,revision,timestamp);
        assertTrue(va&&vb&&vc);assertGe(a,500e8);assertGe(b,500e8);assertGe(c,500e8);
        (uint256 liveA,bool validA,,)=journal.snapshot(alice);assertTrue(validA);assertLe(a,liveA); // STABLE plus genuine DN equity, debt deducted
        vm.prank(candidate);StandardVault(payable(initial[2].vault)).withdrawPercentage(100);
        (uint256 afterExit,bool validExit)=journal.votingCapitalAt(candidate,journal.votingRevision(),timestamp);
        assertTrue(validExit);assertEq(afterExit,0);
        (uint256 historical,bool known)=journal.votingCapitalAt(candidate,revision,timestamp);assertTrue(known);assertEq(historical,c);
        address votingFounder=members.founder();
        assertTrue(gov.isEligibleMember(votingFounder));assertEq(gov.memberSeat(votingFounder),1);
        assertFalse(gov.isEligibleMember(founder)); // The company Safe holds no voting seat.
    }
}
interface IV3BootstrapFactory{function getPool(address,address,uint24) external view returns(address);}

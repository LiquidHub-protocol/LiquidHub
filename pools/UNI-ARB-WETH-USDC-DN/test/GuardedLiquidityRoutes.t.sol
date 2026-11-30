// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import "../contracts/src/StrategyStateLib.sol";
import "../contracts/src/VaultAccountingLib.sol";
import "forge-std/Test.sol";
import "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import "../contracts/src/ProtocolAccountingLib.sol";
import "../contracts/src/AutonomousRevenueLib.sol";
import "../contracts/src/interfaces/ILiquidityRoutes.sol";
contract RouteToken is ERC20 { constructor() ERC20("Route","RT") {} function decimals() public pure override returns(uint8){return 6;} function mint(address a,uint256 n) external {_mint(a,n);} }
contract RouteVenue is ILiquidityAugustus {
 address public t0;address public t1;bool public partialInput;bool public noOutput;bool public invalidate;uint256 public augustusCalls;uint256 public bridgeCalls;bool public partialBridge;bool public fakeBridge;bytes32 public lastPath;uint24 public lastFee;uint24 public burnGasFee;mapping(uint24=>bool)public rejectedFee;mapping(uint24=>bool)public partialFee;
 constructor(address a,address b){t0=a;t1=b;}
 function configure(bool p,bool n,bool v)external{partialInput=p;noOutput=n;invalidate=v;}
 function setBurnGasFee(uint24 fee)external{burnGasFee=fee;}
 function rejectFee(uint24 fee)external{rejectedFee[fee]=true;}
 function setPartialFee(uint24 fee)external{partialFee[fee]=true;}
 function exactOutputSingle(ISwapRouter.ExactOutputSingleParams calldata p)external payable returns(uint256){if(p.fee==burnGasFee)assembly("memory-safe"){for{}1{} {}}require(!rejectedFee[p.fee]&&p.amountInMaximum>=p.amountOut,"hedge bound");lastFee=p.fee;return _swap(p.tokenIn,p.tokenOut,p.amountOut,p.recipient);}
 bool public burnBridgeGas;
 function setBridgeBurnGas(bool value)external{burnBridgeGas=value;}
 mapping(uint24=>uint256) public feeCapacity;mapping(uint24=>bool) public limitedFee;
 uint256 public bridgeCapacity;bool public limitedBridge;
 function setFeeCapacity(uint24 fee,uint256 capacity)external{limitedFee[fee]=true;feeCapacity[fee]=capacity;rejectedFee[fee]=false;}
 function setBridgeCapacity(uint256 capacity)external{limitedBridge=true;bridgeCapacity=capacity;}
 function setBridgeFaults(bool p,bool f)external{partialBridge=p;fakeBridge=f;}
 function exactInput(ISwapRouter.ExactInputParams calldata p)external payable returns(uint256){
  if(burnBridgeGas)assembly("memory-safe"){for{}1{} {}}
  if(limitedBridge){require(bridgeCapacity>=p.amountIn,"bridge liquidity");bridgeCapacity-=p.amountIn;}
  bridgeCalls++;lastPath=keccak256(p.path);
  IERC20(t0).transferFrom(msg.sender,address(this),partialBridge?p.amountIn/2:p.amountIn);
  if(!fakeBridge)IERC20(t1).transfer(p.recipient,p.amountIn);return p.amountIn;
 }
 function coins(uint256 i)external view returns(address){return i==0?t0:t1;}
 function constantsView()external view returns(uint256[11] memory r){r[9]=uint256(uint160(t0));r[10]=uint256(uint160(t1));}
 function _swap(address input,address output,uint256 amount,address recipient)private returns(uint256){
  IERC20(input).transferFrom(msg.sender,address(this),partialInput?amount/2:amount);
  if(!noOutput)IERC20(output).transfer(recipient,amount);return amount;
 }
 function exactInputSingle(ISwapRouter.ExactInputSingleParams calldata p)external payable returns(uint256){
  if(p.fee==burnGasFee)assembly("memory-safe"){for{}1{} {}}
  require(!rejectedFee[p.fee],"venue unavailable");lastFee=p.fee;
  if(limitedFee[p.fee]){require(feeCapacity[p.fee]>=p.amountIn,"tier liquidity");feeCapacity[p.fee]-=p.amountIn;}
  if(partialFee[p.fee]){IERC20(p.tokenIn).transferFrom(msg.sender,address(this),p.amountIn/2);IERC20(p.tokenOut).transfer(p.recipient,p.amountIn);return p.amountIn;}
  return _swap(p.tokenIn,p.tokenOut,p.amountIn,p.recipient);
 }
 function swapIn(bool z,uint256 a,uint256,address r)external payable returns(uint256){return _swap(z?t0:t1,z?t1:t0,a,r);}
 function exchange(int128 i,int128,uint256 a,uint256)external returns(uint256){return _swap(i==0?t0:t1,i==0?t1:t0,a,msg.sender);}
 function swapExactAmountIn(address,GenericData calldata q,uint256 partnerAndFee,bytes calldata permit,bytes calldata)
  external payable returns(uint256,uint256,uint256){augustusCalls++;require(partnerAndFee==0&&permit.length==0,"no partner/permit");return(_swap(q.srcToken,q.destToken,q.fromAmount,q.beneficiary),0,0);}
}
contract SyncInvalidatesCache {
 function syncAfterRangeChange(address) external { RoutingHarness(msg.sender).setCacheValid(false); }
}
contract RoutingHarness {
 address public token0;address public token1;address public swapRouter;
 LiquidityRoutes private routes;
 RangeOperations.RangeConfig public config;
 RangeOperations.PriceCache public priceCache;
 uint256 public initMultiSwapTvl=10000;bool public directAvailable;
 function setDirectAvailable(bool value)external{directAvailable=value;}
 function executeDirectLiquiditySwap(bool z,uint256 amount,uint256 minimum,uint8,bytes calldata)external returns(uint256){
  require(msg.sender==address(this)&&directAvailable,"direct unavailable");
  return StrategyStateLib.executeLiquidityRoute(z,amount,minimum,1,bytes(""));
 }
 constructor(address a,address b,address r){token0=a;token1=b;swapRouter=r;
  config=RangeOperations.RangeConfig(500,6,6,100,100,0,true,1);
  priceCache=RangeOperations.PriceCache(1e8,1e8,uint160(1<<96),0,uint64(block.timestamp),true);
  IERC20(a).approve(r,type(uint256).max);IERC20(b).approve(r,type(uint256).max);
 }
 address public hedgeManager;
 function setHedgeManager(address value)external{hedgeManager=value;}
 function setCacheValid(bool value)external{priceCache.valid=value;}
 function syncPostcondition()external{VaultAccountingLib.syncHedgeAfterRangeChange(address(123),300,1e9);}
 function protocolBotAddress()external view returns(address){return address(this);}
 function vault()external view returns(address){return address(this);}
 uint8 public progressiveRebalanceStatus=3;bool public isRebalancing=true;
 function setCycle(uint8 status,bool locked)external{progressiveRebalanceStatus=status;isRebalancing=locked;}
 function asModule(bool z,uint256 a,uint256 m,uint8 r,bytes calldata data)external returns(uint256){return this.run(z,a,m,r,data);}
 function configure(LiquidityRoutes memory r)external{VaultAccountingLib.configureLiquidityRoutes(routes,abi.encode(r));}
 function liquidityRoutes()external view returns(LiquidityRoutes memory){return routes;}
 function getCurrentBalances()external view returns(uint256,uint256){return(IERC20(token0).balanceOf(address(this)),IERC20(token1).balanceOf(address(this)));}
 function refreshPriceCache()external{priceCache.valid=!RouteVenue(routes.fluid).invalidate();priceCache.timestamp=uint64(block.timestamp);}
 function run(bool z,uint256 a,uint256 m,uint8 r,bytes calldata data)external returns(uint256){return StrategyStateLib.executeValidatedRoutedSwap(z,a,m,r,data);}
}
contract HedgeRoutingHarness {
 address public rangeManager;address public token0;address public token1;address public router;
 constructor(address rm,address a,address b,address r){rangeManager=rm;token0=a;token1=b;router=r;IERC20(a).approve(r,type(uint256).max);IERC20(b).approve(r,type(uint256).max);}
 function inventorySwap(uint256 amount,uint256 minimum)external returns(uint256){return AutonomousRevenueLib.hedgeInventoryInput(address(RangeOperations),router,token0,token1,500,amount,minimum,0);}
 function preferredFee()external view returns(uint24){return AutonomousRevenueLib.hedgeAlternativeFee();}
 function repaySwap(uint256 amount,uint256 maximum)external returns(uint256){return AutonomousRevenueLib.aaveExactOutput(router,token0,token1,500,amount,maximum,0);}
}
contract HedgeBorrowVenue {
 uint256 public borrowed;uint256 public supplied;
 function borrow(address token,uint256 amount,uint256,uint16,address who)external{borrowed+=amount;RouteToken(token).mint(who,amount);}
 function supply(address token,uint256 amount,address,uint16)external{supplied+=amount;IERC20(token).transferFrom(msg.sender,address(this),amount);}
}
contract HedgeBridgeHarness {
 address public rangeManager;address public weth;address public usdc;address public swapRouter;address public pool;
 constructor(address rm,address a,address b,address r,address lending){rangeManager=rm;weth=a;usdc=b;swapRouter=r;pool=lending;IERC20(a).approve(r,type(uint256).max);IERC20(b).approve(lending,type(uint256).max);}
 function swapPoolFee()external pure returns(uint24){return 500;}
 function volatileDecimals()external pure returns(uint8){return 6;}function stableDecimals()external pure returns(uint8){return 6;}
 function swapSlippageBps()external pure returns(uint16){return 100;}
 function increaseEffectiveShortVia(uint256 a,uint256 m,uint24 f,uint160 l)external{require(msg.sender==address(this));VaultAccountingLib.increaseHedgeVia(a,m,f,l);}
 function adjust(uint256 amount)external{VaultAccountingLib.increaseEffectiveShort(amount);}
}
contract GuardedLiquidityRoutesTest is Test {
 RouteToken a;RouteToken b;RouteVenue venue;RouteVenue direct;RoutingHarness h;
 uint256 constant AMOUNT=9000e6;uint256 constant MINIMUM=8910e6;
 function setUp()public{vm.warp(10000);a=new RouteToken();b=new RouteToken();venue=new RouteVenue(address(a),address(b));direct=new RouteVenue(address(a),address(b));h=new RoutingHarness(address(a),address(b),address(direct));
  a.mint(address(h),1000000e6);b.mint(address(h),1000000e6);a.mint(address(venue),10000000e6);b.mint(address(venue),10000000e6);a.mint(address(direct),10000000e6);b.mint(address(direct),10000000e6);
  h.configure(LiquidityRoutes(address(venue),address(venue),address(venue),address(venue),3000,500000,address(0),0,0,0,address(0),address(0),address(0),address(0),0,0));
 }
 function _q()internal view returns(ILiquidityAugustus.GenericData memory){return ILiquidityAugustus.GenericData(address(a),address(b),AMOUNT,MINIMUM,AMOUNT,bytes32(0),payable(address(h)));}
 function _data(ILiquidityAugustus.GenericData memory q,address executor,bytes memory permit,uint256 deadline)internal pure returns(bytes memory){return abi.encodePacked(uint64(deadline),abi.encodeCall(ILiquidityAugustus.swapExactAmountIn,(executor,q,uint256(123),permit,bytes("route"))));}
 function _valid()internal view returns(bytes memory){return _data(_q(),address(venue),bytes(""),block.timestamp+120);}
 function testFluidAndCurveConsumeExactlyAndClearApproval()public{assertEq(h.run(true,AMOUNT,MINIMUM,3,bytes("")),AMOUNT);assertEq(a.allowance(address(h),address(venue)),0);assertEq(h.run(false,AMOUNT,MINIMUM,2,bytes("")),AMOUNT);}
 function testAlternatePreservesExistingRouterApprovalAcrossCalls()public{h.run(true,AMOUNT,MINIMUM,1,bytes(""));h.run(true,AMOUNT,MINIMUM,1,bytes(""));assertEq(a.allowance(address(h),address(direct)),type(uint256).max);}
 function testVeloraExactOutputIsMeasuredAndPartnerFieldCannotPayCaller()public{uint256 beforeOut=b.balanceOf(address(h));assertEq(h.run(true,AMOUNT,MINIMUM,4,_valid()),AMOUNT);assertEq(b.balanceOf(address(h))-beforeOut,AMOUNT);}
 function testDirectRouteAlwaysPrecedesVeloraOnChain()public{h.setDirectAvailable(true);assertEq(h.run(true,AMOUNT,MINIMUM,4,_valid()),AMOUNT);assertEq(venue.augustusCalls(),0);}
 function testLowApiMinimumIsRaisedToOracleInsteadOfRejectingViableQuote()public{ILiquidityAugustus.GenericData memory q=_q();q.toAmount=1;assertEq(h.run(true,AMOUNT,MINIMUM,4,_data(q,address(venue),bytes(""),block.timestamp+120)),AMOUNT);}
 function testRejectsPartialInputAndRollsBack()public{venue.configure(true,false,false);uint256 beforeIn=a.balanceOf(address(h));vm.expectRevert();h.run(true,AMOUNT,MINIMUM,3,bytes(""));assertEq(a.balanceOf(address(h)),beforeIn);}
 function testRejectsFakeReturnAmount()public{venue.configure(false,true,false);vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_valid());}
 function testRejectsPostSwapInvalidCacheAndRollsBack()public{venue.configure(false,false,true);uint256 beforeIn=a.balanceOf(address(h));vm.expectRevert(bytes4(keccak256("LiquidityPostGuard()")));h.run(true,AMOUNT,MINIMUM,4,_valid());assertEq(a.balanceOf(address(h)),beforeIn);}
 function testRejectsWrongRecipient()public{ILiquidityAugustus.GenericData memory q=_q();q.beneficiary=payable(address(this));vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_data(q,address(venue),bytes(""),block.timestamp+120));}
 function testRejectsWrongToken()public{ILiquidityAugustus.GenericData memory q=_q();q.destToken=address(a);vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_data(q,address(venue),bytes(""),block.timestamp+120));}
 function testRejectsWrongAmount()public{ILiquidityAugustus.GenericData memory q=_q();q.fromAmount++;vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_data(q,address(venue),bytes(""),block.timestamp+120));}
 function testRejectsWrongExecutor()public{vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_data(_q(),address(this),bytes(""),block.timestamp+120));}
 function testRejectsPermit()public{vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_data(_q(),address(venue),hex"01",block.timestamp+120));}
 function testRejectsExpiredQuote()public{vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_data(_q(),address(venue),bytes(""),block.timestamp-1));}
 function testRejectsLongExpiry()public{vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_data(_q(),address(venue),bytes(""),block.timestamp+181));}
 function testRejectsSelector()public{vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,abi.encodePacked(uint64(block.timestamp+120),hex"01020304"));}
 function testKeepsProductionPerSwapCap()public{vm.expectRevert();h.run(true,10001e6,9901e6,4,_valid());}
 function testKeepsOracleMinimum()public{vm.expectRevert();h.run(true,AMOUNT,MINIMUM-1,4,_valid());}
 function testKeepsHighTvlGate()public{h.configure(LiquidityRoutes(address(venue),address(venue),address(venue),address(venue),3000,3000000,address(0),0,0,0,address(0),address(0),address(0),address(0),0,0));vm.expectRevert();h.run(true,AMOUNT,MINIMUM,4,_valid());}
 function _enableLarge()private{LiquidityRoutes memory r=h.liquidityRoutes();r.maxExternalSwapUsd=2000000;r.maxExternalTvlBps=5000;h.configure(r);}
 function testLargeDirectTrancheKeepsOracleMinimumAndExactInput()public{_enableLarge();assertEq(h.asModule(true,500000e6,495000e6,3,bytes("")),500000e6);assertEq(a.allowance(address(h),address(venue)),0);}
 function testLargeTrancheCannotBeCalledOutsideExecutingModule()public{_enableLarge();vm.expectRevert(bytes("E91"));h.run(true,500000e6,495000e6,3,bytes(""));}
 function testLargeTrancheRequiresLockedActiveCycle()public{_enableLarge();h.setCycle(2,true);vm.expectRevert(bytes("E91"));h.asModule(true,500000e6,495000e6,3,bytes(""));h.setCycle(3,false);vm.expectRevert(bytes("E91"));h.asModule(true,500000e6,495000e6,3,bytes(""));}
 function testLargeTrancheCannotExceedHalfAssets()public{_enableLarge();vm.expectRevert(bytes("E91"));h.asModule(true,1000001e6,990001e6,3,bytes(""));}
 function testExternalCapZeroPreservesOrdinaryCap()public{vm.expectRevert(bytes("E91"));h.asModule(true,20000e6,19800e6,3,bytes(""));}
 function testLargeTrancheCannotWeakenMinimum()public{_enableLarge();vm.expectRevert();h.asModule(true,500000e6,494999e6,3,bytes(""));}
 function testLargeVeloraTrancheStillChecksBindingAndOutput()public{_enableLarge();ILiquidityAugustus.GenericData memory q=_q();q.fromAmount=500000e6;q.toAmount=495000e6;q.quotedAmount=500000e6;assertEq(h.asModule(true,q.fromAmount,q.toAmount,4,_data(q,address(venue),bytes(""),block.timestamp+120)),500000e6);}
 function testExternalConfigurationCannotExceedFixedUpperBounds()public{LiquidityRoutes memory r=h.liquidityRoutes();r.maxExternalSwapUsd=2000000;r.maxExternalTvlBps=5001;vm.expectRevert();h.configure(r);r.maxExternalTvlBps=5000;r.maxExternalSwapUsd=10000001;vm.expectRevert();h.configure(r);}
 function testHedgeUsesIndependentPreferredTierAndPreservesMaximum()public{
  LiquidityRoutes memory r=h.liquidityRoutes();r.hedgeAlternativeFee=100;h.configure(r);
  HedgeRoutingHarness hedge=new HedgeRoutingHarness(address(h),address(a),address(b),address(direct));a.mint(address(hedge),100000e6);
  assertEq(hedge.preferredFee(),100);assertEq(hedge.repaySwap(10000e6,10100e6),10000e6);assertEq(direct.lastFee(),100);
  vm.expectRevert();hedge.repaySwap(10000e6,9999e6);
 }
 function testHedgeCanonicalRouteRemainsAvailableWhenPreferredFails()public{
  LiquidityRoutes memory r=h.liquidityRoutes();r.hedgeAlternativeFee=100;r.alternativeFee=0;h.configure(r);direct.rejectFee(100);
  HedgeRoutingHarness hedge=new HedgeRoutingHarness(address(h),address(a),address(b),address(direct));a.mint(address(hedge),100000e6);
  assertEq(hedge.repaySwap(10000e6,10100e6),10000e6);assertEq(direct.lastFee(),500);
 }
 function testHedgeTriesSecondIndependentTierBeforePrimaryPool()public{
  LiquidityRoutes memory r=h.liquidityRoutes();r.hedgeAlternativeFee=100;h.configure(r);direct.rejectFee(100);
  HedgeRoutingHarness hedge=new HedgeRoutingHarness(address(h),address(a),address(b),address(direct));a.mint(address(hedge),100000e6);
  assertEq(hedge.repaySwap(10000e6,10100e6),10000e6);assertEq(direct.lastFee(),3000);
  direct.rejectFee(3000);assertEq(hedge.repaySwap(10000e6,10100e6),10000e6);assertEq(direct.lastFee(),500);
 }
 function testGasExhaustingOptionalHedgeVenueCannotStarveCanonicalFallback()public{
  LiquidityRoutes memory r=h.liquidityRoutes();r.hedgeAlternativeFee=100;r.alternativeFee=0;h.configure(r);direct.setBurnGasFee(100);
  HedgeRoutingHarness hedge=new HedgeRoutingHarness(address(h),address(a),address(b),address(direct));a.mint(address(hedge),100000e6);
  assertEq(hedge.repaySwap{gas:1000000}(10000e6,10100e6),10000e6);assertEq(direct.lastFee(),500);
 }
 function testMissingRoutingConfigurationCannotDisableHedgeFallback()public{
  HedgeRoutingHarness hedge=new HedgeRoutingHarness(address(0),address(a),address(b),address(direct));a.mint(address(hedge),100000e6);
  assertEq(hedge.preferredFee(),0);assertEq(hedge.repaySwap(10000e6,10100e6),10000e6);assertEq(direct.lastFee(),500);
 }
 function testPinnedSecondExecutorAcceptedButUnknownStillRejected()public{
  LiquidityRoutes memory r=h.liquidityRoutes();r.executor2=address(direct);h.configure(r);
  assertEq(h.run(true,AMOUNT,MINIMUM,4,_data(_q(),address(direct),bytes(""),block.timestamp+120)),AMOUNT);
 }
 function testMalformedOptionalRoutingCannotDisableHedgeFallback()public{
  address malformed=address(0x123456);vm.etch(malformed,hex"600160005360016000f3");
  HedgeRoutingHarness hedge=new HedgeRoutingHarness(malformed,address(a),address(b),address(direct));a.mint(address(hedge),100000e6);
  assertEq(hedge.preferredFee(),0);assertEq(hedge.repaySwap(10000e6,10100e6),10000e6);assertEq(direct.lastFee(),500);
 }
 function testFuzzRoutedSpendAndNetOutputStayBounded(uint96 raw,uint8 route,bool consumePartially,bool fake,bool invalidate)public{
  uint256 amount=bound(uint256(raw),1,1000000e6);route=route%6;_enableLarge();
  venue.configure(consumePartially,fake,invalidate);
  uint256 minimum=amount*9900/10000;
  ILiquidityAugustus.GenericData memory q=_q();q.fromAmount=amount;q.toAmount=minimum;q.quotedAmount=amount;
  bytes memory data=route==4?_data(q,address(venue),bytes(""),block.timestamp+120):bytes("");
  uint256 beforeIn=a.balanceOf(address(h));uint256 beforeOut=b.balanceOf(address(h));
  try h.asModule(true,amount,minimum,route,data)returns(uint256 out){
   assertEq(beforeIn-a.balanceOf(address(h)),amount,"exact spend");
   assertEq(b.balanceOf(address(h))-beforeOut,out,"measured output");
   assertGe(out,minimum,"oracle minimum");
  }catch{
   assertEq(a.balanceOf(address(h)),beforeIn,"failed route spends nothing");
   assertEq(b.balanceOf(address(h)),beforeOut,"failed route changes no output");
  }
  assertEq(a.allowance(address(h),address(venue)),0,"no residual external approval");
 }
 function testRangeHedgeSyncCannotFinalizeWithInvalidLpCache()public{
  h.setHedgeManager(address(new SyncInvalidatesCache()));
  vm.expectRevert(bytes4(keccak256("LiquidityPostGuard()")));h.syncPostcondition();
  (,,,,,bool valid)=h.priceCache();assertTrue(valid,"failed sync rolls cache state back");
 }
 function _inventoryHarness()private returns(HedgeRoutingHarness hedge){
  LiquidityRoutes memory r=h.liquidityRoutes();r.hedgeAlternativeFee=100;h.configure(r);
  hedge=new HedgeRoutingHarness(address(h),address(a),address(b),address(direct));a.mint(address(hedge),100000e6);
 }
 function testInventoryUsesIndependentTierAndPreservesApproval()public{
  HedgeRoutingHarness hedge=_inventoryHarness();uint256 beforeIn=a.balanceOf(address(hedge));
  assertEq(hedge.inventorySwap(10000e6,9900e6),10000e6);assertEq(direct.lastFee(),100);
  assertEq(beforeIn-a.balanceOf(address(hedge)),10000e6);assertEq(b.balanceOf(address(hedge)),10000e6);
  assertEq(a.allowance(address(hedge),address(direct)),type(uint256).max);
 }
 function testInventoryPartialOptionalFillRollsBackBeforeSecondTier()public{
  HedgeRoutingHarness hedge=_inventoryHarness();direct.setPartialFee(100);
  uint256 routerBalance=a.balanceOf(address(direct));
  assertEq(hedge.inventorySwap(10000e6,9900e6),10000e6);assertEq(direct.lastFee(),3000);
  assertEq(a.balanceOf(address(direct))-routerBalance,10000e6,"no partial first-route spend");
  assertEq(b.balanceOf(address(hedge)),10000e6,"no double output");
 }
 function testInventoryCanonicalFallbackAndCompleteRollbackWhenAllFail()public{
  HedgeRoutingHarness hedge=_inventoryHarness();direct.rejectFee(100);direct.rejectFee(3000);
  assertEq(hedge.inventorySwap(10000e6,9900e6),10000e6);assertEq(direct.lastFee(),500);
  direct.configure(true,false,false);uint256 beforeIn=a.balanceOf(address(hedge));uint256 beforeOut=b.balanceOf(address(hedge));
  vm.expectRevert();hedge.inventorySwap(10000e6,9900e6);
  assertEq(a.balanceOf(address(hedge)),beforeIn);assertEq(b.balanceOf(address(hedge)),beforeOut);
 }
 function testInventoryRejectsFakeOutputAndKeepsOracleMinimum()public{
  HedgeRoutingHarness hedge=_inventoryHarness();direct.configure(false,true,false);uint256 beforeIn=a.balanceOf(address(hedge));
  vm.expectRevert();hedge.inventorySwap(10000e6,9900e6);assertEq(a.balanceOf(address(hedge)),beforeIn);
  direct.configure(false,false,false);vm.expectRevert();hedge.inventorySwap(10000e6,10001e6);
 }
 function testInventoryGasExhaustingOptionalVenueCannotStarveFallback()public{
  HedgeRoutingHarness hedge=_inventoryHarness();direct.setBurnGasFee(100);
  assertEq(hedge.inventorySwap{gas:1500000}(10000e6,9900e6),10000e6);assertEq(direct.lastFee(),3000);
 }
 function _bridgeHarness()private returns(HedgeBridgeHarness hedge,HedgeBorrowVenue lending){
  LiquidityRoutes memory r=h.liquidityRoutes();r.hedgeAlternativeFee=100;r.hedgeBridgeToken=address(new RouteToken());r.hedgeBridgeFee0=500;r.hedgeBridgeFee1=100;h.configure(r);
  direct.rejectFee(100);direct.rejectFee(3000);lending=new HedgeBorrowVenue();hedge=new HedgeBridgeHarness(address(h),address(a),address(b),address(direct),address(lending));
  b.mint(address(hedge),20000e6);
 }
 function testHedgeBridgeBeforeCanonicalPreservesFixedPathAndExactBorrow()public{
  (HedgeBridgeHarness hedge,HedgeBorrowVenue lending)=_bridgeHarness();
  hedge.adjust(10000e6);assertEq(direct.bridgeCalls(),1);assertEq(direct.lastFee(),0);
  LiquidityRoutes memory r=h.liquidityRoutes();assertEq(direct.lastPath(),keccak256(abi.encodePacked(address(a),uint24(500),r.hedgeBridgeToken,uint24(100),address(b))));
  assertEq(lending.borrowed(),10000e6);assertEq(lending.supplied(),30000e6);assertEq(a.balanceOf(address(hedge)),0);assertEq(b.balanceOf(address(hedge)),0);
 }
 function testPartialHedgeBridgeRollsBackBorrowSupplyAndSpendBeforeCanonical()public{
  (HedgeBridgeHarness hedge,HedgeBorrowVenue lending)=_bridgeHarness();direct.setBridgeFaults(true,false);
  hedge.adjust(10000e6);assertEq(direct.bridgeCalls(),0,"failed route rolled back");assertEq(direct.lastFee(),500);
  assertEq(lending.borrowed(),10000e6,"one effective borrow");assertEq(lending.supplied(),30000e6,"idle supplied once");
 }
 function testHedgeBridgeCannotSubstituteFakeOutput()public{
  (HedgeBridgeHarness hedge,HedgeBorrowVenue lending)=_bridgeHarness();direct.setBridgeFaults(false,true);
  hedge.adjust(10000e6);assertEq(direct.bridgeCalls(),0);assertEq(direct.lastFee(),500);assertEq(lending.borrowed(),10000e6);
 }
 function testGasExhaustingBridgePreservesCanonicalFallbackAndRollsBackBorrow()public{
  (HedgeBridgeHarness hedge,HedgeBorrowVenue lending)=_bridgeHarness();direct.setBridgeBurnGas(true);
  hedge.adjust{gas:7000000}(10000e6);
  assertEq(direct.bridgeCalls(),0);assertEq(direct.lastFee(),500);
  assertEq(lending.borrowed(),10000e6,"failed bridge borrow rolled back");
  assertEq(lending.supplied(),30000e6,"canonical collateral supplied once");
 }
 function testHedgeCombinesThreeNativeVenuesWithoutPrimaryOrExtraBorrow()public{
  (HedgeBridgeHarness hedge,HedgeBorrowVenue lending)=_bridgeHarness();
  direct.setFeeCapacity(100,10000e6);direct.setFeeCapacity(3000,10000e6);direct.setBridgeCapacity(10000e6);
  hedge.adjust(30000e6);
  assertEq(lending.borrowed(),30000e6);assertEq(lending.supplied(),50000e6);
  assertEq(direct.feeCapacity(100),0);assertEq(direct.feeCapacity(3000),0);assertEq(direct.bridgeCapacity(),0);
  assertEq(direct.bridgeCalls(),1);assertEq(direct.lastFee(),3000,"primary pool was unnecessary");
 }
 function testBridgeMetadataCannotReuseAssetOrInvalidFee()public{
  LiquidityRoutes memory r=h.liquidityRoutes();r.hedgeBridgeToken=address(a);r.hedgeBridgeFee0=500;r.hedgeBridgeFee1=100;vm.expectRevert();h.configure(r);
  r.hedgeBridgeToken=address(new RouteToken());r.hedgeBridgeFee1=0;vm.expectRevert();h.configure(r);
  r.hedgeBridgeToken=address(0);r.hedgeBridgeFee0=500;vm.expectRevert();h.configure(r);
 }
 function testUnknownRouteCannotCallExternalTarget()public{vm.expectRevert();h.run(true,AMOUNT,MINIMUM,9,bytes(""));}
}

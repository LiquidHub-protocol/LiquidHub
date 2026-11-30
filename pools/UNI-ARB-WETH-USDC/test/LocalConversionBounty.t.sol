// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import "forge-std/Test.sol";
import "../contracts/src/Treasury.sol";
import "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
contract ConversionTestToken is ERC20 {
    uint8 immutable precision; address blocked;
    constructor(uint8 d) ERC20("Commission", "FEE") {precision=d;}
    function decimals() public view override returns(uint8){return precision;}
    function mint(address to,uint256 amount) external {_mint(to,amount);}
    function blockRecipient(address to) external {blocked=to;}
    function _beforeTokenTransfer(address from,address to,uint256 amount) internal override {
        require(to!=blocked || blocked==address(0));super._beforeTokenTransfer(from,to,amount);
    }
}
contract ConversionTestFeed {
    constructor(int256) {}
    function decimals() external pure returns(uint8){return 8;}
    function latestRoundData() external view returns(uint80,int256,uint256,uint256,uint80){return(1,1e8,block.timestamp,block.timestamp,1);}
}
contract ConversionTestActor {bool public installationSealed=true;}
contract ConversionTestRouter {
    uint256 output;
    function setAmountOut(uint256 value) external {output=value;}
    function exactInputSingle(ISwapRouter.ExactInputSingleParams calldata p) external returns(uint256){
        require(p.deadline>=block.timestamp && output>=p.amountOutMinimum);
        IERC20(p.tokenIn).transferFrom(msg.sender,address(this),p.amountIn);
        ConversionTestToken(p.tokenOut).mint(p.recipient,output);return output;
    }
}
contract LocalConversionBountyTest is Test {
    Treasury internal treasury;
    ConversionTestToken internal usd;
    ConversionTestToken internal token;
    ConversionTestRouter internal router;
    address internal source;
    address constant KEEPER = address(0xBeef);
    function setUp() public {
        vm.chainId(42161); vm.warp(100 days);
        usd=new ConversionTestToken(6);token=new ConversionTestToken(18);router=new ConversionTestRouter();
        treasury=new Treasury(address(usd),address(router),10e6,false,0);
        ConversionTestFeed feed=new ConversionTestFeed(1e8);
        treasury.setSwapFeed(address(token),address(feed),100,3600);
        treasury.setSwapFeed(address(usd),address(feed),100,3600);
        treasury.setSwapPoolFee(address(token),500);
        treasury.setPublicConversion(address(token),100 ether,1e6,1 hours);
        source=address(new ConversionTestActor());address[] memory actors=new address[](1);actors[0]=source;
        treasury.installRevenueSource(source,actors);treasury.authorizeRangeManager(source,true);treasury.sealRevenueSource(source);
        treasury.setConversionBountyCooldown(6 hours,100);
        treasury.setConversionBounty(true,500000);
        treasury.installGovernancePolicy(address(new ConversionTestActor()),address(new ConversionTestActor()),address(new ConversionTestActor()));
        treasury.sealAsset(address(token));treasury.sealAsset(address(usd));treasury.sealConfiguration();
    }
    function convert(uint256 output) internal {
        token.mint(address(treasury),50 ether);router.setAmountOut(output);
        vm.prank(KEEPER);treasury.convertSourceFeeChunk(address(treasury),address(token),50 ether);
    }
    function testRewardOnlyAfterActualLocalConversion() public {
        convert(50e6);assertEq(usd.balanceOf(KEEPER),500000);
        assertEq(usd.balanceOf(address(treasury)),49500000);
        assertEq(treasury.lastConversionBountyAt(),block.timestamp);
        assertGt(treasury.bountyReserveUsdc(),0);
    }
    function testBelowEconomicMinimumCompletesWithoutReward() public {
        convert(49500000);assertEq(usd.balanceOf(KEEPER),0);assertEq(usd.balanceOf(address(treasury)),49500000);
    }
    function testRepeatedCallCannotExhaustReserve() public {
        convert(50e6);convert(50e6);assertEq(usd.balanceOf(KEEPER),500000);
    }
    function testDayAndRollingCapsSurviveSafeAmountChanges() public {
        treasury.setSourceBounty(address(treasury),4,500000,500000);
        vm.warp(100 days+23 hours);convert(50e6);
        vm.warp(101 days+5 hours);treasury.setSourceBounty(address(treasury),4,500000,500000);convert(50e6);
        assertEq(usd.balanceOf(KEEPER),500000);
        vm.warp(101 days+23 hours);convert(50e6);assertEq(usd.balanceOf(KEEPER),1e6);
    }
    function testRecipientFailureDoesNotRevertConversionOrConsumeRewardWindow() public {
        usd.blockRecipient(KEEPER);convert(50e6);assertEq(treasury.lastConversionBountyAt(),0);
        assertEq(usd.balanceOf(address(treasury)),50e6);
        usd.blockRecipient(address(0));convert(50e6);assertEq(usd.balanceOf(KEEPER),500000);
    }
    function testLargerRewardRequiresProportionateUsefulOutput() public {
        treasury.setSourceBounty(address(treasury),4,2e6,2e6);
        // 50 USDC produces 2.5 USDC reserve but is below the required 200-USDC work threshold.
        convert(50e6);assertEq(usd.balanceOf(KEEPER),0);
    }
    function testPoolConversionPreservesSourceAndGovernanceBudgets() public {
        token.mint(source,50 ether);router.setAmountOut(50e6);
        vm.startPrank(source);token.approve(address(treasury),50 ether);treasury.recordRevenue(address(token),50 ether);vm.stopPrank();
        vm.prank(KEEPER);treasury.convertSourceFeeChunk(source,address(token),50 ether);
        assertEq(usd.balanceOf(KEEPER),500000);
        assertEq(treasury.sourceBountyReserve(source),2e6);
        assertEq(treasury.sourceBountyReserve(address(treasury)),0);
        assertEq(treasury.distributableUsdc(),47250000);
    }
    function testEmptyInitialBudgetDoesNotBlockConversion() public {
        assertEq(treasury.bountyReserveUsdc(),0);convert(50e6);
        assertEq(usd.balanceOf(address(treasury)),49500000);
    }
    function testBountyTransferCannotBeCalledDirectly() public {
        vm.expectRevert();treasury.performConversionBountyTransfer(KEEPER,1_000_000e6);
    }
    function testSafeLimitsAndGovernanceCannotOverrideBounds() public {
        vm.expectRevert();treasury.setSourceBounty(address(treasury),4,2000001,8e6);
        vm.expectRevert();treasury.setSourceBounty(address(treasury),4,500000,8000001);
        vm.prank(KEEPER);vm.expectRevert();treasury.setSourceBounty(address(treasury),4,500000,2e6);
    }
    function testSealedCompanySafeAndRoutesCannotBeReplaced() public {
        vm.expectRevert();treasury.setCompany(KEEPER);
        vm.expectRevert();treasury.setRescueSafe(KEEPER);
        vm.expectRevert();treasury.transferOwnership(KEEPER);
        vm.expectRevert();treasury.setConversionRouter(address(token),KEEPER);
        vm.expectRevert();treasury.setPublicConversion(address(token),100 ether,1e6,2 hours);
        vm.expectRevert();treasury.setConversionBountyCooldown(1 hours,10);
    }
    function testTransportSelectorsNoLongerExist() public {
        (bool a,)=address(treasury).call(abi.encodeWithSignature("bridgeRevenue(uint256)",1));assertFalse(a);
        (bool b,)=address(treasury).call(abi.encodeWithSignature("forwardRevenue(uint256)",1));assertFalse(b);
        (bool c,)=address(treasury).call(abi.encodeWithSignature("setBridgeConfig(bool,uint32,address)",true,1,KEEPER));assertFalse(c);
    }
    function testCompanyWithdrawCannotTakeProtectedConversionReserve() public {
        convert(50e6);uint256 reserve=treasury.bountyReserveUsdc();
        uint256 available=treasury.distributableUsdc();treasury.adminWithdraw(available,address(this));
        assertEq(usd.balanceOf(address(treasury)),reserve);
        vm.expectRevert();treasury.adminWithdraw(1,address(this));
    }
}

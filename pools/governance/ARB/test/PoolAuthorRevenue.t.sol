// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {Test} from "forge-std/Test.sol";
import {GovernanceFeeRebate, IERC20} from "../src/GovernanceFeeRebate.sol";

interface IWrappedGas is IERC20 {
    function deposit() external payable;
}

contract AuthorRevenueVault {
    uint256 public constant commissionRate = 1000;
    GovernanceFeeRebate public immutable rebate;
    IERC20 public immutable asset;
    uint256 public latent;
    bool public collectionBlocked;

    constructor(IERC20 token, IERC20 other, address treasury, address beneficiary, address keeper) {
        asset = token;
        rebate = new GovernanceFeeRebate(address(this), address(this), treasury, treasury, token, other, 1000, beneficiary, keeper);
        if (beneficiary != address(0)) rebate.startAuthorCoverage();
        token.approve(address(rebate), type(uint256).max);
    }

    function feeRebate() external view returns (GovernanceFeeRebate) { return rebate; }
    function completedWork(address operator) external { rebate.recordKeeperWork(operator); }
    function accrue(uint256 fees) external { latent += fees; }
    function blockCollection(bool blocked) external { collectionBlocked = blocked; }
    function syncFeesForDeposits() external {
        require(!collectionBlocked);
        uint256 fees = latent;
        latent = 0;
        uint256 commission = fees / 10;
        rebate.recordRevenue(address(asset), commission);
        rebate.recordFees(fees, 0, commission, 0);
    }
}

contract AuthorRateToken is ERC20 {
    constructor() ERC20("Fee token", "FEE") { _mint(msg.sender, 100 ether); }
}

contract PoolAuthorRateTest is Test {
    address public constant company = address(0x5AFE);
    address private constant AUTHOR = address(0xA017);
    address private constant KEEPER = address(0xBEEB);
    AuthorRateToken private asset;
    AuthorRateToken private other;
    AuthorRevenueVault private vault;
    GovernanceFeeRebate private escrow;

    function setUp() external {
        asset = new AuthorRateToken();
        other = new AuthorRateToken();
        vault = new AuthorRevenueVault(asset, other, address(this), AUTHOR, KEEPER);
        escrow = vault.rebate();
        asset.transfer(address(vault), 40 ether);
    }

    function recordRevenue(address token, uint256 amount) external {
        require(IERC20(token).transferFrom(msg.sender, address(this), amount));
    }

    function testOnlySafeCanChangeRateWithinBounds() external {
        assertEq(escrow.authorRateSafe(), company);
        for (uint256 i; i < 4; ++i) {
            address[4] memory callers = [AUTHOR, KEEPER, address(this), address(vault)];
            vm.expectRevert(GovernanceFeeRebate.AuthorRateSafeOnly.selector);
            vm.prank(callers[i]); escrow.setAuthorRateBps(250);
        }
        vm.startPrank(company);
        vm.expectRevert(GovernanceFeeRebate.InvalidAuthorRate.selector); escrow.setAuthorRateBps(99);
        vm.expectRevert(GovernanceFeeRebate.InvalidAuthorRate.selector); escrow.setAuthorRateBps(301);
        escrow.setAuthorRateBps(300);
        escrow.setAuthorRateBps(225);
        assertEq(escrow.AUTHOR_BPS(),225);
        escrow.setAuthorRateBps(100);
        vm.stopPrank();
    }

    function testRateChangeSettlesOldFeesAndOnlyAffectsOneMemberPool() external {
        AuthorRevenueVault independent = new AuthorRevenueVault(asset, other, address(this), AUTHOR, KEEPER);
        AuthorRevenueVault manual = new AuthorRevenueVault(asset, other, address(this), address(0), address(0));
        GovernanceFeeRebate manualEscrow = manual.rebate();
        vm.expectRevert(GovernanceFeeRebate.InvalidConfiguration.selector);
        vm.prank(company); manualEscrow.setAuthorRateBps(300);
        vault.accrue(10 ether);
        vault.blockCollection(true);
        vm.expectRevert(); vm.prank(company); escrow.setAuthorRateBps(300);
        assertEq(escrow.AUTHOR_BPS(),100);
        vault.blockCollection(false);
        vm.prank(company); escrow.setAuthorRateBps(300);
        assertEq(escrow.authorCredit0(),0.1 ether);
        assertEq(independent.rebate().AUTHOR_BPS(),100);
        vault.accrue(10 ether);
        vm.prank(company); escrow.setAuthorRateBps(100);
        assertEq(escrow.authorCredit0(),0.4 ether);
        vm.warp(uint256(escrow.lastKeeperProof()) + 72 hours);
        vault.accrue(10 ether);
        vm.prank(company); escrow.setAuthorRateBps(200);
        assertFalse(escrow.authorCovered());
        assertEq(escrow.authorCredit0(),0.4 ether);
        vm.prank(KEEPER); escrow.confirmKeeper();
        vault.accrue(10 ether); vault.syncFeesForDeposits();
        escrow.claimAuthor(address(asset));
        assertEq(asset.balanceOf(AUTHOR),0.6 ether);
        assertEq(asset.balanceOf(address(this)),63.4 ether);
        assertEq(escrow.authorPaid0(),0.6 ether);
    }
}

contract AuthorRevenueForkTest is Test {
    address constant AUTHOR = address(0xa017);
    address constant KEEPER = address(0xbeeb);
    mapping(address => address) public sourceOf;
    function recordRevenue(address token, uint256 amount) external {
        require(IERC20(token).transferFrom(msg.sender, address(this), amount));
    }

    // Run separately with --fork-url on each supported chain. Local unit runs
    // use conventional ERC20s in the existing rebate/invariant suite.
    function testForkAuthorRevenueExpiryAndReturn() external {
        if (block.chainid != 42161 && block.chainid != 8453) { vm.skip(true); return; }
        bool arb = block.chainid == 42161;
        IWrappedGas asset = IWrappedGas(arb ? 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1 : 0x4200000000000000000000000000000000000006);
        IERC20 other = IERC20(arb ? 0xaf88d065e77c8cC2239327C5EDb3A432268e5831 : 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        assertGt(address(asset).code.length, 0);
        vm.deal(address(this), 10 ether);
        asset.deposit{value: 10 ether}();
        AuthorRevenueVault vault = new AuthorRevenueVault(asset, other, address(this), AUTHOR, KEEPER);
        asset.transfer(address(vault), 10 ether);
        GovernanceFeeRebate escrow = vault.rebate();
        uint256 start = escrow.lastKeeperProof();
        for (uint256 day = 1; day <= 2; ++day) {
            vm.warp(start + day * 1 days);
            assertTrue(escrow.authorCovered());
            vault.accrue(1 ether);
            vault.syncFeesForDeposits();
        }
        vm.warp(start + 72 hours - 1);
        assertTrue(escrow.authorCovered());
        vm.warp(start + 72 hours);
        assertFalse(escrow.authorCovered());
        vault.accrue(2 ether);
        vault.syncFeesForDeposits();
        assertEq(escrow.authorCredit0(), 0.02 ether);
        assertEq(asset.balanceOf(address(this)), 0.38 ether);
        vault.accrue(3 ether);
        vm.expectRevert();
        escrow.confirmKeeper();
        vault.blockCollection(true);
        vm.prank(KEEPER); vm.expectRevert(); escrow.confirmKeeper();
        assertFalse(escrow.authorCovered());
        vault.blockCollection(false);
        vm.prank(KEEPER); escrow.confirmKeeper();
        assertTrue(escrow.authorCovered());
        assertEq(escrow.authorCredit0(), 0.02 ether);
        assertEq(asset.balanceOf(address(this)), 0.68 ether);
        vault.accrue(1 ether);
        vault.syncFeesForDeposits();
        // An unavailable token payment must leave both earned and paid balances intact.
        vm.mockCallRevert(address(asset),abi.encodeCall(IERC20.transfer,(AUTHOR,0.03 ether)),bytes("payment unavailable"));
        vm.expectRevert(); escrow.claimAuthor(address(asset));
        assertEq(escrow.authorCredit0(),0.03 ether);
        assertEq(escrow.authorPaid0(),0);
        vm.clearMockedCalls();
        escrow.claimAuthor(address(asset));
        escrow.claimAuthor(address(asset));
        assertEq(asset.balanceOf(AUTHOR), 0.03 ether);
        assertEq(asset.balanceOf(address(this)), 0.77 ether);
        assertEq(escrow.authorCredit0(), 0);
        assertEq(escrow.authorPaid0(), 0.03 ether);
        sourceOf[address(vault)] = address(vault);
        uint256 recovery = escrow.lastKeeperProof();
        vm.warp(recovery + 24 hours);
        vault.completedWork(address(this));
        assertEq(escrow.lastKeeperProof(), recovery);
        vm.expectRevert(); escrow.recordKeeperWork(KEEPER);
        vault.completedWork(KEEPER);
        assertEq(escrow.lastKeeperProof(), recovery + 24 hours);
        vm.warp(recovery + 96 hours);
        vault.completedWork(KEEPER);
        assertFalse(escrow.authorCovered());
        address successor = address(0xaf2);
        vm.prank(AUTHOR); escrow.nominateAuthorKeeper(successor);
        vault.accrue(1 ether);
        vault.blockCollection(true);
        vm.prank(successor); vm.expectRevert(); escrow.acceptAuthorKeeper();
        assertEq(escrow.authorKeeper(), KEEPER);
        vault.blockCollection(false);
        vm.prank(successor); escrow.acceptAuthorKeeper();
        assertEq(escrow.authorKeeper(), successor);
        assertEq(escrow.authorCredit0(), 0);
        assertTrue(escrow.authorCovered());
        vm.prank(KEEPER); vm.expectRevert(); escrow.confirmKeeper();
        vault.accrue(9); vault.syncFeesForDeposits();
        assertEq(escrow.authorCredit0(), 0, "round partial token units down");
    }
}

interface IAuthorV3Factory {
    function getPool(address,address,uint24) external view returns(address);
}
interface IAuthorV3Pair {
    function token0() external view returns(address);
    function token1() external view returns(address);
    function tickSpacing() external view returns(int24);
    function slot0() external view returns(uint160,int24,uint16,uint16,uint16,uint8,bool);
    function mint(address recipient,int24 lower,int24 upper,uint128 amount,bytes calldata data) external returns(uint256,uint256);
    function swap(address recipient,bool zeroForOne,int256 amount,uint160 priceLimit,bytes calldata data) external returns(int256,int256);
    function burn(int24 lower,int24 upper,uint128 liquidity) external returns(uint256,uint256);
    function collect(address recipient,int24 lower,int24 upper,uint128 amount0,uint128 amount1) external returns(uint128,uint128);
}

/// Fork-only LP adapter. Core swaps, positions, token transfers and the protocol fee escrow are real.
contract AuthorMarketForkTest is Test {
    IAuthorV3Pair private pair;
    IERC20 private weth;
    IERC20 private usdc;
    GovernanceFeeRebate private escrow;
    int24 private lower;
    int24 private upper;
    uint256 public constant commissionRate = 1000;

    function testCanonicalMarketCollectsWhileExpiredThenRestoresAuthor() external {
        bool arb = block.chainid == 42161;
        if (!arb && block.chainid != 8453) { vm.skip(true); return; }
        address factory = arb ? 0x1F98431c8aD98523631AE4a59f267346ea31F984 : 0x33128a8fC17869897dcE68Ed026d694621f6FDfD;
        weth = IERC20(arb ? 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1 : 0x4200000000000000000000000000000000000006);
        usdc = IERC20(arb ? 0xaf88d065e77c8cC2239327C5EDb3A432268e5831 : 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        pair = IAuthorV3Pair(IAuthorV3Factory(factory).getPool(address(weth),address(usdc),500));
        assertEq(pair.token0(),address(weth));
        assertEq(pair.token1(),address(usdc));
        (,int24 tick,,,,,) = pair.slot0();
        int24 spacing = pair.tickSpacing();
        lower = (tick/spacing-50)*spacing;
        upper = (tick/spacing+50)*spacing;
        deal(address(weth),address(this),500 ether);
        deal(address(usdc),address(this),1_000_000e6);
        address keeper = address(0x515);
        escrow = new GovernanceFeeRebate(address(this),address(this),address(this),address(this),weth,usdc,1000,address(0xA17),keeper);
        weth.approve(address(escrow),type(uint256).max);
        usdc.approve(address(escrow),type(uint256).max);
        escrow.startAuthorCoverage();
        pair.mint(address(this),lower,upper,1e15,"");
        _trade();
        this.syncFeesForDeposits();
        uint256 first = escrow.authorCredit1();
        assertGt(first,0);
        escrow.setAuthorRateBps(300);
        assertEq(escrow.AUTHOR_BPS(),300);
        assertEq(escrow.authorCredit1(),first);
        vm.warp(uint256(escrow.lastKeeperProof())+72 hours);
        assertFalse(escrow.authorCovered());
        _trade();
        uint256 before = creditedToTreasury;
        vm.prank(keeper); escrow.confirmKeeper();
        assertGt(creditedToTreasury,before);
        assertEq(escrow.authorCredit1(),first);
        _trade(); this.syncFeesForDeposits();
        uint256 available = escrow.authorCredit1();
        assertGt(available,first);
        escrow.claimAuthor(address(usdc));
        assertEq(usdc.balanceOf(address(0xA17)),available);
    }

    function company() external view returns(address) { return address(this); }

    uint256 private creditedToTreasury;
    function _trade() private {
        pair.swap(address(this),false,10_000e6,1461446703485210103287273052203988822378723970341,"");
    }
    function uniswapV3MintCallback(uint256 a,uint256 b,bytes calldata) external {
        require(msg.sender==address(pair));
        if(a!=0) require(weth.transfer(msg.sender,a));
        if(b!=0) require(usdc.transfer(msg.sender,b));
    }
    function uniswapV3SwapCallback(int256 a,int256 b,bytes calldata) external {
        require(msg.sender==address(pair));
        if(a>0) require(weth.transfer(msg.sender,uint256(a)));
        if(b>0) require(usdc.transfer(msg.sender,uint256(b)));
    }
    function syncFeesForDeposits() external {
        require(msg.sender==address(escrow)||msg.sender==address(this));
        pair.burn(lower,upper,0);
        (uint256 a,uint256 b) = pair.collect(address(this),lower,upper,type(uint128).max,type(uint128).max);
        if(a/10!=0) escrow.recordRevenue(address(weth),a/10);
        if(b/10!=0) escrow.recordRevenue(address(usdc),b/10);
        escrow.recordFees(a,b,a/10,b/10);
    }
    function recordRevenue(address token,uint256 amount) external {
        require(msg.sender==address(escrow));
        require(IERC20(token).transferFrom(msg.sender,address(this),amount));
        if(token==address(usdc)) creditedToTreasury+=amount;
    }
}

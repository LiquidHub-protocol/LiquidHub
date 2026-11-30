// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import "../contracts/src/Treasury.sol";
import "../contracts/src/AutonomousRevenueLib.sol";
import "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

contract TreasuryLimitMockToken is ERC20 {
    uint8 private immutable _decimals;

    constructor(uint8 decimals_) ERC20("Reward Token", "RWD") {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract TreasuryLimitMockFeed {
    int256 public answer;
    uint256 public updatedAt;

    constructor(int256 _answer) {
        answer = _answer;
    }

    function setAnswer(int256 newAnswer) external {
        answer = newAnswer;
    }

    function setUpdatedAt(uint256 timestamp) external {
        updatedAt = timestamp;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 timestamp = updatedAt == 0 ? block.timestamp : updatedAt;
        return (1, answer, timestamp, timestamp, 1);
    }
}



contract TreasuryPartialFillRouter {
    function exactInputSingle(ISwapRouter.ExactInputSingleParams calldata params) external returns (uint256 amountOut) {
        require(params.amountIn > 1, "amount");
        require(IERC20(params.tokenIn).transferFrom(msg.sender, address(this), params.amountIn - 1), "transfer");
        amountOut = params.amountOutMinimum;
        TreasuryLimitMockToken(params.tokenOut).mint(params.recipient, amountOut);
    }
}

contract TreasuryLimitStrategyEngine {
    function claim(Treasury treasury, address keeper, uint64 epoch) external {
        treasury.payStrategyCheckpointBounty(keeper, epoch);
    }
}

contract TreasuryFullFillRouter {
    uint256 public amountOut = 2_000e6;
    uint256 public lastMinimum;
    uint160 public lastPriceLimit;

    function setAmountOut(uint256 newAmountOut) external {
        amountOut = newAmountOut;
    }

    function exactInputSingle(ISwapRouter.ExactInputSingleParams calldata params) external returns (uint256) {
        require(params.deadline >= block.timestamp, "Expired");
        require(amountOut >= params.amountOutMinimum, "Too little received");
        lastMinimum = params.amountOutMinimum;
        lastPriceLimit = params.sqrtPriceLimitX96;
        require(IERC20(params.tokenIn).transferFrom(msg.sender, address(this), params.amountIn), "transfer");
        TreasuryLimitMockToken(params.tokenOut).mint(params.recipient, amountOut);
        return amountOut;
    }
}

contract TreasuryDepositBountyLimitsTest is Test {
    Treasury treasury;
    TreasuryLimitMockToken rewardToken;


    address vaultA = address(0xA11CE);
    address vaultB = address(0xB0B);
    address keeper = address(0xCAFE);
    address keeper2 = address(0xD00D);

    uint256 constant BOUNTY = 250_000; // 0.25 token with 6 decimals
    uint256 constant MIN_DEPOSIT_USD8 = 25 * 1e8;

    function setUp() public {
        rewardToken = new TreasuryLimitMockToken(6);

        treasury = new Treasury(address(rewardToken), address(0x1), 1_000_000_000, false, 0);
        rewardToken.mint(address(treasury), 100_000_000);

        _installActor(vaultA);
        treasury.authorizeVault(vaultA, true);
        _installActor(vaultB);
        treasury.authorizeVault(vaultB, true);
        treasury.setDepositBountyLimits(1, 1, 10_000_000);
        treasury.setDepositBounty(true, BOUNTY);
    }

    function _installActor(address actor) private {
        if (actor.code.length == 0) vm.etch(actor, hex"00");
        address[] memory actors = new address[](1);
        actors[0] = actor;
        treasury.installRevenueSource(actor, actors);
        rewardToken.mint(address(this), 10e6);
        rewardToken.approve(address(treasury), 10e6);
        treasury.fundBounties(actor, 10e6);
    }

    function _configureConversion(Treasury t, address token, address feed) private {
        t.setSwapFeed(token, feed, 100, 3600);
        t.setSwapFeed(address(rewardToken), address(new TreasuryLimitMockFeed(1e8)), 100, 3600);
        t.setSwapPoolFee(token, 500);
        t.setPublicConversion(token, 1 ether, 1e6, 3600);
        t.sealAsset(token);
    }

    function testDepositBountyCooldownIsPerVault() public {
        vm.warp(1_000);
        treasury.setDepositBountyLimits(900, 1, 10_000_000);

        vm.prank(vaultA);
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);
        assertEq(rewardToken.balanceOf(keeper), BOUNTY);

        vm.prank(vaultA);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x7e8fca4d)));
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);

        vm.prank(vaultB);
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);
        assertEq(rewardToken.balanceOf(keeper), BOUNTY * 2);

        vm.warp(1_900);
        vm.prank(vaultA);
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);
        assertEq(rewardToken.balanceOf(keeper), BOUNTY * 3);
    }

    function testDepositBountyCannotPayDepositorDirectly() public {
        vm.prank(vaultA);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x77390cd7)));
        treasury.payDepositBounty(keeper, keeper, MIN_DEPOSIT_USD8);
    }

    function testRescueSafeCanPauseButOnlyOwnerCanResumeDistributions() public {
        address rescue = address(0x5AFE);
        treasury.setRescueSafe(rescue);
        vm.prank(rescue);
        treasury.setDistributionsPaused(true);
        assertTrue(treasury.distributionsPaused());
        vm.expectRevert();
        treasury.setDistributionsPaused(false);
        vm.prank(rescue);
        treasury.setDistributionsPaused(false);
        assertFalse(treasury.distributionsPaused());
    }

    function testTreasuryOwnershipCannotBeRenounced() public {
        vm.expectRevert();
        treasury.renounceOwnership();
        assertEq(treasury.owner(), address(this));
    }

    function testDepositBountyKeeperCooldownIsPerVault() public {
        vm.warp(10_000);
        treasury.setDepositBountyLimits(1, 7_200, 10_000_000);

        vm.prank(vaultA);
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);

        vm.warp(10_001);
        vm.prank(vaultA);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x127f6dec)));
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);

        vm.prank(vaultA);
        treasury.payDepositBounty(keeper2, address(0xBEEF), MIN_DEPOSIT_USD8);

        vm.prank(vaultB);
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);

        assertEq(rewardToken.balanceOf(keeper), BOUNTY * 2);
        assertEq(rewardToken.balanceOf(keeper2), BOUNTY);
    }

    function testDepositBountyDailyCapIsPerVault() public {
        vm.warp(1 days + 1);
        treasury.setDepositBountyLimits(1, 1, BOUNTY * 2);

        vm.prank(vaultA);
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);
        vm.warp(block.timestamp + 1);
        vm.prank(vaultA);
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);

        vm.warp(block.timestamp + 2);
        vm.prank(vaultA);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xbf7d034b)));
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);

        vm.prank(vaultB);
        treasury.payDepositBounty(keeper, address(0xBEEF), MIN_DEPOSIT_USD8);
        assertEq(rewardToken.balanceOf(keeper), BOUNTY * 3);
    }

    function testTwoAddressSybilCannotExceedConfiguredDailyBudget() public {
        uint256 currentTime = 2 days;
        vm.warp(currentTime);
        uint256 dailyCap = 5_000_000; // 5 USDC with 6 decimals
        treasury.setDepositBountyLimits(1, 1, dailyCap);

        for (uint256 i = 0; i < dailyCap / BOUNTY; i++) {
            address rotatingKeeper = address(uint160(0x1000 + i));
            address rotatingDepositor = address(uint160(0x2000 + i));
            vm.prank(vaultA);
            treasury.payDepositBounty(rotatingKeeper, rotatingDepositor, MIN_DEPOSIT_USD8);
            currentTime += 1;
            vm.warp(currentTime);
        }

        vm.prank(vaultA);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xbf7d034b)));
        treasury.payDepositBounty(address(0x3000), address(0x4000), MIN_DEPOSIT_USD8);
        assertEq(treasury.depositBountyDailySpent(vaultA), dailyCap);
    }

    function testCannotConfigureEnabledBountyAboveDailyCap() public {
        treasury.setDepositBounty(false, 0);
        treasury.setDepositBountyLimits(1, 1, BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x26bf5266)));
        treasury.setDepositBounty(true, BOUNTY + 1);
    }

    function testKeeperBountyDailyCapIsPerRangeManager() public {
        address rangeA = address(0xA0A0);
        address rangeB = address(0xB0B0);
        _installActor(rangeA);
        treasury.authorizeRangeManager(rangeA, true);
        _installActor(rangeB);
        treasury.authorizeRangeManager(rangeB, true);
        treasury.setKeeperBountyDailyCap(BOUNTY * 2);
        treasury.setKeeperBounty(true, BOUNTY);

        vm.warp(1 days + 1);
        vm.prank(rangeA);
        treasury.payKeeperBounty(keeper);
        vm.prank(rangeA);
        treasury.payKeeperBounty(keeper);

        vm.prank(rangeA);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xa92dbde6)));
        treasury.payKeeperBounty(keeper);

        vm.prank(rangeB);
        treasury.payKeeperBounty(keeper);
        assertEq(rewardToken.balanceOf(keeper), BOUNTY * 3);
    }

    function testCannotConfigureEnabledKeeperBountyAboveDailyCap() public {
        treasury.setKeeperBountyDailyCap(BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x341d3670)));
        treasury.setKeeperBounty(true, BOUNTY + 1);
    }

    function testCannotSetKeeperCapBelowActiveBounty() public {
        treasury.setKeeperBountyDailyCap(BOUNTY);
        treasury.setKeeperBounty(true, BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xb5e14be5)));
        treasury.setKeeperBountyDailyCap(BOUNTY - 1);
    }

    function testCannotRemoveKeeperCapWhileBountyIsActive() public {
        treasury.setKeeperBountyDailyCap(BOUNTY);
        treasury.setKeeperBounty(true, BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xb5e14be5)));
        treasury.setKeeperBountyDailyCap(0);
    }

    function testStrategyCheckpointBountyDailyCapIsPerEngine() public {
        TreasuryLimitStrategyEngine engineA = new TreasuryLimitStrategyEngine();
        TreasuryLimitStrategyEngine engineB = new TreasuryLimitStrategyEngine();
        _installActor(address(engineA));
        treasury.authorizeStrategyEngine(address(engineA), true);
        _installActor(address(engineB));
        treasury.authorizeStrategyEngine(address(engineB), true);
        treasury.setStrategyCheckpointBountyDailyCap(BOUNTY * 2);
        treasury.setStrategyCheckpointBounty(true, BOUNTY);

        vm.warp(1 days + 1);
        engineA.claim(treasury, keeper, 1);
        engineA.claim(treasury, keeper, 2);

        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xc5ba5b72)));
        engineA.claim(treasury, keeper, 3);

        engineB.claim(treasury, keeper, 1);
        assertEq(rewardToken.balanceOf(keeper), BOUNTY * 3);
    }

    function testStrategyCheckpointBountyRejectsUnregisteredEngine() public {
        TreasuryLimitStrategyEngine engine = new TreasuryLimitStrategyEngine();
        treasury.setStrategyCheckpointBountyDailyCap(BOUNTY);
        treasury.setStrategyCheckpointBounty(true, BOUNTY);

        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x52c79c7b)));
        engine.claim(treasury, keeper, 1);
        assertEq(rewardToken.balanceOf(keeper), 0);
    }

    function testStrategyCheckpointBountyRejectsDuplicateOrOlderEpoch() public {
        TreasuryLimitStrategyEngine engine = new TreasuryLimitStrategyEngine();
        _installActor(address(engine));
        treasury.authorizeStrategyEngine(address(engine), true);
        treasury.setStrategyCheckpointBountyDailyCap(BOUNTY * 3);
        treasury.setStrategyCheckpointBounty(true, BOUNTY);

        engine.claim(treasury, keeper, 2);

        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xca0ab3e3)));
        engine.claim(treasury, keeper, 2);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xca0ab3e3)));
        engine.claim(treasury, keeper, 1);

        assertEq(rewardToken.balanceOf(keeper), BOUNTY);
        engine.claim(treasury, keeper, 3);
        assertEq(rewardToken.balanceOf(keeper), BOUNTY * 2);
    }

    function testStrategyCheckpointBountyCannotBeEnabledWithoutCap() public {
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xac880810)));
        treasury.setStrategyCheckpointBounty(true, BOUNTY);
    }

    function testCannotRemoveStrategyCheckpointCapWhileBountyIsActive() public {
        treasury.setStrategyCheckpointBountyDailyCap(BOUNTY);
        treasury.setStrategyCheckpointBounty(true, BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xb5e14be5)));
        treasury.setStrategyCheckpointBountyDailyCap(0);
    }

    function testHedgeBountyDailyCapIsPerHedgeManager() public {
        address hedgeA = address(0xA4E);
        address hedgeB = address(0xB4E);
        _installActor(hedgeA);
        treasury.authorizeHedgeManager(hedgeA, true);
        _installActor(hedgeB);
        treasury.authorizeHedgeManager(hedgeB, true);
        treasury.setHedgeBountyDailyCap(BOUNTY * 2);
        treasury.setHedgeBounty(true, BOUNTY);

        vm.warp(1 days + 1);
        vm.prank(hedgeA);
        treasury.payHedgeBounty(keeper);
        vm.prank(hedgeA);
        treasury.payHedgeBounty(keeper);

        vm.prank(hedgeA);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xeca123c3)));
        treasury.payHedgeBounty(keeper);

        vm.prank(hedgeB);
        treasury.payHedgeBounty(keeper);
        assertEq(rewardToken.balanceOf(keeper), BOUNTY * 3);
    }

    function testCannotConfigureEnabledHedgeBountyAboveDailyCap() public {
        treasury.setHedgeBountyDailyCap(BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x341d3670)));
        treasury.setHedgeBounty(true, BOUNTY + 1);
    }

    function testCannotSetHedgeCapBelowActiveBounty() public {
        treasury.setHedgeBountyDailyCap(BOUNTY);
        treasury.setHedgeBounty(true, BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xb5e14be5)));
        treasury.setHedgeBountyDailyCap(BOUNTY - 1);
    }

    function testCannotRemoveHedgeCapWhileBountyIsActive() public {
        treasury.setHedgeBountyDailyCap(BOUNTY);
        treasury.setHedgeBounty(true, BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xb5e14be5)));
        treasury.setHedgeBountyDailyCap(0);
    }

    function testBridgeableUsdcReturnsBalanceAfterEveryActiveReserve() public view {
        assertEq(treasury.distributableUsdc(), rewardToken.balanceOf(address(treasury)) - treasury.bountyReserveUsdc());
    }

    function testAdminWithdrawCannotDrainBountyReserve() public {
        uint256 available = treasury.distributableUsdc();
        treasury.adminWithdraw(available, address(this));
        assertEq(rewardToken.balanceOf(address(treasury)), treasury.bountyReserveUsdc(), "source reserve retained");

        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0xbac20538)));
        treasury.adminWithdraw(1, address(this));
    }

    function testAuthorizationCountsAreIdempotent() public {
        treasury.authorizeVault(vaultA, true);
        assertTrue(treasury.authorizedVaults(vaultA));
        vm.expectRevert();
        treasury.authorizeVault(vaultA, false);
        assertTrue(treasury.authorizedVaults(vaultA));
    }

    function testUsdcDepegRaisesOracleFloor() public {
        TreasuryFullFillRouter conversionRouter = new TreasuryFullFillRouter();
        Treasury conversionTreasury =
            new Treasury(address(rewardToken), address(conversionRouter), 1_000_000_000, false, 0);
        TreasuryLimitMockToken tokenIn = new TreasuryLimitMockToken(18);
        TreasuryLimitMockFeed tokenFeed = new TreasuryLimitMockFeed(2_000e8);
        TreasuryLimitMockFeed usdcFeed = new TreasuryLimitMockFeed(98_000_000); // $0.98
        tokenIn.mint(address(conversionTreasury), 1e18);
        conversionTreasury.setSwapFeed(address(tokenIn), address(tokenFeed), 100, 3600);
        conversionTreasury.setSwapFeed(address(rewardToken), address(usdcFeed), 100, 3600);
        conversionTreasury.setSwapPoolFee(address(tokenIn), 500);

        conversionTreasury.setPublicConversion(address(tokenIn), 1 ether, 1e6, 3600);
        conversionTreasury.sealAsset(address(tokenIn));
        // $2,000 / $0.98 = 2,040.81 USDC before 1% slippage; 2,000 USDC is below the floor.
        vm.expectRevert("Too little received");
        conversionTreasury.convertFeesToUSDC(address(tokenIn));
        assertEq(tokenIn.balanceOf(address(conversionTreasury)), 1e18, "oracle floor remains enforced");
    }

    function testCallerCannotChooseTreasurySwapFeeTier() public {
        (bool ok,) = address(treasury)
            .call(abi.encodeWithSignature("swapToUSDC(address,uint24,uint256,uint256)", address(1), 3000, 1e18, 0));
        assertFalse(ok);
    }

    function testSafeCannotRescueCommissionAsset() public {
        TreasuryLimitMockToken tokenIn = new TreasuryLimitMockToken(18);
        TreasuryLimitMockFeed feed = new TreasuryLimitMockFeed(2_000e8);
        tokenIn.mint(address(treasury), 2e18);
        treasury.setSwapFeed(address(tokenIn), address(feed), 100, 3600);
        vm.expectRevert();
        treasury.rescueToken(address(tokenIn), keeper, 2e18);
        assertEq(tokenIn.balanceOf(address(treasury)), 2e18);
    }

    function testTreasuryRescueTokenRejectsUnauthorizedProtectedUsdcAndZeroRecipient() public {
        TreasuryLimitMockToken tokenIn = new TreasuryLimitMockToken(18);
        address rescue = address(0x5AFE);
        tokenIn.mint(address(treasury), 2e18);
        treasury.setRescueSafe(rescue);

        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x99b0721c)));
        treasury.rescueToken(address(tokenIn), keeper, 1e18);

        vm.startPrank(rescue);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x3ad6b46e)));
        treasury.rescueToken(address(rewardToken), keeper, 1);
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x160fe00b)));
        treasury.rescueToken(address(tokenIn), address(0), 1e18);
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(address(treasury)), 2e18, "failed rescue attempts preserve treasury funds");
    }

    function testTreasuryRejectsExactInputPartialFill() public {
        TreasuryPartialFillRouter partialRouter = new TreasuryPartialFillRouter();
        Treasury localTreasury =
            new Treasury(address(rewardToken), address(partialRouter), 1_000_000_000, false, 0);
        TreasuryLimitMockToken tokenIn = new TreasuryLimitMockToken(18);
        TreasuryLimitMockFeed tokenFeed = new TreasuryLimitMockFeed(2_000e8);
        TreasuryLimitMockFeed usdcFeed = new TreasuryLimitMockFeed(1e8);
        tokenIn.mint(address(localTreasury), 1e18);
        localTreasury.setSwapFeed(address(tokenIn), address(tokenFeed), 100, 3600);
        localTreasury.setSwapFeed(address(rewardToken), address(usdcFeed), 100, 3600);
        localTreasury.setSwapPoolFee(address(tokenIn), 500);

        localTreasury.setPublicConversion(address(tokenIn), 1 ether, 1e6, 3600);
        localTreasury.sealAsset(address(tokenIn));
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x4d8d39b2)));
        localTreasury.convertFeesToUSDC(address(tokenIn));
    }
}

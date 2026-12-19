// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import "../contracts/src/RangeStrategyEngine.sol";

contract DnStrategyTokenMock {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }
}

contract DnStrategyPoolMock {
    int24 public constant tickSpacing = 60;
    uint256 public feeGrowthGlobal0X128;
    uint256 public feeGrowthGlobal1X128;
    int24 public tacticalTick;
    int24 public strategicTick;

    function setTwaps(int24 tactical, int24 strategic) external {
        tacticalTick = tactical;
        strategicTick = strategic;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        tickCumulatives = new int56[](secondsAgos.length);
        uint32 tacticalHorizon = secondsAgos[1] - secondsAgos[2];
        uint32 strategicHorizon = secondsAgos[0] - secondsAgos[2];
        tickCumulatives[0] = -int56(strategicTick) * int56(uint56(strategicHorizon));
        tickCumulatives[1] = -int56(tacticalTick) * int56(uint56(tacticalHorizon));
        secondsPerLiquidityCumulativeX128s = new uint160[](secondsAgos.length);
    }
}

contract DnStrategyPositionManagerMock {
    int24 public lower;
    int24 public upper;
    uint128 public liquidity;

    function setPosition(int24 lower_, int24 upper_, uint128 liquidity_) external {
        lower = lower_;
        upper = upper_;
        liquidity = liquidity_;
    }

    function positions(uint256)
        external
        view
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128)
    {
        return (0, address(0), address(0), address(0), 3_000, lower, upper, liquidity, 0, 0, 0, 0);
    }
}

contract DnStrategyRangeManagerMock {
    uint256 public initMultiSwapTvl = 10000;
    address public immutable vault;
    DnStrategyPoolMock public immutable pool;
    DnStrategyTokenMock public immutable token0;
    DnStrategyTokenMock public token1 = new DnStrategyTokenMock();
    DnStrategyPositionManagerMock public immutable positionManager;
    uint256 public refreshCount;
    bool public positionExists;
    uint64 public lastRebalanceTime;
    int24 public liveTick;
    mapping(address => bool) private protocolBotCallers;

    constructor(
        address vault_,
        DnStrategyPoolMock pool_,
        DnStrategyTokenMock token0_,
        DnStrategyPositionManagerMock positionManager_
    ) {
        vault = vault_;
        pool = pool_;
        token0 = token0_;
        positionManager = positionManager_;
    }

    function getOwnerPositions() external view returns (uint256[] memory positions) {
        positions = new uint256[](positionExists ? 1 : 0);
        if (positionExists) positions[0] = 1;
    }

    function setPositionExists(bool value) external {
        positionExists = value;
    }

    function setLastRebalanceTime(uint64 value) external {
        lastRebalanceTime = value;
    }

    function setPriceCache(int24 tick) external {
        liveTick = tick;
    }

    function refreshPriceCache() external {
        refreshCount++;
    }

    function setProtocolBotCaller(address caller, bool enabled) external {
        protocolBotCallers[caller] = enabled;
    }

    function isProtocolBotCaller(address caller) external view returns (bool) {
        return protocolBotCallers[caller];
    }

    function priceCache() external view returns (uint128, uint128, uint160, int24, uint64, bool) {
        return (2_000e8, 1e8, uint160(1 << 96), liveTick, uint64(block.timestamp), true);
    }

    function config() external view returns (uint24, uint8, uint8, uint16, uint24, uint64, bool, uint32) {
        // This isolated engine test uses tick 0, so equal token decimals keep the mock's LP valuation coherent.
        return (3_000, 18, 18, 100, 100, lastRebalanceTime, true, 1);
    }
}

contract DnStrategyAavePoolMock {
    bool public unavailable;
    uint256 public variableBorrowRateRay = 3e25;
    uint16 public ltvBps = 7_500;

    function setUnavailable(bool value) external {
        unavailable = value;
    }

    function getReserveData(address) external view returns (uint256, uint256, uint256, uint256, uint256) {
        require(!unavailable, "reserve data unavailable");
        return (0, 0, 0, 0, variableBorrowRateRay);
    }

    function getUserAccountData(address) external view returns (uint256, uint256, uint256, uint256, uint256, uint256) {
        require(!unavailable, "account data unavailable");
        return (0, 0, 0, 8_500, ltvBps, type(uint256).max);
    }
}

contract DnStrategyHedgeMock {
    DnStrategyAavePoolMock public immutable pool;
    address public immutable weth;
    uint256 public collateralBase = 10_000e8;
    uint256 public debtBase = 1_000e8;
    uint256 public healthFactor = 2e18;
    uint256 public availableBorrowsBase = 5_000e8;
    uint256 public wethDebt = 1e18;
    uint16 public hedgeTargetBps = 10_000;
    uint256 public donationDustToken0 = 1e15;
    uint16 public adjustHedgeBps = 300;
    uint32 public hedgeAdjustCooldown = 1_200;
    uint64 public lastHedgeAdjustAt;
    bool public inventoryNormalizationPending;
    uint16 public hfRepairTriggerBps = 14_000;
    uint16 public liqThresholdBps = 8_500;
    uint16 public reserveHfTargetBps = 15_000;
    uint16 public operationalHfBufferBps = 10_000;
    uint16 public swapSlippageBps = 100;
    uint16 public criticalHedgeBps = 600;
    uint256 public idleStableToken1;

    constructor(DnStrategyAavePoolMock pool_, address weth_) {
        pool = pool_;
        weth = weth_;
    }

    function setHealthFactor(uint256 value) external {
        healthFactor = value;
    }

    function setInventoryNormalizationPending(bool value) external {
        inventoryNormalizationPending = value;
    }

    function setIdleStableToken1(uint256 value) external {
        idleStableToken1 = value;
    }

    function setHedgePolicy(uint16 adjustBps, uint16 criticalBps, uint32 cooldown, uint64 lastAdjustment) external {
        adjustHedgeBps = adjustBps;
        criticalHedgeBps = criticalBps;
        hedgeAdjustCooldown = cooldown;
        lastHedgeAdjustAt = lastAdjustment;
    }

    function setHedgeState(uint256 collateralBase_, uint256 debtBase_, uint256 availableBorrowsBase_, uint256 wethDebt_)
        external
    {
        collateralBase = collateralBase_;
        debtBase = debtBase_;
        availableBorrowsBase = availableBorrowsBase_;
        wethDebt = wethDebt_;
        healthFactor = debtBase_ == 0 ? type(uint256).max : collateralBase_ * liqThresholdBps * 1e14 / debtBase_;
    }

    function getHedgeData() external view returns (uint256, uint256, uint256, uint256) {
        return (collateralBase, debtBase, healthFactor, availableBorrowsBase);
    }

    function getWethDebt() external view returns (uint256) {
        return wethDebt;
    }

    function getStrategyReserveData() external view returns (uint256, uint16, uint16) {
        return (idleStableToken1, reserveHfTargetBps + operationalHfBufferBps, pool.ltvBps());
    }
}

contract DnStrategyTreasuryMock {
    uint256 public payments;

    function payStrategyCheckpointBounty(address, uint64) external {
        payments++;
    }
}

contract RangeStrategyEngineDnHarness is RangeStrategyEngine {
    // Test-only policy perturbations exercise cache invalidation. Production policy has no setters.
    function setDecisionMode(DecisionMode mode) external onlyOwner {
        unchecked {
            ++_configurationRevision;
        }
        decisionMode = mode;
        emit DecisionModeUpdated(mode);
    }

    function setLearningInfluence(uint16 influenceBps) external onlyOwner {
        if (influenceBps > maxLearningInfluenceBps) revert InvalidConfiguration();
        unchecked {
            ++_configurationRevision;
        }
        learningInfluenceBps = influenceBps;
        emit LearningInfluenceUpdated(influenceBps);
    }

    function setRiskParameters(
        uint16 maxSkewBps,
        uint16 tailRiskBps,
        uint16 minEdgeBps,
        uint16 maxCenterMoveBps,
        uint16 maxWidthChangeBps
    ) external onlyOwner {
        if (
            maxSkewBps > 5000 || tailRiskBps < 100 || tailRiskBps > 5000 || minEdgeBps == 0 || minEdgeBps > 2000
                || maxCenterMoveBps > 10000 || maxWidthChangeBps > 10000
        ) revert InvalidConfiguration();
        unchecked {
            ++_configurationRevision;
        }
        strategyConfig.maxSkewBps = maxSkewBps;
        strategyConfig.tailRiskBps = tailRiskBps;
        strategyConfig.minEdgeBps = minEdgeBps;
        strategyConfig.maxCenterMoveBps = maxCenterMoveBps;
        strategyConfig.maxWidthChangeBps = maxWidthChangeBps;
        emit StrategyRiskParametersUpdated(maxSkewBps, tailRiskBps, minEdgeBps, maxCenterMoveBps, maxWidthChangeBps);
    }

    function setRangeBounds(uint16 fallbackUp, uint16 fallbackDown, uint16 minHalf, uint16 maxHalf) external onlyOwner {
        uint256 minimum = uint256(uint24(IUniswapV3Pool(pool).tickSpacing())) * 5;
        if (
            minHalf < minimum || maxHalf <= minHalf || maxHalf > 5000 || fallbackUp < minHalf || fallbackUp > maxHalf
                || fallbackDown < minHalf || fallbackDown > maxHalf || !_hasAlignedHalfWidth(minHalf, maxHalf)
        ) revert InvalidConfiguration();
        unchecked {
            ++_configurationRevision;
        }
        strategyConfig.fallbackRangeUpTicks = fallbackUp;
        strategyConfig.fallbackRangeDownTicks = fallbackDown;
        strategyConfig.minHalfRangeTicks = minHalf;
        strategyConfig.maxHalfRangeTicks = maxHalf;
        emit StrategyRangeBoundsUpdated(fallbackUp, fallbackDown, minHalf, maxHalf);
    }

    function setDnHedgePolicy(uint16 hedgeOnlyMinEdgeBps, uint16 minHedgeDeltaBps) external onlyOwner {
        if (hedgeOnlyMinEdgeBps == 0 || hedgeOnlyMinEdgeBps > 5000 || minHedgeDeltaBps == 0 || minHedgeDeltaBps > 2000)
        {
            revert InvalidConfiguration();
        }
        unchecked {
            ++_configurationRevision;
        }
        strategyConfig.dnHedgeOnlyMinEdgeBps = hedgeOnlyMinEdgeBps;
        strategyConfig.dnMinHedgeDeltaBps = minHedgeDeltaBps;
        emit DnHedgePolicyUpdated(hedgeOnlyMinEdgeBps, minHedgeDeltaBps);
    }

    constructor(address rangeManager_, address hedgeManager_, address treasury_, InitialConfig memory cfg)
        RangeStrategyEngine(
            rangeManager_, hedgeManager_, treasury_, IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL, cfg
        )
    {}

    function rangeExitSignalSinceForTest() external view returns (uint64) {
        return _outOfRangeSince;
    }
}

contract RangeStrategyEngineDnTest is Test {
    function installationSealed() external pure returns (bool) {
        return false;
    }
    uint256 public pendingDeposits;

    function getPendingDepositsCount() external view returns (uint256) {
        return pendingDeposits;
    }

    DnStrategyTokenMock private token0;
    DnStrategyPoolMock private pool;
    DnStrategyPositionManagerMock private positionManager;
    DnStrategyRangeManagerMock private rangeManager;
    DnStrategyAavePoolMock private aavePool;
    DnStrategyHedgeMock private hedge;
    DnStrategyTreasuryMock private treasury;

    function setUp() public {
        token0 = new DnStrategyTokenMock();
        pool = new DnStrategyPoolMock();
        positionManager = new DnStrategyPositionManagerMock();
        rangeManager = new DnStrategyRangeManagerMock(address(this), pool, token0, positionManager);
        aavePool = new DnStrategyAavePoolMock();
        hedge = new DnStrategyHedgeMock(aavePool, address(token0));
        treasury = new DnStrategyTreasuryMock();
        vm.warp(1_000_000);
    }

    function testDepositFeeGrowthBoundIncludesCrossingsAndCrystallizedAmounts() public {
        RangeStrategyEngine engine = _deploy();
        rangeManager.setPositionExists(true);
        bytes memory positionQuery = abi.encodeWithSignature("positions(uint256)", uint256(1));
        uint256 q = 1 << 128;
        vm.mockCall(address(positionManager), positionQuery,
            abi.encode(uint96(0), address(0), address(0), address(0), uint24(3000), int24(-10), int24(10),
                uint128(20), 2 * q, uint256(0), uint128(40), uint128(0)));
        vm.mockCall(address(pool), abi.encodeWithSignature("feeGrowthGlobal0X128()"), abi.encode(10 * q));
        vm.mockCall(address(pool), abi.encodeWithSignature("ticks(int24)", int24(-10)),
            abi.encode(uint128(0), int128(0), 2 * q, uint256(0), int56(0), uint160(0), uint32(0), true));
        vm.mockCall(address(pool), abi.encodeWithSignature("ticks(int24)", int24(10)),
            abi.encode(uint128(0), int128(0), 3 * q, uint256(0), int56(0), uint160(0), uint32(0), true));
        bytes memory slotQuery = abi.encodeWithSignature("slot0()");
        vm.mockCall(address(pool), slotQuery,
            abi.encode(uint160(1 << 96), int24(0), uint16(0), uint16(0), uint16(0), uint8(0), true));
        // Inside growth is (10 - 2 - 3 - 2) * 20 = 60. Together with 40 owed the full bound is 100.
        assertFalse(engine.depositFeesFitHedge(1000, 1000, 1000));
        assertTrue(engine.depositFeesFitHedge(1000, 1001, 1000));
        assertFalse(engine.depositFeesFitHedge(0, 99, 1000));
        // At the upper boundary the prior inside growth can wrap.
        vm.mockCall(address(positionManager), positionQuery,
            abi.encode(uint96(0), address(0), address(0), address(0), uint24(3000), int24(-10), int24(10),
                uint128(20), type(uint256).max - q + 1, uint256(0), uint128(40), uint128(0)));
        vm.mockCall(address(pool), slotQuery,
            abi.encode(uint160(1 << 96), int24(10), uint16(0), uint16(0), uint16(0), uint8(0), true));
        // Inside is (3 - 2) * Q, up by 2 * Q since the wrapped snapshot: 40 growth + 40 owed.
        assertFalse(engine.depositFeesFitHedge(0, 79, 1000));
        assertTrue(engine.depositFeesFitHedge(0, 80, 1000));
    }

    function testDeploymentStartsFullyHybridWithoutWarmupGate() public {
        RangeStrategyEngine engine = _deploy();

        assertEq(uint8(engine.decisionMode()), uint8(IRangeStrategyEngine.DecisionMode.HYBRID));
        assertEq(engine.strategyVersion(), 3);
        assertEq(engine.learningInfluenceBps(), 1_000);
        assertTrue(engine.checkpointDue());

        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
        assertTrue(decision.dataFresh);
        assertFalse(engine.checkpointDue());
    }

    function testProgressiveMintSkewStopsOldPlanAndAcceptsNextCanonicalRange() public {
        RangeStrategyEngine strategy = _deploy();
        uint128 liquidity = 1e12;
        positionManager.setPosition(-1200, -600, liquidity);
        rangeManager.setPositionExists(true);
        IRangeStrategyEngine.Decision memory plan = strategy.checkpointMarketState();
        assertEq(uint8(plan.action), uint8(IRangeStrategyEngine.Action.RANGE_AND_HEDGE));
        vm.prank(address(rangeManager));
        strategy.recordExecution(plan.decisionHash, plan.action, address(this));
        rangeManager.setPositionExists(false);
        (, uint256 releasedStable) = RangeOperations.strategyAmountsAtTick(-1200, -600, 0, liquidity);
        rangeManager.token1().mint(address(rangeManager), releasedStable);
        assertEq(strategy.previewDecision().decisionHash, plan.decisionHash, "burn alone preserves the plan");
        int24 liveTick = plan.targetTickUpper - 1;
        rangeManager.setPriceCache(liveTick);
        assertEq(strategy.previewDecision().decisionHash, bytes32(0), "continuation requires a new target");
        vm.expectRevert(RangeStrategyEngine.DecisionMismatch.selector);
        strategy.validateMintRange(plan.targetTickLower, plan.targetTickUpper, liveTick);

        vm.warp(block.timestamp + 3600);
        pool.setTwaps(liveTick, liveTick);
        IRangeStrategyEngine.Decision memory replacement = strategy.checkpointMarketState();
        assertEq(uint8(replacement.reason), uint8(IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED));
        assertNotEq(replacement.decisionHash, plan.decisionHash);
        strategy.validateMintRange(replacement.targetTickLower, replacement.targetTickUpper, liveTick);
    }

    function testMintSkewFollowsLivePriceAndAllowsFreshTarget() public {
        hedge.setHedgeState(0, 0, 0, 0);
        RangeStrategyEngine strategy = _deploy();
        IRangeStrategyEngine.Decision memory initial = strategy.checkpointMarketState();
        assertEq(uint8(initial.reason), uint8(IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED));
        int24 lower = initial.targetTickLower;
        int24 upper = initial.targetTickUpper;
        int24 center = (lower + upper) / 2;
        int24 allowedDistance = ((upper - lower) / 2) * 3 / 10 + pool.tickSpacing();
        strategy.validateMintRange(lower, upper, center - allowedDistance);
        strategy.validateMintRange(lower, upper, center + allowedDistance);

        int24 driftedTick = center + allowedDistance + 1;
        assertLt(driftedTick, upper, "the old range still contains the price");
        rangeManager.setPriceCache(driftedTick);
        assertEq(strategy.previewDecision().decisionHash, bytes32(0));
        vm.expectRevert(RangeStrategyEngine.DecisionMismatch.selector);
        strategy.validateMintRange(lower, upper, driftedTick);
        vm.expectRevert(RangeStrategyEngine.DecisionMismatch.selector);
        strategy.validateMintRange(lower, upper, center - allowedDistance - 1);

        vm.warp(block.timestamp + 3600);
        pool.setTwaps(driftedTick, driftedTick);
        IRangeStrategyEngine.Decision memory fresh = strategy.checkpointMarketState();
        assertEq(uint8(fresh.reason), uint8(IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED));
        assertNotEq(fresh.decisionHash, initial.decisionHash);
        strategy.validateMintRange(fresh.targetTickLower, fresh.targetTickUpper, driftedTick);
    }

    function testInitialMintUsesDnDepositLibBorrowRateAndRemainsAdmissible() public {
        hedge.setHedgeState(0, 0, 0, 0);
        RangeStrategyEngine engine = _deploy();
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED));
        assertEq(treasury.payments(), 1);
        assertEq(rangeManager.refreshCount(), 1);
    }

    function testBootstrapRemainsAdmissibleWithUnsolicitedRmBalances() public {
        hedge.setHedgeState(0, 0, 0, 0);
        token0.mint(address(rangeManager), 1e18);
        rangeManager.token1().mint(address(rangeManager), 2e18);
        IRangeStrategyEngine.Decision memory decision = _deploy().checkpointMarketState();
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED));
    }

    function testMissingNftWithDebtAndNoReleasedAssetsIsNotBootstrap() public {
        IRangeStrategyEngine.Decision memory decision = _deploy().checkpointMarketState();
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.AAVE_CONSTRAINT));
    }

    function testRecoveryContextUsesRmAssetsWithoutCountingVaultPendingFunds() public {
        token0.mint(address(rangeManager), 2e18);
        rangeManager.token1().mint(address(rangeManager), 700e18);
        rangeManager.token1().mint(address(this), 90_000e18);
        RangeStrategyDnLib.Context memory context =
            RangeStrategyDnLib.loadContext(address(hedge), address(rangeManager), address(token0));
        assertEq(context.idleRmValueBase, 4700e8);
        assertEq(context.countedIdleRmToken0, 2e18 - hedge.donationDustToken0());
        assertEq(context.collateralBase, hedge.collateralBase());
        assertEq(context.debtBase, hedge.debtBase());
    }

    function testPositionedDnPoolEvaluatesTheFullGridUnderAaveConstraints() public {
        positionManager.setPosition(-600, 600, 34e18);
        rangeManager.setPositionExists(true);
        RangeStrategyEngine engine = _deploy();

        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
        IRangeStrategyEngine.Telemetry memory telemetry = engine.currentTelemetry();

        assertEq(telemetry.candidateCount, 18);
        assertGt(telemetry.admissibleCandidateCount, 0);
        assertEq(decision.currentTickLower, -600);
        assertEq(decision.currentTickUpper, 600);
        assertTrue(decision.reason != IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED);
        assertTrue(decision.reason != IRangeStrategyEngine.ReasonCode.AAVE_CONSTRAINT);
        if (decision.action == IRangeStrategyEngine.Action.RANGE_AND_HEDGE) {
            assertLt(decision.targetTickLower, 0);
            assertGt(decision.targetTickUpper, 0);
        }
    }

    function testAnalyticCandidateKeepsConfiguredMaxWidthAfterAlignment() public {
        positionManager.setPosition(-600, 600, 34e18);
        rangeManager.setPositionExists(true);
        rangeManager.setPriceCache(1);
        pool.setTwaps(1, 1);
        RangeStrategyEngine engine = _deploy();
        RangeStrategyEngineDnHarness(address(engine)).setRangeBounds(600, 600, 300, 600);
        RangeStrategyEngineDnHarness(address(engine)).setDecisionMode(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY);

        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
        IRangeStrategyEngine.Telemetry memory telemetry = engine.currentTelemetry();

        assertGt(telemetry.admissibleCandidateCount, 0, "alignment must preserve a bounded DN candidate");
        assertEq(decision.targetTickLower % pool.tickSpacing(), 0);
        assertEq(decision.targetTickUpper % pool.tickSpacing(), 0);
        assertLe(uint256(uint24(decision.targetTickUpper - decision.targetTickLower)) / 2, 600);
    }

    function testStrategyDustFilteringMatchesExecutionPerAddress() public {
        positionManager.setPosition(-600, 600, 1e12);
        rangeManager.setPositionExists(true);
        uint256 subDust = hedge.donationDustToken0() * 3 / 4;
        token0.mint(address(hedge), subDust);
        token0.mint(address(rangeManager), subDust);
        RangeStrategyEngine engine = _deploy();

        (,,, uint256 debtToken0, int256 effectiveShort,,) = engine.getHedgeStrategyState();
        assertEq(debtToken0, hedge.wethDebt(), "debt source unchanged");
        assertEq(effectiveShort, int256(debtToken0), "each sub-dust balance is ignored independently");
    }

    function testNegativeEffectiveShortUsesInventoryHedgeWithoutWaitingForRange() public {
        uint128 liquidity = 1e12;
        positionManager.setPosition(-600, 600, liquidity);
        rangeManager.setPositionExists(true);
        token0.mint(address(rangeManager), hedge.wethDebt() + 2e18);
        rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        RangeStrategyEngine engine = _deploy();

        IRangeStrategyEngine.Decision memory first = engine.checkpointMarketState();
        assertEq(uint8(first.action), uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));

        vm.warp(block.timestamp + 7_201);
        IRangeStrategyEngine.Decision memory recovery = engine.checkpointMarketState();
        assertEq(uint8(recovery.action), uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));
        assertEq(uint8(recovery.reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_DRIFT));
    }

    function testInfeasibleDirectBorrowCannotChaseHedgeWithRangeDuringCooldown() public {
        uint128 liquidity = 1e12;
        positionManager.setPosition(-600, 600, liquidity);
        rangeManager.setPositionExists(true);
        (uint256 targetShort,) = RangeOperations.strategyAmountsAtTick(-600, 600, 0, liquidity);
        uint256 effectiveShort = targetShort * 9_000 / 10_000;
        uint256 debtBase = effectiveShort * 2_000e8 / 1e18;
        uint256 collateralBase = (debtBase * 15_000 + 8_499) / 8_500;
        hedge.setHedgeState(collateralBase, debtBase, collateralBase, effectiveShort);
        rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        RangeStrategyEngine.InitialConfig memory cfg = _config();
        cfg.rebalanceCooldownSeconds = 20_000;
        RangeStrategyEngine engine = new RangeStrategyEngine(
            address(rangeManager),
            address(hedge),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL,
            cfg
        );

        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertTrue(
            decision.reason == IRangeStrategyEngine.ReasonCode.COOLDOWN_ACTIVE
                || decision.reason == IRangeStrategyEngine.ReasonCode.AAVE_CONSTRAINT
        );

        vm.warp(block.timestamp + 7_201);
        IRangeStrategyEngine.Decision memory persistentDecision = engine.checkpointMarketState();
        assertEq(uint8(persistentDecision.action), uint8(IRangeStrategyEngine.Action.RANGE_AND_HEDGE));
        assertEq(uint8(persistentDecision.reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_DRIFT));
    }

    function testPersistentOutOfRangeStateBypassesRangeCooldownAfterConfiguredDelay() public {
        positionManager.setPosition(-600, -60, 1e12);
        rangeManager.setPositionExists(true);
        rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        RangeStrategyEngine.InitialConfig memory cfg = _config();
        cfg.rebalanceCooldownSeconds = 20_000;
        cfg.maxOutOfRangeSeconds = 7_200;
        RangeStrategyEngine engine = new RangeStrategyEngine(
            address(rangeManager),
            address(hedge),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL,
            cfg
        );

        IRangeStrategyEngine.Decision memory initialDecision = engine.checkpointMarketState();
        assertEq(uint8(initialDecision.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(initialDecision.reason), uint8(IRangeStrategyEngine.ReasonCode.COOLDOWN_ACTIVE));

        vm.warp(block.timestamp + 7_201);
        IRangeStrategyEngine.Decision memory persistentDecision = engine.checkpointMarketState();
        assertEq(uint8(persistentDecision.action), uint8(IRangeStrategyEngine.Action.RANGE_AND_HEDGE));
        assertEq(uint8(persistentDecision.reason), uint8(IRangeStrategyEngine.ReasonCode.OUT_OF_RANGE_PERSISTENT));
    }

    function testDnShallowRangeExitNeedsConfirmationWithoutDelayingCriticalHedge() public view {
        RangeStrategyDnLib.ActionInput memory input = _shallowExitActionInput(uint64(block.timestamp));

        (IRangeStrategyEngine.Action action, IRangeStrategyEngine.ReasonCode reason) =
            RangeStrategyDnLib.selectAction(input);
        assertEq(uint8(action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(reason), uint8(IRangeStrategyEngine.ReasonCode.OUT_OF_RANGE_EVALUATING));

        input.range.criticalHedge = true;
        input.hedgeEligible = true;
        (action, reason) = RangeStrategyDnLib.selectAction(input);
        assertEq(uint8(action), uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));
        assertEq(uint8(reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_DRIFT));
    }

    function testDnShallowExitCanBeConfirmedByTwapPersistenceOrDepth() public {
        uint64 signalSince = uint64(block.timestamp);
        RangeStrategyDnLib.ActionInput memory input = _shallowExitActionInput(signalSince);
        RangeStrategyDnLib.Position memory position =
            RangeStrategyDnLib.Position({exists: true, inRange: false, lower: -600, upper: 600, liquidity: 1e12});

        (input.range.outOfRangeSince, input.range.exitConfirmed) =
            RangeStrategyDnLib.nextRangeExitState(position, 610, 610, 60, signalSince, 900);
        (IRangeStrategyEngine.Action action, IRangeStrategyEngine.ReasonCode reason) =
            RangeStrategyDnLib.selectAction(input);
        assertEq(uint8(action), uint8(IRangeStrategyEngine.Action.RANGE_AND_HEDGE));
        assertEq(uint8(reason), uint8(IRangeStrategyEngine.ReasonCode.EDGE_SUFFICIENT));

        input = _shallowExitActionInput(signalSince);
        vm.warp(block.timestamp + 900);
        (input.range.outOfRangeSince, input.range.exitConfirmed) =
            RangeStrategyDnLib.nextRangeExitState(position, 610, 0, 60, signalSince, 900);
        (action, reason) = RangeStrategyDnLib.selectAction(input);
        assertEq(uint8(action), uint8(IRangeStrategyEngine.Action.RANGE_AND_HEDGE));
        assertEq(uint8(reason), uint8(IRangeStrategyEngine.ReasonCode.EDGE_SUFFICIENT));

        input = _shallowExitActionInput(uint64(block.timestamp));
        input.range.liveTick = 730;
        (input.range.outOfRangeSince, input.range.exitConfirmed) =
            RangeStrategyDnLib.nextRangeExitState(position, 730, 0, 60, uint64(block.timestamp), 900);
        (action, reason) = RangeStrategyDnLib.selectAction(input);
        assertEq(uint8(action), uint8(IRangeStrategyEngine.Action.RANGE_AND_HEDGE));
        assertEq(uint8(reason), uint8(IRangeStrategyEngine.ReasonCode.EDGE_SUFFICIENT));
    }

    function testDnExitHysteresisNeedsSpotAndTwapInsideTheResetBand() public view {
        RangeStrategyDnLib.Position memory position =
            RangeStrategyDnLib.Position({exists: true, inRange: true, lower: -600, upper: 600, liquidity: 1e12});
        uint64 signalSince = uint64(block.timestamp - 900);

        (uint64 held,) = RangeStrategyDnLib.nextRangeExitState(position, 590, 590, 60, signalSince, 900);
        assertEq(held, signalSince);
        (uint64 reset,) = RangeStrategyDnLib.nextRangeExitState(position, 0, 0, 60, signalSince, 900);
        assertEq(reset, 0);
    }

    function testDnRangeExecutionClearsThePreviousRangeExitTimer() public {
        positionManager.setPosition(-1_200, -600, 1e12);
        rangeManager.setPositionExists(true);
        RangeStrategyEngineDnHarness harness =
            new RangeStrategyEngineDnHarness(address(rangeManager), address(hedge), address(treasury), _config());

        IRangeStrategyEngine.Decision memory decision = harness.checkpointMarketState();
        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.RANGE_AND_HEDGE));
        assertGt(harness.rangeExitSignalSinceForTest(), 0);

        vm.prank(address(rangeManager));
        harness.recordExecution(decision.decisionHash, decision.action, address(this));
        assertEq(harness.rangeExitSignalSinceForTest(), 0);
    }

    function testCriticalDriftNearRangeEdgeUsesFeasibleHedgeWithoutMovingRange() public {
        uint128 liquidity = 1e12;
        positionManager.setPosition(-60, 600, liquidity);
        rangeManager.setPositionExists(true);
        (uint256 targetShort,) = RangeOperations.strategyAmountsAtTick(-60, 600, 0, liquidity);
        uint256 effectiveShort = targetShort * 9_000 / 10_000;
        uint256 debtBase = effectiveShort * 2_000e8 / 1e18;
        uint256 collateralBase = debtBase * 4;
        hedge.setHedgeState(collateralBase, debtBase, collateralBase, effectiveShort);
        rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        RangeStrategyEngine engine = _deploy();

        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_DRIFT));
    }

    function testOrdinaryHedgeDriftRequiresConfirmationAndResetsBelowHysteresis() public {
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
            uint256 target
        ) = _hedgeControlFixture(7_800);

        RangeStrategyDnLib.HedgeControl memory first =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 100, 0, 0, 900);
        assertEq(first.driftBps, 2_200);
        assertFalse(first.critical);
        assertFalse(first.normalConfirmed);
        assertFalse(first.eligible);

        vm.warp(block.timestamp + 900);
        RangeStrategyDnLib.HedgeControl memory confirmed =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 100, first.signalSince, first.direction, 900);
        assertTrue(confirmed.normalConfirmed);
        assertTrue(confirmed.eligible);

        context.effectiveShortToken0 = int256(target * 8_300 / 10_000);
        context.debtBase = uint256(context.effectiveShortToken0);
        RangeStrategyDnLib.HedgeControl memory held =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 100, first.signalSince, first.direction, 900);
        assertEq(held.signalSince, first.signalSince);
        assertFalse(held.eligible);

        context.effectiveShortToken0 = int256(target * 8_600 / 10_000);
        context.debtBase = uint256(context.effectiveShortToken0);
        RangeStrategyDnLib.HedgeControl memory reset =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 100, first.signalSince, first.direction, 900);
        assertEq(reset.signalSince, 0);
        assertEq(reset.direction, 0);
    }

    function testDirectionChangeRearmsAndCriticalHedgeBypassesOrdinaryControls() public {
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
            uint256 target
        ) = _hedgeControlFixture(7_800);
        RangeStrategyDnLib.HedgeControl memory first =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 100, 0, 0, 900);

        vm.warp(block.timestamp + 900);
        context.effectiveShortToken0 = int256(target * 12_200 / 10_000);
        context.debtBase = uint256(context.effectiveShortToken0);
        RangeStrategyDnLib.HedgeControl memory reversed =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 100, first.signalSince, first.direction, 900);
        assertTrue(reversed.direction != first.direction);
        assertEq(reversed.signalSince, block.timestamp);
        assertFalse(reversed.eligible);

        context.effectiveShortToken0 = int256(target * 7_500 / 10_000);
        context.debtBase = uint256(context.effectiveShortToken0);
        context.lastAdjustmentAt = uint64(block.timestamp);
        RangeStrategyDnLib.HedgeControl memory critical =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 100, first.signalSince, first.direction, 900);
        assertTrue(critical.critical);
        assertTrue(critical.eligible);
    }

    function testOrdinaryHedgeCoalescesWithImminentRangeActionButCriticalHedgeDoesNot() public view {
        RangeStrategyDnLib.ActionInput memory input = RangeStrategyDnLib.ActionInput({
            range: RangeStrategyDnLib.RangeTimingInput({
                inRange: false,
                edgeEnough: false,
                criticalHedge: false,
                exitConfirmed: false,
                lower: -600,
                upper: 600,
                liveTick: 700,
                outOfRangeSince: uint64(block.timestamp - 4_000),
                lastRebalanceTime: 0,
                maxOutOfRangeSeconds: 7_200,
                rebalanceCooldownSeconds: 1_200,
                coalesceHorizonSeconds: 3_600
            }),
            sameRange: false,
            forceHedgeRecovery: false,
            hedgeEligible: true,
            hedgePending: false
        });
        (IRangeStrategyEngine.Action action, IRangeStrategyEngine.ReasonCode reason) =
            RangeStrategyDnLib.selectAction(input);
        assertEq(uint8(action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_COALESCING));

        input.range.criticalHedge = true;
        (action, reason) = RangeStrategyDnLib.selectAction(input);
        assertEq(uint8(action), uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));
        assertEq(uint8(reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_DRIFT));
    }

    function testRangeCooldownDoesNotBlockAnIndependentHedgeAdjustment() public {
        uint128 liquidity = 1e12;
        positionManager.setPosition(-1_200, 1_200, liquidity);
        rangeManager.setPositionExists(true);
        (uint256 targetShort,) = RangeOperations.strategyAmountsAtTick(-1_200, 1_200, 0, liquidity);
        uint256 effectiveShort = targetShort * 9_000 / 10_000;
        uint256 debtBase = effectiveShort * 2_000e8 / 1e18;
        uint256 collateralBase = (debtBase * 20_000 + 8_499) / 8_500;
        hedge.setHedgeState(collateralBase, debtBase, collateralBase, effectiveShort);
        rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        RangeStrategyEngine engine = _deploy();

        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_DRIFT));
    }

    function testEnginePersistsOrdinaryHedgeConfirmationAcrossCheckpoints() public {
        uint128 liquidity = 1e12;
        positionManager.setPosition(-1_200, 1_200, liquidity);
        rangeManager.setPositionExists(true);
        (uint256 targetShort,) = RangeOperations.strategyAmountsAtTick(-1_200, 1_200, 0, liquidity);
        uint256 effectiveShort = targetShort * 7_800 / 10_000;
        uint256 debtBase = effectiveShort * 2_000e8 / 1e18;
        uint256 collateralBase = debtBase * 4;
        hedge.setHedgeState(collateralBase, debtBase, collateralBase, effectiveShort);
        hedge.setHedgePolicy(2_000, 2_500, 14_400, 0);
        rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        RangeStrategyEngine.InitialConfig memory cfg = _config();
        cfg.rebalanceCooldownSeconds = 20_000;
        RangeStrategyEngine engine = new RangeStrategyEngine(
            address(rangeManager),
            address(hedge),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL,
            cfg
        );

        IRangeStrategyEngine.Decision memory first = engine.checkpointMarketState();
        assertEq(uint8(first.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(first.reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_CONFIRMING));

        vm.warp(block.timestamp + cfg.epochSeconds);
        IRangeStrategyEngine.Decision memory confirmed = engine.checkpointMarketState();
        assertEq(uint8(confirmed.action), uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));
        assertEq(uint8(confirmed.reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_DRIFT));
    }

    function testIdleStableReserveRestoresDirectHedgeWithoutRemintingTheRange() public {
        uint128 liquidity = 1e12;
        positionManager.setPosition(-1_200, 1_200, liquidity);
        rangeManager.setPositionExists(true);
        (uint256 targetShort,) = RangeOperations.strategyAmountsAtTick(-1_200, 1_200, 0, liquidity);
        uint256 effectiveShort = targetShort * 9_000 / 10_000;
        uint256 debtBase = effectiveShort * 2_000e8 / 1e18;
        uint256 collateralBase = (debtBase * 25_000 + 8_499) / 8_500;
        hedge.setHedgeState(collateralBase, debtBase, 0, effectiveShort);
        hedge.setIdleStableToken1(1_000_000e18);
        rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        RangeStrategyEngine engine = _deploy();

        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.HEDGE_DRIFT));
    }

    function testCappedNegativeInventoryUsesUnchangedDebtAndPreservesStressFloor() public pure {
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
            uint256 target
        ) = _hedgeControlFixture(10_000);
        context.effectiveShortToken0 = -int256(target);
        context.maxInventorySwapToken0 = target / 2;
        context.availableBorrowsBase = 0;
        (uint256 drift,, bool feasible) = RangeStrategyDnLib.hedgeOnlyStatus(context, position, risk, 0);
        assertEq(drift, 20_000);
        assertTrue(feasible, "capped leg only adds collateral, no borrow headroom required");
        context.collateralBase = 0;
        context.idleStableBase = 0;
        context.maxInventorySwapToken0 = 1;
        (,, feasible) = RangeStrategyDnLib.hedgeOnlyStatus(context, position, risk, 0);
        assertFalse(feasible, "normalization cannot waive the stressed HF check");
        context.maxInventorySwapToken0 = 0;
        (,, feasible) = RangeStrategyDnLib.hedgeOnlyStatus(context, position, risk, 0);
        assertFalse(feasible, "zero progress never becomes eligible");
    }

    function testHedgeAlignedSearchRejectsRecoveryThatHugsTheLivePriceEdge() public pure {
        RangeStrategyDnLib.Context memory context = RangeStrategyDnLib.Context({
            idleRmValueBase: 0,
            countedIdleRmToken0: 0,
            maxInventorySwapToken0: 5e18,
            configured: true,
            depositPending: false,
            inventoryNormalizationPending: false,
            collateralBase: 100_000_000,
            debtBase: 45_000_000,
            healthFactorBps: 15_010,
            availableBorrowsBase: 30_000_000,
            idleStableBase: 0,
            debtToken0: 232_376_698_529_070,
            effectiveShortToken0: 232_376_698_529_070,
            price0: 326_500_029_700,
            price1: 99_985_862,
            token0Decimals: 18,
            token1Decimals: 6,
            variableBorrowRateRay: 24_756_972_009_886_337_144_383_732,
            hedgeTargetBps: 10_000,
            adjustThresholdBps: 1_000,
            hfRepairTriggerBps: 14_000,
            liquidationThresholdBps: 7_800,
            reserveHfTargetBps: 15_000,
            operationalHfTargetBps: 25_000,
            borrowLtvBps: 7_500,
            swapSlippageBps: 100,
            criticalHedgeBps: 1_010,
            cooldownSeconds: 7_200,
            lastAdjustmentAt: 0
        });
        RangeStrategyDnLib.Position memory position = RangeStrategyDnLib.Position({
            exists: true, inRange: true, lower: -201_710, upper: -194_950, liquidity: 1e12
        });
        RangeStrategyDnLib.RiskConfig memory risk = RangeStrategyDnLib.RiskConfig({
            tailRiskBps: 2_500, minStressHfBps: 12_500, hedgeOnlyMinEdgeBps: 2_000, strategicHorizonSeconds: 3_600
        });
        RangeStrategyDnLib.SearchConfig memory searchConfig = RangeStrategyDnLib.SearchConfig({
            referenceTick: -195_403,
            liveTick: -195_403,
            analyticalAnchor: -195_496,
            tickSpacing: 10,
            forecastTrendTicks: -93,
            forecastVolatilityTicks: 159,
            analyticalWidth: 4_500,
            forecastFeeRateBps: 0,
            minHalfRangeTicks: 100,
            maxHalfRangeTicks: 4_500,
            maxSkewBps: 2_000,
            maxCenterMoveBps: 2_500,
            maxWidthChangeBps: 5_000,
            transitionCostBps: 30,
            analyticOnly: false
        });

        RangeStrategyDnLib.SearchResult memory result =
            RangeStrategyDnLib.searchCandidates(context, position, risk, searchConfig);

        assertFalse(result.bestRecovery.admissible);
    }

    function testObservedFeeRateLibraryKeepsTheCanonicalFixedPointCalculation() public pure {
        uint256 growthDelta = (uint256(1) << 128) / 1_000;
        RangeStrategyDnLib.FeeRateInput memory input = RangeStrategyDnLib.FeeRateInput({
            feeGrowth0: growthDelta,
            feeGrowth1: growthDelta,
            previousGrowth0: 0,
            previousGrowth1: 0,
            elapsed: 1 days,
            liveTick: 0,
            price0: 1,
            price1: 1,
            token0Decimals: 0,
            token1Decimals: 0,
            epochSeconds: 3_600,
            fallbackRangeDownTicks: 600,
            fallbackRangeUpTicks: 600,
            tickSpacing: 10
        });

        uint256 feeAmount = growthDelta * 1e12 >> 128;
        (uint256 reference0, uint256 reference1) = RangeOperations.strategyAmountsAtTick(-600, 600, 0, 1e12);
        uint256 expected = ((feeAmount * 2) * 10_000 * 3_600) / ((reference0 + reference1) * 1 days);

        assertGt(expected, 0);
        assertLt(expected, 2_000);
        assertEq(RangeStrategyDnLib.observedFeeRateBps(input), expected);
    }

    function testCommunityKeeperHasPriorityThenProtocolBotCanCheckpointAtSixtySeconds() public {
        RangeStrategyEngine engine = _deploy();
        address communityKeeper = address(0xBEEF);
        rangeManager.setProtocolBotCaller(address(this), true);
        uint256 nextEpochStart = ((block.timestamp / 3_600) + 1) * 3_600;

        vm.warp(nextEpochStart + 59);
        vm.expectRevert(RangeStrategyEngine.KeeperWindowActive.selector);
        engine.checkpointMarketState();

        vm.prank(communityKeeper);
        IRangeStrategyEngine.Decision memory keeperDecision = engine.checkpointMarketState();
        assertEq(keeperDecision.epoch, nextEpochStart / 3_600);

        uint256 followingEpochStart = nextEpochStart + 3_600;
        vm.warp(followingEpochStart + 59);
        vm.expectRevert(RangeStrategyEngine.KeeperWindowActive.selector);
        engine.checkpointMarketState();

        vm.warp(followingEpochStart + 60);
        IRangeStrategyEngine.Decision memory botDecision = engine.checkpointMarketState();
        assertEq(botDecision.epoch, followingEpochStart / 3_600);
    }

    function testCandidateCompositionIsNormalizedToCurrentLpValue() public pure {
        (uint256 currentToken0,) = RangeOperations.strategyAmountsAtTick(-300, 300, 0, 1e12);
        uint256 sameRangeToken0 = RangeOperations.strategyCandidateToken0ForCurrentValue(-300, 300, -300, 300, 0, 1e12);
        (uint256 unnormalizedWiderToken0,) = RangeOperations.strategyAmountsAtTick(-600, 600, 0, 1e12);
        uint256 normalizedWiderToken0 =
            RangeOperations.strategyCandidateToken0ForCurrentValue(-300, 300, -600, 600, 0, 1e12);

        assertEq(sameRangeToken0, currentToken0);
        assertTrue(normalizedWiderToken0 != unnormalizedWiderToken0);
    }

    function testInitialMintFailsClosedWhenRealDnBorrowRateIsUnavailable() public {
        aavePool.setUnavailable(true);
        RangeStrategyEngine engine = _deploy();
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.AAVE_CONSTRAINT));
    }

    function testCriticalHealthFactorBypassesUnavailableOrdinaryBorrowRateData() public {
        aavePool.setUnavailable(true);
        hedge.setHealthFactor(12e17);
        RangeStrategyEngine engine = _deploy();
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.HF_REPAIR));
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.HEALTH_FACTOR_CRITICAL));
    }

    function testCriticalHealthFactorRepairRemainsExecutableWithinSameCheckpoint() public {
        hedge.setHealthFactor(12e17);
        RangeStrategyEngine engine = _deploy();
        IRangeStrategyEngine.Decision memory first = engine.checkpointMarketState();

        vm.prank(address(hedge));
        engine.recordExecution(first.decisionHash, IRangeStrategyEngine.Action.HF_REPAIR, address(this));

        IRangeStrategyEngine.Decision memory second = engine.previewDecision();
        assertEq(uint8(second.action), uint8(IRangeStrategyEngine.Action.HF_REPAIR));
        assertEq(second.decisionHash, first.decisionHash);
        assertEq(uint8(second.reason), uint8(IRangeStrategyEngine.ReasonCode.HEALTH_FACTOR_CRITICAL));
    }

    function testExecutionRecorderIsBoundToTheActionContract() public {
        hedge.setHealthFactor(12e17);
        RangeStrategyEngine engine = _deploy();
        IRangeStrategyEngine.Decision memory emergency = engine.checkpointMarketState();

        vm.prank(address(rangeManager));
        vm.expectRevert(RangeStrategyEngine.UnauthorizedExecutionRecorder.selector);
        engine.recordExecution(emergency.decisionHash, IRangeStrategyEngine.Action.HF_REPAIR, address(this));

        vm.prank(address(hedge));
        vm.expectRevert(RangeStrategyEngine.UnauthorizedExecutionRecorder.selector);
        engine.recordExecution(emergency.decisionHash, IRangeStrategyEngine.Action.RANGE_AND_HEDGE, address(this));
    }

    function testCriticalHealthFactorArisingMidEpochUsesASeparateLiveSafetyDecision() public {
        RangeStrategyEngine engine = _deploy();
        IRangeStrategyEngine.Decision memory checkpointDecision = engine.checkpointMarketState();

        hedge.setHealthFactor(12e17);
        IRangeStrategyEngine.Decision memory emergency = engine.previewDecision();
        IRangeStrategyEngine.Decision memory repeated = engine.previewDecision();
        assertEq(uint8(emergency.action), uint8(IRangeStrategyEngine.Action.HF_REPAIR));
        assertEq(uint8(emergency.reason), uint8(IRangeStrategyEngine.ReasonCode.HEALTH_FACTOR_CRITICAL));
        assertTrue(emergency.decisionHash != checkpointDecision.decisionHash);
        assertEq(repeated.decisionHash, emergency.decisionHash, "unchanged safety state must be deterministic");

        vm.prank(address(hedge));
        engine.recordExecution(emergency.decisionHash, emergency.action, address(this));

        hedge.setHealthFactor(2e18);
        IRangeStrategyEngine.Decision memory recovered = engine.previewDecision();
        assertEq(recovered.decisionHash, checkpointDecision.decisionHash);
        assertEq(uint8(recovered.action), uint8(checkpointDecision.action));
    }

    function testDnEngineRejectsEveryNonDnProfileAndMissingHedge() public {
        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        new RangeStrategyEngine(
            address(rangeManager),
            address(hedge),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.EXPOSED,
            _config()
        );

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        new RangeStrategyEngine(
            address(rangeManager),
            address(0),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL,
            _config()
        );

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        new RangeStrategyEngine(
            address(rangeManager),
            address(rangeManager),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL,
            _config()
        );
    }

    function testDecisionValidityMustMatchTheCanonicalEpoch() public {
        RangeStrategyEngine.InitialConfig memory cfg = _config();
        cfg.decisionValiditySeconds = 300;

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        new RangeStrategyEngine(
            address(rangeManager),
            address(hedge),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL,
            cfg
        );
    }

    function testDnHedgePolicyCanOnlyUseBoundedNonZeroThresholds() public {
        RangeStrategyEngine engine = _deploy();
        RangeStrategyEngineDnHarness(address(engine)).setDnHedgePolicy(1_250, 150);
        (,,,,,,,,,,,,,,,,, uint16 minEdgeBps, uint16 minDeltaBps) = engine.strategyConfig();
        assertEq(minEdgeBps, 1_250);
        assertEq(minDeltaBps, 150);

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        RangeStrategyEngineDnHarness(address(engine)).setDnHedgePolicy(0, 150);
        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        RangeStrategyEngineDnHarness(address(engine)).setDnHedgePolicy(1_250, 2_001);

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        RangeStrategyEngineDnHarness(address(engine)).setRangeBounds(320, 320, 301, 359);
    }

    function _shallowExitActionInput(uint64 signalSince)
        private
        pure
        returns (RangeStrategyDnLib.ActionInput memory input)
    {
        input = RangeStrategyDnLib.ActionInput({
            range: RangeStrategyDnLib.RangeTimingInput({
                inRange: false,
                edgeEnough: true,
                criticalHedge: false,
                exitConfirmed: false,
                lower: -600,
                upper: 600,
                liveTick: 610,
                outOfRangeSince: signalSince,
                lastRebalanceTime: 0,
                maxOutOfRangeSeconds: 7_200,
                rebalanceCooldownSeconds: 1_200,
                coalesceHorizonSeconds: 3_600
            }),
            sameRange: false,
            forceHedgeRecovery: false,
            hedgeEligible: false,
            hedgePending: false
        });
    }

    function _config() private pure returns (RangeStrategyEngine.InitialConfig memory cfg) {
        cfg = RangeStrategyEngine.InitialConfig({
            epochSeconds: 3_600,
            tacticalHorizonSeconds: 900,
            strategicHorizonSeconds: 3_600,
            decisionValiditySeconds: 3_600,
            rebalanceCooldownSeconds: 1_200,
            maxOutOfRangeSeconds: 7_200,
            fallbackRangeUpTicks: 600,
            fallbackRangeDownTicks: 600,
            minHalfRangeTicks: 300,
            maxHalfRangeTicks: 2_400,
            maxSkewBps: 3_000,
            minEdgeBps: 100,
            tailRiskBps: 1_000,
            learningInfluenceBps: 1_000,
            maxLearningInfluenceBps: 2_000,
            maxCenterMoveBps: 5_000,
            maxWidthChangeBps: 5_000,
            transitionCostBps: 20,
            dnMinStressHfBps: 13_000,
            dnHedgeOnlyMinEdgeBps: 1_000,
            dnMinHedgeDeltaBps: 100
        });
    }

    function testPendingDepositUnlocksSmallEconomicHedgeAndClearsAfterRepair() public {
        vm.warp(100_000);
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
            uint256 target
        ) = _hedgeControlFixture(7500);
        RangeStrategyDnLib.HedgeControl memory control =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 2000, 0, 0, 900);
        assertLt(control.exposureBps, 2000);
        assertFalse(control.eligible, "ordinary economic filter is unchanged");
        context.depositPending = true;
        control = RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 2000, 0, 0, 900);
        assertTrue(control.critical);
        assertTrue(control.eligible);
        context.depositPending = false;
        assertFalse(RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 2000, 0, 0, 900).eligible);
        context.depositPending = true;
        context.effectiveShortToken0 = int256(target);
        assertFalse(RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 2000, 0, 0, 900).eligible);
        context.effectiveShortToken0 = int256(target * 7500 / 10000);
        context.collateralBase = 0;
        context.availableBorrowsBase = 0;
        assertFalse(
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 2000, 0, 0, 900).eligible,
            "capacity remains mandatory"
        );
    }

    function testPendingDepositOrdinaryHedgeRetainsConfirmationAndCooldown() public {
        vm.warp(100_000);
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
        ) = _hedgeControlFixture(7800);
        context.depositPending = true;
        context.lastAdjustmentAt = 100_000;
        RangeStrategyDnLib.HedgeControl memory first =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 2000, 0, 0, 900);
        assertFalse(first.eligible);
        vm.warp(100_900);
        assertFalse(
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 2000, first.signalSince, first.direction, 900)
            .eligible
        );
        vm.warp(114_400);
        assertTrue(
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 2000, first.signalSince, first.direction, 900)
            .eligible
        );
    }

    function testRecordedInventoryContinuationPreservesDirectionBelowOrdinaryGates() public {
        vm.warp(100_000);
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
            uint256 target
        ) = _hedgeControlFixture(9900);
        context.debtToken0 = target;
        context.debtBase = target;
        context.lastAdjustmentAt = uint64(block.timestamp);
        context.inventoryNormalizationPending = true;
        RangeStrategyDnLib.HedgeControl memory control =
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 650, 0, 0, 900);
        assertTrue(control.eligible, "final inventory chunk needs no ordinary signal or queued deposit");
        assertEq(control.direction, 1, "engine inventory lane retains the live direction");
        assertFalse(control.critical);
        assertFalse(control.normalConfirmed);
        context.inventoryNormalizationPending = false;
        assertFalse(RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 650, 0, 0, 900).eligible);
        context.inventoryNormalizationPending = true;
        context.debtToken0 = uint256(context.effectiveShortToken0);
        assertFalse(
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 650, 0, 0, 900).eligible,
            "stale continuation cannot authorize a borrow without inventory"
        );
        context.debtToken0 = target;
        context.effectiveShortToken0 = int256(target * 10100 / 10000);
        assertFalse(
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 650, 0, 0, 900).eligible,
            "continuation cannot bypass the opposite direction's ordinary gates"
        );
        context.effectiveShortToken0 = int256(target * 9900 / 10000);
        context.collateralBase = 0;
        assertFalse(
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 650, 0, 0, 900).eligible,
            "stressed health-factor protection remains mandatory"
        );
    }

    function testContinuationDoesNotScheduleAnUnrepresentableSwapOutput() public {
        vm.warp(100_000);
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
            uint256 target
        ) = _hedgeControlFixture(10000);
        context.inventoryNormalizationPending = true;
        context.effectiveShortToken0 = int256(target - 1);
        context.lastAdjustmentAt = uint64(block.timestamp);
        assertFalse(
            RangeStrategyDnLib.hedgeControl(context, position, risk, 0, 650, 0, 0, 900).eligible,
            "one output unit before slippage rounds to zero and cannot be executed"
        );
    }

    function _hedgeControlFixture(uint16 effectiveBps)
        private
        pure
        returns (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
            uint256 target
        )
    {
        position = RangeStrategyDnLib.Position({exists: true, inRange: true, lower: -600, upper: 600, liquidity: 1e12});
        (target,) = RangeOperations.strategyAmountsAtTick(position.lower, position.upper, 0, position.liquidity);
        uint256 effectiveShort = target * effectiveBps / 10_000;
        context = RangeStrategyDnLib.Context({
            idleRmValueBase: 0,
            countedIdleRmToken0: 0,
            maxInventorySwapToken0: 5e18,
            configured: true,
            depositPending: false,
            inventoryNormalizationPending: false,
            collateralBase: target * 10,
            debtBase: effectiveShort,
            healthFactorBps: 30_000,
            availableBorrowsBase: target * 10,
            idleStableBase: 0,
            debtToken0: effectiveShort,
            effectiveShortToken0: int256(effectiveShort),
            price0: 1,
            price1: 1,
            token0Decimals: 0,
            token1Decimals: 0,
            variableBorrowRateRay: 3e25,
            hedgeTargetBps: 10_000,
            adjustThresholdBps: 2_000,
            hfRepairTriggerBps: 14_000,
            liquidationThresholdBps: 8_000,
            reserveHfTargetBps: 15_000,
            operationalHfTargetBps: 25_000,
            borrowLtvBps: 7_500,
            swapSlippageBps: 100,
            criticalHedgeBps: 2_500,
            cooldownSeconds: 14_400,
            lastAdjustmentAt: 0
        });
        risk = RangeStrategyDnLib.RiskConfig({
            tailRiskBps: 1_000, minStressHfBps: 13_000, hedgeOnlyMinEdgeBps: 1_000, strategicHorizonSeconds: 3_600
        });
    }

    function testFuzzProjectedHfPreservesBothOriginalThresholds(uint64 debtSeed, uint64 assetsSeed, uint16 stressSeed)
        public
        pure
    {
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
        ) = _hedgeControlFixture(10000);
        context.debtBase = bound(uint256(debtSeed), 1, 1e15);
        context.collateralBase = bound(uint256(assetsSeed), 1, context.debtBase * 4);
        risk.minStressHfBps = uint16(bound(uint256(stressSeed), 10000, 30000));
        uint256 operating =
            (context.debtBase * context.operationalHfTargetBps - 1) / context.liquidationThresholdBps + 1;
        uint256 collateral = context.collateralBase < operating ? context.collateralBase : operating;
        uint256 stressedDebt = context.debtBase * (10000 + risk.tailRiskBps) / 10000;
        bool expected = collateral * context.liquidationThresholdBps / context.debtBase >= context.reserveHfTargetBps
            && collateral * context.liquidationThresholdBps / stressedDebt >= risk.minStressHfBps;
        (,, bool feasible) = RangeStrategyDnLib.hedgeOnlyStatus(context, position, risk, 0);
        assertEq(feasible, expected, "reserve and stressed HF remain conjunctive with the same rounding");
    }

    function testProjectedHfAcceptsEqualityAndRejectsOneUnitBelow() public pure {
        (
            RangeStrategyDnLib.Context memory context,
            RangeStrategyDnLib.Position memory position,
            RangeStrategyDnLib.RiskConfig memory risk,
        ) = _hedgeControlFixture(10000);
        context.debtBase = 8000;
        context.collateralBase = 15000;
        risk.tailRiskBps = 0;
        for (uint256 threshold = 0; threshold < 2; threshold++) {
            risk.minStressHfBps = threshold == 0 ? 13000 : 16000;
            context.collateralBase = threshold == 0 ? 15000 : 16000;
            (,, bool feasible) = RangeStrategyDnLib.hedgeOnlyStatus(context, position, risk, 0);
            assertTrue(feasible, "equality is accepted");
            context.collateralBase--;
            (,, feasible) = RangeStrategyDnLib.hedgeOnlyStatus(context, position, risk, 0);
            assertFalse(feasible, "one unit below reserve or stress HF is refused");
        }
    }

    function testConfigurationRefreshSameEpochPreservesLearningAndBountyForBotAndKeeper() public {
        hedge.setHedgeState(0, 0, 0, 0);
        RangeStrategyEngine engine = _deploy();
        vm.warp(1_000_800); // Start of epoch: ordinary checkpoints still favour external keepers.
        engine.checkpointMarketState();
        rangeManager.setProtocolBotCaller(address(0xB07), true);
        for (uint256 i; i < 4; ++i) {
            bytes32 oldHash = engine.previewDecision().decisionHash;
            IRangeStrategyEngine.Telemetry memory previous = engine.currentTelemetry();
            (uint16[4] memory trend, uint16[3] memory vol, uint16[3] memory fees) = engine.getExpertWeights();
            if (i == 0) RangeStrategyEngineDnHarness(address(engine)).setRangeBounds(900, 900, 900, 2400);
            if (i == 1) RangeStrategyEngineDnHarness(address(engine)).setRiskParameters(2500, 1200, 200, 4000, 4000);
            if (i == 2) RangeStrategyEngineDnHarness(address(engine)).setLearningInfluence(1500);
            if (i == 3) {
                RangeStrategyEngineDnHarness(address(engine))
                    .setDecisionMode(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY);
            }
            assertTrue(engine.checkpointDue());
            assertFalse(engine.previewDecision().dataFresh);
            vm.expectRevert(RangeStrategyEngine.DecisionMismatch.selector);
            engine.validateDecision(oldHash);
            vm.prank(i % 2 == 0 ? address(0xB07) : address(0xCAFE));
            IRangeStrategyEngine.Decision memory refreshed = engine.checkpointMarketState();
            assertTrue(refreshed.dataFresh);
            assertFalse(engine.checkpointDue());
            assertEq(refreshed.epoch, previous.epoch);
            assertNotEq(refreshed.decisionHash, oldHash);
            engine.validateDecision(refreshed.decisionHash);
            assertGe(uint256(uint24(refreshed.targetTickUpper - refreshed.targetTickLower)) / 2, 900);
            IRangeStrategyEngine.Telemetry memory current = engine.currentTelemetry();
            assertEq(current.checkpointTimestamp, previous.checkpointTimestamp);
            assertFalse(current.learningUpdated);
            (uint16[4] memory newTrend, uint16[3] memory newVol, uint16[3] memory newFees) = engine.getExpertWeights();
            assertEq(keccak256(abi.encode(trend, vol, fees)), keccak256(abi.encode(newTrend, newVol, newFees)));
            assertEq(treasury.payments(), 1);
        }
        RangeStrategyEngineDnHarness(address(engine)).setRangeBounds(900, 900, 900, 2400);
        RangeStrategyEngineDnHarness(address(engine)).setRiskParameters(2500, 1200, 200, 4000, 4000);
        RangeStrategyEngineDnHarness(address(engine)).setLearningInfluence(1500);
        RangeStrategyEngineDnHarness(address(engine)).setDecisionMode(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY);
        assertTrue(engine.checkpointDue());
        engine.checkpointMarketState();
        assertFalse(engine.checkpointDue());
        assertEq(treasury.payments(), 1, "governance calls do not add bounty epochs");
        vm.warp(block.timestamp + 3600);
        engine.checkpointMarketState();
        assertEq(treasury.payments(), 2, "next epoch still pays normally");
    }

    function testHedgePolicyInvalidationPreservesUrgentHealthFactorRepair() public {
        RangeStrategyEngine engine = _deploy();
        engine.checkpointMarketState();
        RangeStrategyEngineDnHarness(address(engine)).setDnHedgePolicy(222, 111);
        assertTrue(engine.checkpointDue());
        hedge.setHealthFactor(12e17);
        IRangeStrategyEngine.Decision memory emergency = engine.previewDecision();
        assertEq(uint8(emergency.action), uint8(IRangeStrategyEngine.Action.HF_REPAIR));
        assertTrue(emergency.dataFresh);
        engine.validateDecision(emergency.decisionHash);
        hedge.setHealthFactor(2e18);
        assertFalse(engine.previewDecision().dataFresh);
        engine.checkpointMarketState();
        assertFalse(engine.checkpointDue());
        RangeStrategyEngineDnHarness(address(engine)).setDnHedgePolicy(222, 111);
        assertTrue(engine.checkpointDue());
        engine.checkpointMarketState();
        assertFalse(engine.checkpointDue());
    }

    function _deploy() private returns (RangeStrategyEngine engine) {
        engine = new RangeStrategyEngineDnHarness(address(rangeManager), address(hedge), address(treasury), _config());
    }
    function testExternalExecutionProgramCannotBeInstalled() public {
        RangeStrategyEngine engine = _deploy();
        (bool ok,) = address(engine).call(abi.encodeWithSignature(
            "installExecutionCore(address,address,bytes32)", address(this), address(this), bytes32(uint256(1))));
        assertFalse(ok, "strategy code must stay in the company-approved native template");
    }
}

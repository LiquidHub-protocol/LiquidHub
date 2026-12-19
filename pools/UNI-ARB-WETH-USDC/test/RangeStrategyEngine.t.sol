// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import "../contracts/src/RangeStrategyEngine.sol";

contract StrategyTokenMock is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract StrategyPoolMock {
    int24 public immutable tickSpacing = 60;
    uint256 public feeGrowthGlobal0X128;
    uint256 public feeGrowthGlobal1X128;
    int24 public tacticalTick;
    int24 public strategicTick;

    function setTwaps(int24 tactical, int24 strategic) external {
        tacticalTick = tactical;
        strategicTick = strategic;
    }

    function setFeeGrowth(uint256 fee0, uint256 fee1) external {
        feeGrowthGlobal0X128 = fee0;
        feeGrowthGlobal1X128 = fee1;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        require(secondsAgos.length == 3, "three canonical observations");
        tickCumulatives = new int56[](3);
        uint32 tacticalHorizon = secondsAgos[1] - secondsAgos[2];
        uint32 strategicHorizon = secondsAgos[0] - secondsAgos[2];
        tickCumulatives[0] = -int56(strategicTick) * int56(uint56(strategicHorizon));
        tickCumulatives[1] = -int56(tacticalTick) * int56(uint56(tacticalHorizon));
        secondsPerLiquidityCumulativeX128s = new uint160[](3);
    }
}

contract StrategyPositionManagerMock {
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
        return (0, address(0), address(0), address(0), 3000, lower, upper, liquidity, 0, 0, 0, 0);
    }
}

contract StrategyRangeManagerMock {
    address public immutable vault;
    StrategyPoolMock public immutable pool;
    StrategyTokenMock public immutable token0;
    StrategyTokenMock public immutable token1;
    StrategyPositionManagerMock public immutable positionManager;
    uint256[] private _positions;
    uint64 public lastRebalanceTime;
    uint256 public refreshCount;
    uint128 public price0 = 2_000e8;
    uint128 public price1 = 1e8;
    uint160 public sqrtPriceX96 = uint160(1 << 96);
    int24 public liveTick;
    bool public cacheValid = true;
    mapping(address => bool) private protocolBotCallers;

    constructor(
        address vault_,
        StrategyPoolMock pool_,
        StrategyTokenMock token0_,
        StrategyTokenMock token1_,
        StrategyPositionManagerMock positionManager_
    ) {
        vault = vault_;
        pool = pool_;
        token0 = token0_;
        token1 = token1_;
        positionManager = positionManager_;
    }

    function setPriceCache(int24 tick, bool valid) external {
        liveTick = tick;
        cacheValid = valid;
    }

    function setOraclePrices(uint128 price0_, uint128 price1_) external {
        price0 = price0_;
        price1 = price1_;
    }

    function setPosition(uint256 tokenId, int24 lower, int24 upper, uint128 liquidity) external {
        delete _positions;
        if (tokenId != 0) _positions.push(tokenId);
        positionManager.setPosition(lower, upper, liquidity);
    }

    function setLastRebalanceTime(uint64 timestamp) external {
        lastRebalanceTime = timestamp;
    }

    function setProtocolBotCaller(address caller, bool enabled) external {
        protocolBotCallers[caller] = enabled;
    }

    function isProtocolBotCaller(address caller) external view returns (bool) {
        return protocolBotCallers[caller];
    }

    function getOwnerPositions() external view returns (uint256[] memory) {
        return _positions;
    }

    function refreshPriceCache() external {
        refreshCount++;
    }

    function priceCache() external view returns (uint128, uint128, uint160, int24, uint64, bool) {
        return (price0, price1, sqrtPriceX96, liveTick, uint64(block.timestamp), cacheValid);
    }

    function config() external view returns (uint24, uint8, uint8, uint16, uint24, uint64, bool, uint32) {
        return (3000, 18, 18, 100, 100, lastRebalanceTime, true, 1);
    }

    function recordExecution(RangeStrategyEngine engine, bytes32 decisionHash, IRangeStrategyEngine.Action action)
        external
    {
        engine.recordExecution(decisionHash, action, msg.sender);
    }
}

contract StrategyTreasuryMock {
    uint256 public paymentCount;
    uint64 public paidEpoch;
    address public keeper;

    function payStrategyCheckpointBounty(address keeper_, uint64 epoch_) external {
        paymentCount++;
        keeper = keeper_;
        paidEpoch = epoch_;
    }
}

contract RangeStrategyEngineHarness is RangeStrategyEngine {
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

    constructor(
        address rangeManager_,
        address hedge_,
        address treasury_,
        IRangeStrategyEngine.StrategyProfile profile_,
        InitialConfig memory cfg
    ) RangeStrategyEngine(rangeManager_, hedge_, treasury_, profile_, cfg) {}

    function exitConfirmedForTest(int24 lower, int24 upper, int24 liveTick, uint256 outsideDepth, uint256 halfWidth)
        external
        view
        returns (bool)
    {
        PositionState memory position = PositionState({
            exists: true, inRange: liveTick > lower && liveTick < upper, lower: lower, upper: upper, liquidity: 1e12
        });
        return _exitConfirmed(position, liveTick, outsideDepth, halfWidth);
    }
}

contract RangeStrategyEngineTest is Test {
    function installationSealed() external pure returns (bool) {
        return false;
    }
    StrategyTokenMock internal token0;
    StrategyTokenMock internal token1;
    StrategyPoolMock internal pool;
    StrategyPositionManagerMock internal positionManager;
    StrategyRangeManagerMock internal rangeManager;
    StrategyTreasuryMock internal treasury;
    RangeStrategyEngine internal engine;

    function setUp() public {
        token0 = new StrategyTokenMock("Token 0", "TK0");
        token1 = new StrategyTokenMock("Token 1", "TK1");
        pool = new StrategyPoolMock();
        positionManager = new StrategyPositionManagerMock();
        rangeManager = new StrategyRangeManagerMock(address(this), pool, token0, token1, positionManager);
        treasury = new StrategyTreasuryMock();
        pool.setTwaps(0, 0);
        rangeManager.setPriceCache(0, true);
        vm.warp(1_000_000);
        engine = _deploy(IRangeStrategyEngine.StrategyProfile.EXPOSED, address(0));
    }

    function testDeploymentFixesPoolProfileOwnerAndHybridMode() public view {
        assertEq(engine.owner(), address(this));
        assertEq(engine.rangeManager(), address(rangeManager));
        assertEq(engine.pool(), address(pool));
        assertEq(engine.treasury(), address(treasury));
        assertEq(uint8(engine.profile()), uint8(IRangeStrategyEngine.StrategyProfile.EXPOSED));
        assertEq(uint8(engine.decisionMode()), uint8(IRangeStrategyEngine.DecisionMode.HYBRID));
        assertEq(engine.strategyVersion(), 2);
        assertEq(engine.learningInfluenceBps(), 1_000);
    }

    function testCheckpointIsCanonicalUniqueAndPaysOnce() public {
        uint64 expectedEpoch = uint64(block.timestamp / 3_600);
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(decision.epoch, expectedEpoch);
        assertTrue(decision.dataFresh);
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED));
        assertEq(treasury.paymentCount(), 1);
        assertEq(treasury.paidEpoch(), expectedEpoch);
        assertEq(rangeManager.refreshCount(), 1);
        assertFalse(engine.checkpointDue());

        vm.expectRevert(RangeStrategyEngine.CheckpointNotDue.selector);
        engine.checkpointMarketState();
        assertEq(treasury.paymentCount(), 1);
    }

    function testCommunityKeeperHasPriorityThenProtocolBotCanCheckpointAtSixtySeconds() public {
        address communityKeeper = address(0xBEEF);
        rangeManager.setProtocolBotCaller(address(this), true);
        uint256 nextEpochStart = ((block.timestamp / 3_600) + 1) * 3_600;

        vm.warp(nextEpochStart + 59);
        vm.expectRevert(RangeStrategyEngine.KeeperWindowActive.selector);
        engine.checkpointMarketState();

        vm.prank(communityKeeper);
        IRangeStrategyEngine.Decision memory keeperDecision = engine.checkpointMarketState();
        assertEq(keeperDecision.epoch, nextEpochStart / 3_600);
        assertEq(treasury.keeper(), communityKeeper);

        uint256 followingEpochStart = nextEpochStart + 3_600;
        vm.warp(followingEpochStart + 59);
        vm.expectRevert(RangeStrategyEngine.KeeperWindowActive.selector);
        engine.checkpointMarketState();

        vm.warp(followingEpochStart + 60);
        IRangeStrategyEngine.Decision memory botDecision = engine.checkpointMarketState();
        assertEq(botDecision.epoch, followingEpochStart / 3_600);
        assertEq(treasury.keeper(), address(this));
    }

    function testCanonicalTwapsAndTelemetryComeFromPoolObservations() public {
        pool.setTwaps(120, 40);
        rangeManager.setPriceCache(125, true);
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
        IRangeStrategyEngine.Telemetry memory telemetry = engine.currentTelemetry();

        assertEq(telemetry.tacticalTwapTick, 120);
        assertEq(telemetry.strategicTwapTick, 40);
        assertEq(telemetry.spotTick, 125);
        assertEq(telemetry.candidateCount, 9);
        assertGt(telemetry.admissibleCandidateCount, 0);
        assertEq(telemetry.decisionHash, decision.decisionHash);
    }

    function testSecondEpochUpdatesBoundedExpertWeights() public {
        engine.checkpointMarketState();
        pool.setTwaps(180, 60);
        pool.setFeeGrowth(uint256(1) << 128, uint256(2) << 128);
        rangeManager.setPriceCache(180, true);
        vm.warp(block.timestamp + 3_600);
        engine.checkpointMarketState();

        (uint16[4] memory trend, uint16[3] memory volatility, uint16[3] memory fees) = engine.getExpertWeights();
        assertEq(uint256(trend[0]) + trend[1] + trend[2] + trend[3], 10_000);
        assertEq(uint256(volatility[0]) + volatility[1] + volatility[2], 10_000);
        assertEq(uint256(fees[0]) + fees[1] + fees[2], 10_000);
        for (uint256 i; i < 4; ++i) {
            assertGe(trend[i], 500);
        }
        for (uint256 i; i < 3; ++i) {
            assertGe(volatility[i], 500);
            assertGe(fees[i], 500);
        }
        assertTrue(engine.currentTelemetry().learningUpdated);
    }

    function testFeeExpertsAreScoredAgainstTheNewlyRealizedEpoch() public {
        engine.checkpointMarketState();
        uint256 nextEpochBoundary = ((block.timestamp / 3_600) + 1) * 3_600;

        pool.setFeeGrowth(uint256(1) << 128, uint256(1) << 128);
        vm.warp(nextEpochBoundary);
        engine.checkpointMarketState();

        nextEpochBoundary += 3_600;
        vm.warp(nextEpochBoundary);
        engine.checkpointMarketState();

        pool.setFeeGrowth(uint256(2) << 128, uint256(2) << 128);
        nextEpochBoundary += 3_600;
        vm.warp(nextEpochBoundary);
        engine.checkpointMarketState();

        (,, uint16[3] memory fees) = engine.getExpertWeights();
        assertGt(fees[1], fees[0], "slow fee expert matched the newly realized fee epoch better");
    }

    function testDecisionHashToleratesSmallExecutionDriftButRejectsLargeMovement() public {
        IRangeStrategyEngine.Decision memory checkpointDecision = engine.checkpointMarketState();

        rangeManager.setPriceCache(60, true);
        IRangeStrategyEngine.Decision memory executable = engine.previewDecision();
        assertTrue(executable.dataFresh);
        assertEq(executable.decisionHash, checkpointDecision.decisionHash);
        assertEq(executable.targetTickLower, checkpointDecision.targetTickLower);
        assertEq(executable.targetTickUpper, checkpointDecision.targetTickUpper);

        rangeManager.setPriceCache(180, true);
        IRangeStrategyEngine.Decision memory stale = engine.previewDecision();
        assertFalse(stale.dataFresh);
        assertEq(uint8(stale.action), uint8(IRangeStrategyEngine.Action.CHECKPOINT_ONLY));
        assertEq(uint8(stale.reason), uint8(IRangeStrategyEngine.ReasonCode.DATA_STALE));
    }

    function testDecisionRemainsFreshUntilTheNextCanonicalEpoch() public {
        engine.checkpointMarketState();
        vm.warp(block.timestamp + 301);
        IRangeStrategyEngine.Decision memory currentEpoch = engine.previewDecision();
        assertTrue(currentEpoch.dataFresh);

        vm.warp(((block.timestamp / 3_600) + 1) * 3_600);
        IRangeStrategyEngine.Decision memory nextEpoch = engine.previewDecision();
        assertFalse(nextEpoch.dataFresh);
        assertEq(uint8(nextEpoch.action), uint8(IRangeStrategyEngine.Action.CHECKPOINT_ONLY));
        assertEq(uint8(nextEpoch.reason), uint8(IRangeStrategyEngine.ReasonCode.CHECKPOINT_DUE));
    }

    function testProgressiveMintSkewStopsOldPlanAndAcceptsNextCanonicalRange() public {
        RangeStrategyEngine strategy = engine;
        rangeManager.setPosition(1, -600, -300, 1e12);
        rangeManager.setPriceCache(600, true);
        pool.setTwaps(600, 600);
        IRangeStrategyEngine.Decision memory plan = strategy.checkpointMarketState();
        assertEq(uint8(plan.action), uint8(IRangeStrategyEngine.Action.RANGE_REBALANCE));
        rangeManager.recordExecution(strategy, plan.decisionHash, plan.action);
        rangeManager.setPosition(0, 0, 0, 0);
        assertEq(strategy.previewDecision().decisionHash, plan.decisionHash, "burn alone preserves the plan");
        int24 liveTick = plan.targetTickUpper - 1;
        rangeManager.setPriceCache(liveTick, true);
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
        _checkMintSkew(engine);
        rangeManager.setPriceCache(0, true);
        pool.setTwaps(0, 0);
        rangeManager.setOraclePrices(1e8, 1e8);
        _checkMintSkew(_deploy(IRangeStrategyEngine.StrategyProfile.STABLE, address(0)));
    }

    function _checkMintSkew(RangeStrategyEngine strategy) private {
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
        rangeManager.setPriceCache(driftedTick, true);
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

    function testFreshMintTargetsContainThePriceAndRespectTheLiveSkew() public {
        IRangeStrategyEngine.Decision memory initial = engine.checkpointMarketState();
        int24 center = (initial.targetTickUpper + initial.targetTickLower) / 2;
        int24 allowedDistance = (initial.targetTickUpper - initial.targetTickLower) / 2 * 3 / 10 + pool.tickSpacing();
        int24[5] memory liveTicks = [int24(-120), -60, 0, 60, 120];
        for (uint256 i; i < liveTicks.length; ++i) {
            rangeManager.setPriceCache(liveTicks[i], true);
            IRangeStrategyEngine.Decision memory decision = engine.previewDecision();
            assertEq(decision.dataFresh, liveTicks[i] >= center - allowedDistance && liveTicks[i] <= center + allowedDistance);
            if (decision.dataFresh) {
                assertLt(decision.targetTickLower, liveTicks[i]);
                assertGt(decision.targetTickUpper, liveTicks[i]);
            } else {
                assertEq(decision.decisionHash, bytes32(0));
            }
        }
    }

    function testTargetRangeIsAlignedAndWithinGovernanceBounds() public {
        pool.setTwaps(175, 75);
        rangeManager.setPriceCache(180, true);
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        assertEq(decision.targetTickLower % pool.tickSpacing(), 0);
        assertEq(decision.targetTickUpper % pool.tickSpacing(), 0);
        assertLt(decision.targetTickLower, decision.currentTick);
        assertGt(decision.targetTickUpper, decision.currentTick);
        uint256 halfWidth = uint256(uint24(decision.targetTickUpper - decision.targetTickLower)) / 2;
        assertGe(halfWidth, 300);
        assertLe(halfWidth, 2_400);
        int256 center = (int256(decision.targetTickLower) + decision.targetTickUpper) / 2;
        uint256 centerDistance = uint256(
            center > decision.currentTick ? center - decision.currentTick : int256(decision.currentTick) - center
        );
        assertLe(centerDistance * 10_000, halfWidth * 3_000 + uint256(uint24(pool.tickSpacing())) * 10_000);
    }

    function testAnalyticCandidateKeepsConfiguredMaxWidthAfterAlignment() public {
        RangeStrategyEngineHarness(address(engine)).setRangeBounds(600, 600, 300, 600);
        RangeStrategyEngineHarness(address(engine)).setDecisionMode(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY);
        rangeManager.setPriceCache(1, true);
        pool.setTwaps(1, 1);

        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
        IRangeStrategyEngine.Telemetry memory telemetry = engine.currentTelemetry();

        assertEq(telemetry.candidateCount, 1);
        assertEq(telemetry.admissibleCandidateCount, 1, "alignment must not discard the bounded candidate");
        assertEq(decision.targetTickLower, -600);
        assertEq(decision.targetTickUpper, 600);
        assertLe(uint256(uint24(decision.targetTickUpper - decision.targetTickLower)) / 2, 600);
    }

    function testDeepOutOfRangeDecisionCanOnlyBeRecordedOnce() public {
        rangeManager.setPosition(1, -600, -300, 1e12);
        rangeManager.setPriceCache(600, true);
        pool.setTwaps(600, 600);
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.RANGE_REBALANCE));
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.OUT_OF_RANGE_DEEP));
        assertLt(decision.currentScoreBps, 0, "inactive current range must retain its economic penalty");

        rangeManager.recordExecution(engine, decision.decisionHash, decision.action);
        IRangeStrategyEngine.Decision memory afterExecution = engine.previewDecision();
        assertEq(uint8(afterExecution.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(afterExecution.reason), uint8(IRangeStrategyEngine.ReasonCode.DECISION_ALREADY_EXECUTED));
    }

    function testShallowExitWaitsForConfirmationWhenTwapRemainsInside() public {
        rangeManager.setPosition(1, -600, 600, 1e12);
        rangeManager.setPriceCache(610, true);
        pool.setTwaps(0, 0);
        RangeStrategyEngineHarness harness = _deployHarness();

        IRangeStrategyEngine.Decision memory first = harness.checkpointMarketState();
        assertEq(uint8(first.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(first.reason), uint8(IRangeStrategyEngine.ReasonCode.OUT_OF_RANGE_EVALUATING));
        assertFalse(harness.exitConfirmedForTest(-600, 600, 610, 10, 600));

        vm.warp(block.timestamp + 3_600);
        assertTrue(harness.exitConfirmedForTest(-600, 600, 610, 10, 600));
    }

    function testPersistentOutOfRangeBypassesLongerRebalanceCooldown() public {
        RangeStrategyEngine.InitialConfig memory cfg = _config();
        cfg.rebalanceCooldownSeconds = 20_000;
        cfg.maxOutOfRangeSeconds = 7_200;
        RangeStrategyEngine localEngine = new RangeStrategyEngineHarness(
            address(rangeManager), address(0), address(treasury), IRangeStrategyEngine.StrategyProfile.EXPOSED, cfg
        );

        rangeManager.setPosition(1, -600, 600, 1e12);
        rangeManager.setPriceCache(610, true);
        rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        pool.setTwaps(0, 0);

        IRangeStrategyEngine.Decision memory initialDecision = localEngine.checkpointMarketState();
        assertEq(uint8(initialDecision.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(initialDecision.reason), uint8(IRangeStrategyEngine.ReasonCode.COOLDOWN_ACTIVE));

        vm.warp(block.timestamp + 7_201);
        IRangeStrategyEngine.Decision memory persistentDecision = localEngine.checkpointMarketState();
        assertEq(uint8(persistentDecision.action), uint8(IRangeStrategyEngine.Action.RANGE_REBALANCE));
        assertEq(uint8(persistentDecision.reason), uint8(IRangeStrategyEngine.ReasonCode.OUT_OF_RANGE_PERSISTENT));
    }

    function testTacticalTwapConfirmsAFirstCheckpointShallowExit() public {
        rangeManager.setPosition(1, -600, 600, 1e12);
        rangeManager.setPriceCache(610, true);
        pool.setTwaps(610, 0);
        RangeStrategyEngineHarness harness = _deployHarness();

        harness.checkpointMarketState();
        assertTrue(harness.exitConfirmedForTest(-600, 600, 610, 10, 600));
    }

    function testMaterialExitDepthConfirmsBeforeTwapLeavesTheRange() public {
        rangeManager.setPosition(1, -600, 600, 1e12);
        rangeManager.setPriceCache(730, true);
        pool.setTwaps(0, 0);
        RangeStrategyEngineHarness harness = _deployHarness();

        harness.checkpointMarketState();
        assertTrue(harness.exitConfirmedForTest(-600, 600, 730, 130, 600));
    }

    function testDeepReentryClearsThePreviousShallowExitSignal() public {
        rangeManager.setPosition(1, -600, 600, 1e12);
        rangeManager.setPriceCache(610, true);
        pool.setTwaps(0, 0);
        engine.checkpointMarketState();

        uint256 reentryTimestamp = block.timestamp + 3_600;
        vm.warp(reentryTimestamp);
        rangeManager.setPriceCache(0, true);
        pool.setTwaps(0, 0);
        engine.checkpointMarketState();

        vm.warp(reentryTimestamp + 3_600);
        rangeManager.setPriceCache(610, true);
        pool.setTwaps(0, 0);
        IRangeStrategyEngine.Decision memory freshExit = engine.checkpointMarketState();
        assertEq(uint8(freshExit.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(freshExit.reason), uint8(IRangeStrategyEngine.ReasonCode.OUT_OF_RANGE_EVALUATING));
    }

    function testSuccessfulRangeExecutionStartsTheNextExitWithAFreshTimer() public {
        rangeManager.setPosition(1, -600, -300, 1e12);
        rangeManager.setPriceCache(600, true);
        pool.setTwaps(600, 600);
        RangeStrategyEngineHarness harness = _deployHarness();

        IRangeStrategyEngine.Decision memory executed = harness.checkpointMarketState();
        assertEq(uint8(executed.action), uint8(IRangeStrategyEngine.Action.RANGE_REBALANCE));
        rangeManager.recordExecution(harness, executed.decisionHash, executed.action);

        vm.warp(block.timestamp + 3_600);
        rangeManager.setPosition(1, -600, 600, 1e12);
        rangeManager.setPriceCache(610, true);
        pool.setTwaps(0, 0);
        harness.checkpointMarketState();

        assertFalse(harness.exitConfirmedForTest(-600, 600, 610, 10, 600));
    }

    function testExecutionRecorderRejectsCallerAndMismatchedHash() public {
        rangeManager.setPosition(1, -600, -300, 1e12);
        rangeManager.setPriceCache(600, true);
        pool.setTwaps(600, 600);
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();

        vm.expectRevert(RangeStrategyEngine.UnauthorizedExecutionRecorder.selector);
        engine.recordExecution(decision.decisionHash, decision.action, address(this));

        vm.expectRevert(RangeStrategyEngine.DecisionMismatch.selector);
        rangeManager.recordExecution(engine, bytes32(uint256(1)), decision.action);
    }

    function testInvalidOracleFailsClosedWithoutCheckpointOrBounty() public {
        rangeManager.setPriceCache(0, false);
        vm.expectRevert(RangeStrategyEngine.StrategyDataUnavailable.selector);
        engine.checkpointMarketState();
        assertEq(engine.currentTelemetry().epoch, 0);
        assertEq(treasury.paymentCount(), 0);
    }

    function testGovernanceSettersAreOwnerOnlyAndBounded() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        RangeStrategyEngineHarness(address(engine)).setLearningInfluence(500);

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        RangeStrategyEngineHarness(address(engine)).setLearningInfluence(2_001);
        RangeStrategyEngineHarness(address(engine)).setLearningInfluence(0);
        assertEq(engine.learningInfluenceBps(), 0);

        RangeStrategyEngineHarness(address(engine)).setDecisionMode(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY);
        assertEq(uint8(engine.decisionMode()), uint8(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY));

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        RangeStrategyEngineHarness(address(engine)).setRangeBounds(100, 600, 300, 2_400);
        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        RangeStrategyEngineHarness(address(engine)).setRangeBounds(320, 320, 301, 359);
        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        RangeStrategyEngineHarness(address(engine)).setRiskParameters(5_001, 1_000, 100, 2_000, 2_000);
    }

    function testHorizonsAreDeploymentConfigurationOnly() public {
        (bool ok,) = address(engine)
            .call(
                abi.encodeWithSignature(
                    "setHorizons(uint32,uint32,uint32,uint32,uint32)", 3_600, 900, 3_600, 300, 7_200
                )
            );
        assertFalse(ok, "horizon mutation selector must not exist after deployment");
    }

    function testStandardEngineRejectsDeltaNeutralProfileAndHedgeAddress() public {
        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        _deploy(IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL, address(1));

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        _deploy(IRangeStrategyEngine.StrategyProfile.EXPOSED, address(1));
    }

    function testDecisionValidityMustMatchTheCanonicalEpoch() public {
        RangeStrategyEngine.InitialConfig memory cfg = _config();
        cfg.decisionValiditySeconds = 300;

        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        new RangeStrategyEngineHarness(
            address(rangeManager), address(0), address(treasury), IRangeStrategyEngine.StrategyProfile.EXPOSED, cfg
        );
    }

    function testStableProfileFailsClosedDuringMaterialDepeg() public {
        rangeManager.setOraclePrices(1e8, 1e8);
        RangeStrategyEngine stableEngine = _deploy(IRangeStrategyEngine.StrategyProfile.STABLE, address(0));
        rangeManager.setOraclePrices(97e6, 1e8);

        IRangeStrategyEngine.Decision memory decision = stableEngine.checkpointMarketState();
        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.NO_ACTION));
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.ORACLE_GUARD));
    }

    function testStableLiveDepegGuardAndRecoveryDuringBurnedPosition() public {
        rangeManager.setPosition(1, -600, 600, 1e18);
        rangeManager.setOraclePrices(1e8, 1e8);
        RangeStrategyEngine stable = _deploy(IRangeStrategyEngine.StrategyProfile.STABLE, address(0));
        IRangeStrategyEngine.Decision memory initial = stable.checkpointMarketState();
        rangeManager.setPosition(0, 0, 0, 0);
        assertEq(uint8(stable.previewDecision().reason), uint8(IRangeStrategyEngine.ReasonCode.DATA_STALE));
        for (uint256 i; i < 2; ++i) {
            rangeManager.setOraclePrices(i == 0 ? 97e6 : 1e8, i == 0 ? 1e8 : 97e6);
            IRangeStrategyEngine.Decision memory guarded = stable.previewDecision();
            assertEq(uint8(guarded.reason), uint8(IRangeStrategyEngine.ReasonCode.ORACLE_GUARD));
            assertEq(guarded.epoch, initial.epoch);
        }
        rangeManager.setOraclePrices(98e6, 1e8); // exactly 2%, admitted by the configured policy
        assertTrue(stable.previewDecision().reason != IRangeStrategyEngine.ReasonCode.ORACLE_GUARD);
        rangeManager.setOraclePrices(1e8, 1e8);
        assertEq(uint8(stable.previewDecision().reason), uint8(IRangeStrategyEngine.ReasonCode.DATA_STALE));
    }

    function testStableBootstrapAtPegAndSmallMarketMoveRemainAdmissible() public {
        rangeManager.setPosition(0, 0, 0, 0);
        rangeManager.setOraclePrices(1e8, 1e8);
        RangeStrategyEngine stable = _deploy(IRangeStrategyEngine.StrategyProfile.STABLE, address(0));
        IRangeStrategyEngine.Decision memory decision = stable.checkpointMarketState();
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED));
        assertTrue(decision.dataFresh);
        rangeManager.setOraclePrices(995e5, 1e8);
        assertTrue(stable.previewDecision().dataFresh);
    }

    function testScenarioMathIsDeterministicAndTailRiskCannotImproveScore() public pure {
        RangeOperations.StrategyScenarioInput memory lowRisk = RangeOperations.StrategyScenarioInput({
            lower: -600,
            upper: 600,
            liveTick: 0,
            trendTicks: 40,
            volatilityTicks: 120,
            forecastFeeRateBps: 300,
            analyticalWidthTicks: 600,
            tailRiskBps: 100
        });
        RangeOperations.StrategyScenarioInput memory highRisk = lowRisk;
        highRisk.tailRiskBps = 5_000;
        (int32 scoreA, int32 feesA, int32 riskA) = RangeOperations.evaluateStrategyScenarios(lowRisk);
        (int32 scoreB, int32 feesB, int32 riskB) = RangeOperations.evaluateStrategyScenarios(highRisk);
        assertEq(feesA, feesB);
        assertLe(scoreB, scoreA);
        assertGe(riskB, riskA);
    }

    function testResearchMirrorVectorV1MatchesFixedPointStrategyMath() public pure {
        RangeOperations.StrategyScenarioInput memory input = RangeOperations.StrategyScenarioInput({
            lower: -600,
            upper: 600,
            liveTick: 0,
            trendTicks: 40,
            volatilityTicks: 80,
            forecastFeeRateBps: 120,
            analyticalWidthTicks: 600,
            tailRiskBps: 1000
        });
        (int32 score, int32 expectedFees, int32 risk) = RangeOperations.evaluateStrategyScenarios(input);
        assertEq(score, 116, "RANGE_STRATEGY_MIRROR_VECTOR_V1 score");
        assertEq(expectedFees, 120, "RANGE_STRATEGY_MIRROR_VECTOR_V1 fees");
        assertEq(risk, 3, "RANGE_STRATEGY_MIRROR_VECTOR_V1 risk");

        uint16[4] memory trendWeights = [uint16(2500), 2500, 2500, 2500];
        int24[4] memory trendPredictions = [int24(100), -50, 20, 0];
        uint16[4] memory nextTrend = RangeOperations.updateTrendExpertWeights(trendWeights, trendPredictions, 80);
        assertEq(nextTrend[0], 2634);
        assertEq(nextTrend[1], 2433);
        assertEq(nextTrend[2], 2499);
        assertEq(nextTrend[3], 2434);

        uint16[3] memory unsignedWeights = [uint16(3334), 3333, 3333];
        uint24[3] memory unsignedPredictions = [uint24(100), 200, 300];
        uint16[3] memory nextUnsigned =
            RangeOperations.updateUnsignedExpertWeights(unsignedWeights, unsignedPredictions, 180, 25);
        assertEq(nextUnsigned[0], 3320);
        assertEq(nextUnsigned[1], 3435);
        assertEq(nextUnsigned[2], 3245);

        int24[4] memory combineTrend = [int24(100), -50, 20, 0];
        uint24[3] memory combineVolatility = [uint24(100), 200, 300];
        uint24[3] memory combineFees = [uint24(30), 60, 90];
        uint16[4] memory combineTrendWeights = [uint16(2700), 2300, 2600, 2400];
        uint16[3] memory combineVolatilityWeights = [uint16(3500), 3000, 3500];
        uint16[3] memory combineFeeWeights = [uint16(3000), 4000, 3000];
        (int24 trend, uint24 volatility, uint16 fees, uint16 uncertainty) = RangeOperations.combineStrategyForecasts(
            combineTrend,
            combineVolatility,
            combineFees,
            combineTrendWeights,
            combineVolatilityWeights,
            combineFeeWeights,
            2500
        );
        assertEq(trend, 18);
        assertEq(volatility, 199);
        assertEq(fees, 59);
        assertEq(uncertainty, 126);

        (uint256 amount0, uint256 amount1) = RangeOperations.strategyAmountsAtTick(-600, 600, 0, 1e12);
        assertEq(amount0, 29_553_010_879);
        assertEq(amount1, 29_553_010_879);
    }

    function testAnalyticOnlyUsesOneCandidateAndZeroAdaptiveInfluence() public {
        RangeStrategyEngineHarness(address(engine)).setDecisionMode(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY);
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
        IRangeStrategyEngine.Telemetry memory telemetry = engine.currentTelemetry();

        assertEq(decision.learningInfluenceBps, 0);
        assertEq(telemetry.candidateCount, 1);
        assertEq(telemetry.admissibleCandidateCount, 1);
        assertFalse(telemetry.learningUpdated);
        assertTrue(telemetry.learningFrozen);
    }

    function testZeroInfluenceIgnoresLearnedExpertWeights() public pure {
        int24[4] memory trendPredictions = [int24(100), -80, 40, 0];
        uint24[3] memory volatilityPredictions = [uint24(20), 100, 300];
        uint24[3] memory feePredictions = [uint24(10), 200, 500];
        uint16[4] memory weightsA = [uint16(8_500), 500, 500, 500];
        uint16[4] memory weightsB = [uint16(500), 500, 500, 8_500];
        uint16[3] memory unsignedA = [uint16(9_000), 500, 500];
        uint16[3] memory unsignedB = [uint16(500), 500, 9_000];

        (int24 trendA, uint24 volatilityA, uint16 feesA, uint16 uncertaintyA) = RangeOperations.combineStrategyForecasts(
            trendPredictions, volatilityPredictions, feePredictions, weightsA, unsignedA, unsignedA, 0
        );
        (int24 trendB, uint24 volatilityB, uint16 feesB, uint16 uncertaintyB) = RangeOperations.combineStrategyForecasts(
            trendPredictions, volatilityPredictions, feePredictions, weightsB, unsignedB, unsignedB, 0
        );

        assertEq(trendA, trendB);
        assertEq(volatilityA, volatilityB);
        assertEq(feesA, feesB);
        assertEq(uncertaintyA, uncertaintyB);
    }

    function testFuzzStrategyAmountsStayOneSidedOutsideRange(int24 tick) public pure {
        tick = int24(bound(int256(tick), -1_000, 1_000));
        (uint256 amount0, uint256 amount1) = RangeOperations.strategyAmountsAtTick(-300, 300, tick, 1e12);
        if (tick <= -300) assertEq(amount1, 0);
        if (tick >= 300) assertEq(amount0, 0);
        if (tick > -300 && tick < 300) {
            assertGt(amount0, 0);
            assertGt(amount1, 0);
        }
    }

    function testConfigurationRefreshSameEpochPreservesLearningAndBountyForBotAndKeeper() public {
        vm.warp(1_000_800); // Start of epoch: ordinary checkpoints still favour external keepers.
        engine.checkpointMarketState();
        rangeManager.setProtocolBotCaller(address(0xB07), true);
        for (uint256 i; i < 4; ++i) {
            bytes32 oldHash = engine.previewDecision().decisionHash;
            IRangeStrategyEngine.Telemetry memory previous = engine.currentTelemetry();
            (uint16[4] memory trend, uint16[3] memory vol, uint16[3] memory fees) = engine.getExpertWeights();
            if (i == 0) RangeStrategyEngineHarness(address(engine)).setRangeBounds(900, 900, 900, 2400);
            if (i == 1) RangeStrategyEngineHarness(address(engine)).setRiskParameters(2500, 1200, 200, 4000, 4000);
            if (i == 2) RangeStrategyEngineHarness(address(engine)).setLearningInfluence(1500);
            if (i == 3) {
                RangeStrategyEngineHarness(address(engine))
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
            assertEq(treasury.paymentCount(), 1);
        }
        RangeStrategyEngineHarness(address(engine)).setRangeBounds(900, 900, 900, 2400);
        RangeStrategyEngineHarness(address(engine)).setRiskParameters(2500, 1200, 200, 4000, 4000);
        RangeStrategyEngineHarness(address(engine)).setLearningInfluence(1500);
        RangeStrategyEngineHarness(address(engine)).setDecisionMode(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY);
        assertTrue(engine.checkpointDue());
        engine.checkpointMarketState();
        assertFalse(engine.checkpointDue());
        assertEq(treasury.paymentCount(), 1, "governance calls do not add bounty epochs");
        vm.warp(block.timestamp + 3600);
        engine.checkpointMarketState();
        assertEq(treasury.paymentCount(), 2, "next epoch still pays normally");
    }

    function testTightenedRangeInvalidatesPreviouslyExecutableRebalance() public {
        RangeStrategyEngineHarness(address(engine)).setRangeBounds(600, 600, 300, 600);
        RangeStrategyEngineHarness(address(engine)).setDecisionMode(IRangeStrategyEngine.DecisionMode.ANALYTIC_ONLY);
        rangeManager.setPosition(1, -600, -300, 1e12);
        rangeManager.setPriceCache(600, true);
        pool.setTwaps(600, 600);
        IRangeStrategyEngine.Decision memory old = engine.checkpointMarketState();
        assertEq(uint8(old.action), uint8(IRangeStrategyEngine.Action.RANGE_REBALANCE));
        assertEq(old.targetTickUpper - old.targetTickLower, 1200);
        RangeStrategyEngineHarness(address(engine)).setRangeBounds(900, 900, 900, 2400);
        vm.expectRevert(RangeStrategyEngine.DecisionMismatch.selector);
        rangeManager.recordExecution(engine, old.decisionHash, old.action);
        IRangeStrategyEngine.Decision memory current = engine.checkpointMarketState();
        assertTrue(current.dataFresh);
        assertGe(current.targetTickUpper - current.targetTickLower, 1800);
        rangeManager.recordExecution(engine, current.decisionHash, current.action);
    }

    function testStableConfigurationRefreshKeepsDepegGuard() public {
        engine = _deploy(IRangeStrategyEngine.StrategyProfile.STABLE, address(0));
        rangeManager.setOraclePrices(1e8, 1e8);
        engine.checkpointMarketState();
        RangeStrategyEngineHarness(address(engine)).setLearningInfluence(1500);
        rangeManager.setOraclePrices(1e8, 90e6);
        IRangeStrategyEngine.Decision memory current = engine.checkpointMarketState();
        assertFalse(engine.previewDecision().dataFresh);
        vm.expectRevert(RangeStrategyEngine.DecisionMismatch.selector);
        engine.validateDecision(current.decisionHash);
        assertEq(uint8(current.reason), uint8(IRangeStrategyEngine.ReasonCode.ORACLE_GUARD));
    }

    function _deploy(IRangeStrategyEngine.StrategyProfile profile, address hedge)
        internal
        returns (RangeStrategyEngine deployed)
    {
        deployed = new RangeStrategyEngineHarness(address(rangeManager), hedge, address(treasury), profile, _config());
    }

    function _deployHarness() private returns (RangeStrategyEngineHarness deployed) {
        deployed = new RangeStrategyEngineHarness(
            address(rangeManager),
            address(0),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.EXPOSED,
            _config()
        );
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
            dnMinStressHfBps: 0
        });
    }
    function testExternalExecutionProgramCannotBeInstalled() public {
        (bool ok,) = address(engine).call(abi.encodeWithSignature(
            "installExecutionCore(address,address,bytes32)", address(this), address(this), bytes32(uint256(1))));
        assertFalse(ok, "strategy code must stay in the company-approved native template");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import "forge-std/StdJson.sol";
import "v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import "../contracts/src/RangeStrategyEngine.sol";

contract ForkParityPositionManagerMock {
    int24 private _lower;
    int24 private _upper;
    uint128 private _liquidity;

    function setPosition(int24 lower_, int24 upper_, uint128 liquidity_) external {
        _lower = lower_;
        _upper = upper_;
        _liquidity = liquidity_;
    }

    function positions(uint256)
        external
        view
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128)
    {
        return (0, address(0), address(0), address(0), 500, _lower, _upper, _liquidity, 0, 0, 0, 0);
    }
}

contract ForkParityRangeManagerMock {
    address public immutable vault;
    IUniswapV3Pool public immutable pool;
    address public immutable token0;
    INonfungiblePositionManager public immutable positionManager;
    uint24 private immutable _fee;
    uint8 private immutable _token0Decimals;
    uint8 private immutable _token1Decimals;

    uint128 private _price0;
    uint128 private _price1;
    int24 private _liveTick;
    uint64 private _lastRebalanceTime;
    bool private _positionExists;

    constructor(
        address vault_,
        IUniswapV3Pool pool_,
        address token0_,
        ForkParityPositionManagerMock positionManager_,
        uint8 token0Decimals_,
        uint8 token1Decimals_
    ) {
        vault = vault_;
        pool = pool_;
        token0 = token0_;
        positionManager = INonfungiblePositionManager(address(positionManager_));
        _fee = pool_.fee();
        _token0Decimals = token0Decimals_;
        _token1Decimals = token1Decimals_;
    }

    function setObservation(uint128 price0_, uint128 price1_, int24 liveTick_) external {
        _price0 = price0_;
        _price1 = price1_;
        _liveTick = liveTick_;
    }

    function setPosition(bool exists, int24 lower, int24 upper, uint128 liquidity) external {
        require(!exists || (lower < upper && liquidity > 0), "invalid parity position");
        _positionExists = exists;
        ForkParityPositionManagerMock(address(positionManager)).setPosition(lower, upper, liquidity);
    }

    function setLastRebalanceTime(uint64 timestamp) external {
        _lastRebalanceTime = timestamp;
    }

    function getOwnerPositions() external view returns (uint256[] memory positions) {
        positions = new uint256[](_positionExists ? 1 : 0);
        if (_positionExists) positions[0] = 1;
    }

    function refreshPriceCache() external {}

    function isProtocolBotCaller(address) external pure returns (bool) {
        return false;
    }

    function priceCache() external view returns (uint128, uint128, uint160, int24, uint64, bool) {
        return (_price0, _price1, uint160(1 << 96), _liveTick, uint64(block.timestamp), true);
    }

    function config() external view returns (uint24, uint8, uint8, uint16, uint24, uint64, bool, uint32) {
        return (_fee, _token0Decimals, _token1Decimals, 100, 100, _lastRebalanceTime, true, 1);
    }
}

contract ForkParityTreasuryMock {
    uint256 public payments;

    function payStrategyCheckpointBounty(address, uint64) external {
        payments++;
    }
}

contract RangeStrategyForkParityTest is Test {
    using stdJson for string;

    uint128 private constant SAMPLE_LIQUIDITY = 1e12;

    struct ExpectedArrays {
        uint256[] actions;
        uint256[] admissibleCandidateCounts;
        int256[] analyticalAnchorTicks;
        uint256[] blockNumbers;
        uint256[] candidateCounts;
        int256[] currentScores;
        int256[] expectedFees;
        uint256[] edges;
        uint256[] fastVolatilityTicks;
        uint256[] forecastFeeRates;
        int256[] forecastTrendTicks;
        uint256[] forecastVolatilityTicks;
        bool[] learningUpdated;
        string[] price0;
        string[] price1;
        uint256[] reasons;
        int256[] riskPenalties;
        uint256[] slowVolatilityTicks;
        int256[] spotTicks;
        int256[] strategicTicks;
        int256[] tacticalTicks;
        int256[] targetScores;
        int256[] targetTickLower;
        int256[] targetTickUpper;
        uint256[] thresholds;
        uint256[] timestamps;
        int256[] transitionCosts;
        uint256[] uncertainties;
    }

    function testHistoricalForkParity() public {
        string memory fixturePath = vm.envOr("RANGE_STRATEGY_FORK_FIXTURE", string(""));
        if (bytes(fixturePath).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "Full tests require RANGE_STRATEGY_FORK_FIXTURE");
            vm.skip(true);
        }

        string memory json = vm.readFile(fixturePath);
        assertEq(json.readString(".schema"), "liquidhub.range-strategy-fork-fixture.v2", "Obsolete fork fixture: regenerate with current --pool configuration");
        bytes32 profileName = keccak256(bytes(json.readString(".profile")));
        require(profileName == keccak256("EXPOSED") || profileName == keccak256("STABLE"), "fixture profile");
        IRangeStrategyEngine.StrategyProfile profile = profileName == keccak256("STABLE")
            ? IRangeStrategyEngine.StrategyProfile.STABLE : IRangeStrategyEngine.StrategyProfile.EXPOSED;
        ExpectedArrays memory expected = _readExpected(json);
        uint256 cases = expected.blockNumbers.length;
        assertGt(cases, 0, "empty fixture");
        _assertArrayLengths(expected, cases);

        uint256 forkId = vm.createSelectFork(vm.envString("RPC_URL"), expected.blockNumbers[0]);
        IUniswapV3Pool livePool = IUniswapV3Pool(json.readAddress(".source.poolAddress"));
        ForkParityPositionManagerMock positionManager = new ForkParityPositionManagerMock();
        ForkParityRangeManagerMock rangeManager = new ForkParityRangeManagerMock(
            address(this),
            livePool,
            json.readAddress(".source.token0"),
            positionManager,
            uint8(json.readUint(".strategyConfig.token0Decimals")),
            uint8(json.readUint(".strategyConfig.token1Decimals"))
        );
        ForkParityTreasuryMock treasury = new ForkParityTreasuryMock();
        RangeStrategyEngine engine = new RangeStrategyEngine(
            address(rangeManager),
            address(0),
            address(treasury),
            profile,
            _readConfig(json)
        );
        address[] memory persistent = new address[](4);
        persistent[0] = address(positionManager);
        persistent[1] = address(rangeManager);
        persistent[2] = address(treasury);
        persistent[3] = address(engine);
        vm.makePersistent(persistent);

        uint256 totalCheckpointGas;
        bool positionExists;
        for (uint256 index; index < cases; ++index) {
            vm.rollFork(forkId, expected.blockNumbers[index]);
            vm.warp(expected.timestamps[index]);
            (, int24 poolTick,,,,,) = livePool.slot0();
            assertEq(poolTick, expected.spotTicks[index], "source spot tick");
            rangeManager.setObservation(
                uint128(vm.parseUint(expected.price0[index])),
                uint128(vm.parseUint(expected.price1[index])),
                int24(expected.spotTicks[index])
            );

            uint256 gasBefore = gasleft();
            IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
            totalCheckpointGas += gasBefore - gasleft();
            IRangeStrategyEngine.Telemetry memory telemetry = engine.currentTelemetry();
            _assertDecision(decision, expected, index);
            _assertTelemetry(telemetry, expected, index);

            if (
                (!positionExists && decision.reason == IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED)
                    || decision.action == IRangeStrategyEngine.Action.RANGE_REBALANCE
                    || decision.action == IRangeStrategyEngine.Action.RANGE_AND_HEDGE
            ) {
                positionExists = true;
                rangeManager.setPosition(true, decision.targetTickLower, decision.targetTickUpper, SAMPLE_LIQUIDITY);
            }
            if (
                decision.action == IRangeStrategyEngine.Action.RANGE_REBALANCE
                    || decision.action == IRangeStrategyEngine.Action.RANGE_AND_HEDGE
            ) rangeManager.setLastRebalanceTime(uint64(block.timestamp));
        }

        assertEq(treasury.payments(), cases, "one checkpoint bounty attempt per case");
        emit log_named_uint("Historical fork parity cases", cases);
        emit log_named_uint("Average checkpoint gas", totalCheckpointGas / cases);
        emit log_named_uint("Maximum configured checkpoint gas", 2_000_000);
        assertLt(totalCheckpointGas / cases, 2_000_000, "checkpoint gas sanity bound");
    }

    function _readExpected(string memory json) private pure returns (ExpectedArrays memory value) {
        value.actions = json.readUintArray(".arrays.actions");
        value.admissibleCandidateCounts = json.readUintArray(".arrays.admissibleCandidateCounts");
        value.analyticalAnchorTicks = json.readIntArray(".arrays.analyticalAnchorTicks");
        value.blockNumbers = json.readUintArray(".arrays.blockNumbers");
        value.candidateCounts = json.readUintArray(".arrays.candidateCounts");
        value.currentScores = json.readIntArray(".arrays.currentScores");
        value.expectedFees = json.readIntArray(".arrays.expectedFees");
        value.edges = json.readUintArray(".arrays.edges");
        value.fastVolatilityTicks = json.readUintArray(".arrays.fastVolatilityTicks");
        value.forecastFeeRates = json.readUintArray(".arrays.forecastFeeRates");
        value.forecastTrendTicks = json.readIntArray(".arrays.forecastTrendTicks");
        value.forecastVolatilityTicks = json.readUintArray(".arrays.forecastVolatilityTicks");
        value.learningUpdated = json.readBoolArray(".arrays.learningUpdated");
        value.price0 = json.readStringArray(".arrays.price0");
        value.price1 = json.readStringArray(".arrays.price1");
        value.reasons = json.readUintArray(".arrays.reasons");
        value.riskPenalties = json.readIntArray(".arrays.riskPenalties");
        value.slowVolatilityTicks = json.readUintArray(".arrays.slowVolatilityTicks");
        value.spotTicks = json.readIntArray(".arrays.spotTicks");
        value.strategicTicks = json.readIntArray(".arrays.strategicTicks");
        value.tacticalTicks = json.readIntArray(".arrays.tacticalTicks");
        value.targetScores = json.readIntArray(".arrays.targetScores");
        value.targetTickLower = json.readIntArray(".arrays.targetTickLower");
        value.targetTickUpper = json.readIntArray(".arrays.targetTickUpper");
        value.thresholds = json.readUintArray(".arrays.thresholds");
        value.timestamps = json.readUintArray(".arrays.timestamps");
        value.transitionCosts = json.readIntArray(".arrays.transitionCosts");
        value.uncertainties = json.readUintArray(".arrays.uncertainties");
    }

    function _readConfig(string memory json) private pure returns (RangeStrategyEngine.InitialConfig memory cfg) {
        cfg = RangeStrategyEngine.InitialConfig({
            epochSeconds: uint32(json.readUint(".strategyConfig.epochSeconds")),
            tacticalHorizonSeconds: uint32(json.readUint(".strategyConfig.tacticalHorizonSeconds")),
            strategicHorizonSeconds: uint32(json.readUint(".strategyConfig.strategicHorizonSeconds")),
            decisionValiditySeconds: uint32(json.readUint(".strategyConfig.decisionValiditySeconds")),
            rebalanceCooldownSeconds: uint32(json.readUint(".strategyConfig.rebalanceCooldownSeconds")),
            maxOutOfRangeSeconds: uint32(json.readUint(".strategyConfig.maxOutOfRangeSeconds")),
            fallbackRangeUpTicks: uint16(json.readUint(".strategyConfig.fallbackRangeUpTicks")),
            fallbackRangeDownTicks: uint16(json.readUint(".strategyConfig.fallbackRangeDownTicks")),
            minHalfRangeTicks: uint16(json.readUint(".strategyConfig.minHalfRangeTicks")),
            maxHalfRangeTicks: uint16(json.readUint(".strategyConfig.maxHalfRangeTicks")),
            maxSkewBps: uint16(json.readUint(".strategyConfig.maxSkewBps")),
            minEdgeBps: uint16(json.readUint(".strategyConfig.minEdgeBps")),
            tailRiskBps: uint16(json.readUint(".strategyConfig.tailRiskBps")),
            learningInfluenceBps: uint16(json.readUint(".strategyConfig.learningInfluenceBps")),
            maxLearningInfluenceBps: uint16(json.readUint(".strategyConfig.maxLearningInfluenceBps")),
            maxCenterMoveBps: uint16(json.readUint(".strategyConfig.maxCenterMoveBps")),
            maxWidthChangeBps: uint16(json.readUint(".strategyConfig.maxWidthChangeBps")),
            transitionCostBps: uint16(json.readUint(".strategyConfig.transitionCostBps")),
            dnMinStressHfBps: 0
        });
    }

    function _assertDecision(IRangeStrategyEngine.Decision memory decision, ExpectedArrays memory expected, uint256 i)
        private
        pure
    {
        assertEq(uint256(uint8(decision.action)), expected.actions[i], "action");
        assertEq(uint256(uint8(decision.reason)), expected.reasons[i], "reason");
        assertEq(decision.currentTick, expected.spotTicks[i], "current tick");
        assertEq(decision.targetTickLower, expected.targetTickLower[i], "target lower");
        assertEq(decision.targetTickUpper, expected.targetTickUpper[i], "target upper");
        assertEq(decision.currentScoreBps, expected.currentScores[i], "current score");
        assertEq(decision.targetScoreBps, expected.targetScores[i], "target score");
        assertEq(decision.edgeBps, expected.edges[i], "edge");
        assertEq(decision.thresholdBps, expected.thresholds[i], "threshold");
        assertEq(decision.uncertaintyBps, expected.uncertainties[i], "decision uncertainty");
        assertTrue(decision.dataFresh, "historical checkpoint must be fresh");
    }

    function _assertTelemetry(
        IRangeStrategyEngine.Telemetry memory telemetry,
        ExpectedArrays memory expected,
        uint256 i
    ) private pure {
        assertEq(telemetry.spotTick, expected.spotTicks[i], "telemetry spot");
        assertEq(telemetry.tacticalTwapTick, expected.tacticalTicks[i], "tactical TWAP");
        assertEq(telemetry.strategicTwapTick, expected.strategicTicks[i], "strategic TWAP");
        assertEq(telemetry.analyticalAnchorTick, expected.analyticalAnchorTicks[i], "analytical anchor");
        assertEq(telemetry.fastVolatilityTicks, expected.fastVolatilityTicks[i], "fast volatility");
        assertEq(telemetry.slowVolatilityTicks, expected.slowVolatilityTicks[i], "slow volatility");
        assertEq(telemetry.forecastFeeRateBps, expected.forecastFeeRates[i], "fee forecast");
        assertEq(telemetry.uncertaintyBps, expected.uncertainties[i], "telemetry uncertainty");
        assertEq(telemetry.candidateCount, expected.candidateCounts[i], "candidate count");
        assertEq(
            telemetry.admissibleCandidateCount, expected.admissibleCandidateCounts[i], "admissible candidate count"
        );
        assertEq(telemetry.expectedFeesBps, expected.expectedFees[i], "expected fees");
        assertEq(telemetry.transitionCostBps, expected.transitionCosts[i], "transition cost");
        assertEq(telemetry.riskPenaltyBps, expected.riskPenalties[i], "risk penalty");
        assertEq(telemetry.learningUpdated, expected.learningUpdated[i], "learning update");
    }

    function _assertArrayLengths(ExpectedArrays memory value, uint256 cases) private pure {
        assertEq(value.actions.length, cases);
        assertEq(value.admissibleCandidateCounts.length, cases);
        assertEq(value.analyticalAnchorTicks.length, cases);
        assertEq(value.candidateCounts.length, cases);
        assertEq(value.currentScores.length, cases);
        assertEq(value.expectedFees.length, cases);
        assertEq(value.edges.length, cases);
        assertEq(value.fastVolatilityTicks.length, cases);
        assertEq(value.forecastFeeRates.length, cases);
        assertEq(value.forecastTrendTicks.length, cases);
        assertEq(value.forecastVolatilityTicks.length, cases);
        assertEq(value.learningUpdated.length, cases);
        assertEq(value.price0.length, cases);
        assertEq(value.price1.length, cases);
        assertEq(value.reasons.length, cases);
        assertEq(value.riskPenalties.length, cases);
        assertEq(value.slowVolatilityTicks.length, cases);
        assertEq(value.spotTicks.length, cases);
        assertEq(value.strategicTicks.length, cases);
        assertEq(value.tacticalTicks.length, cases);
        assertEq(value.targetScores.length, cases);
        assertEq(value.targetTickLower.length, cases);
        assertEq(value.targetTickUpper.length, cases);
        assertEq(value.thresholds.length, cases);
        assertEq(value.timestamps.length, cases);
        assertEq(value.transitionCosts.length, cases);
        assertEq(value.uncertainties.length, cases);
    }
}

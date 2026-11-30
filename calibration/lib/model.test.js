'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');
const {
    alignedCandidateRange,
    buildDecision,
    combineStrategyForecasts,
    dnCapitalAllocationForEquity,
    dnCandidatePenalty,
    dnCandidateTargetShort,
    dnProjectedHedgeState,
    evaluateCandidate,
    evaluateStrategyScenarios,
    exitConfirmationDepth,
    exitConfirmed,
    getSqrtRatioAtTick,
    hedgeControl,
    makeEngineState,
    nextRangeExitSignalSince,
    rangeSkewWithinBounds,
    strategyAmountsAtTick,
    strategySkewFactors,
    updateTrendExpertWeights,
    updateUnsignedExpertWeights,
} = require('./model');
const {
    assertStrategyConfigDeployable,
    strategyConfigValidationErrors,
} = require('./strategy-config-validation');

function deployableStrategyConfig(profile = 'EXPOSED') {
    return {
        profile,
        epochSeconds: 900,
        tacticalHorizonSeconds: 900,
        strategicHorizonSeconds: 3600,
        decisionValiditySeconds: 900,
        rebalanceCooldownSeconds: 3600,
        maxOutOfRangeSeconds: 3600,
        fallbackRangeUpTicks: 800,
        fallbackRangeDownTicks: 800,
        minHalfRangeTicks: 800,
        maxHalfRangeTicks: 1000,
        maxSkewBps: 5000,
        minEdgeBps: 300,
        tailRiskBps: 2500,
        learningInfluenceBps: 2000,
        maxLearningInfluenceBps: 2500,
        maxCenterMoveBps: 7500,
        maxWidthChangeBps: 7500,
        transitionCostBps: 30,
        dnMinStressHfBps: profile === 'DELTA_NEUTRAL' ? 12_500 : 0,
        dnHedgeOnlyMinEdgeBps: profile === 'DELTA_NEUTRAL' ? 1250 : 0,
        dnMinHedgeDeltaBps: profile === 'DELTA_NEUTRAL' ? 500 : 0,
        tickSpacing: 10,
    };
}

test('research rejects a fallback width that the Solidity constructor rejects', () => {
    const valid = deployableStrategyConfig('DELTA_NEUTRAL');
    assert.deepEqual(strategyConfigValidationErrors(valid), []);
    assert.equal(assertStrategyConfigDeployable(valid), valid);

    const invalid = { ...valid, fallbackRangeUpTicks: 750, fallbackRangeDownTicks: 750 };
    assert.throws(
        () => assertStrategyConfigDeployable(invalid),
        /fallbackRangeUpTicks must stay between minHalfRangeTicks and maxHalfRangeTicks/,
    );
});

test('research rejects range bounds with no deployable aligned half-width', () => {
    const invalid = {
        ...deployableStrategyConfig(),
        tickSpacing: 60,
        minHalfRangeTicks: 301,
        maxHalfRangeTicks: 359,
        fallbackRangeUpTicks: 330,
        fallbackRangeDownTicks: 330,
    };
    assert.throws(
        () => assertStrategyConfigDeployable(invalid),
        /range bounds contain no tick-spacing-aligned half-width/,
    );
});

test('candidate alignment cannot exceed the configured maximum half-width', () => {
    const config = {
        ...strategyConfig(),
        minHalfRangeTicks: 300,
        maxHalfRangeTicks: 500,
        tickSpacing: 60,
    };
    const range = alignedCandidateRange(-191_597, 500, config);
    assert.equal(Math.abs(range.lower % config.tickSpacing), 0);
    assert.equal(Math.abs(range.upper % config.tickSpacing), 0);
    assert.equal((range.upper - range.lower) / 2, 480);
});

function strategyConfig(profile = 'EXPOSED') {
    return {
        profile,
        fallbackRangeUpTicks: 600,
        fallbackRangeDownTicks: 600,
        minHalfRangeTicks: 300,
        maxHalfRangeTicks: 2400,
        maxSkewBps: 3000,
        minEdgeBps: 100,
        tailRiskBps: 1000,
        learningInfluenceBps: 1000,
        maxCenterMoveBps: 10_000,
        maxWidthChangeBps: 10_000,
        transitionCostBps: 25,
        tickSpacing: 60,
        tacticalHorizonSeconds: 900,
        strategicHorizonSeconds: 3600,
        rebalanceCooldownSeconds: 1800,
        maxOutOfRangeSeconds: 3600,
        dnMinStressHfBps: profile === 'DELTA_NEUTRAL' ? 12_000 : 0,
    };
}

function hedgeControlFixture(effectiveBps = 7800) {
    const config = {
        ...strategyConfig('DELTA_NEUTRAL'),
        dnHedgeOnlyMinEdgeBps: 1000,
        dnMinHedgeDeltaBps: 100,
        token0Decimals: 0,
        token1Decimals: 0,
    };
    const state = makeEngineState(config);
    const position = { lower: -600, upper: 600, liquidity: 1_000_000_000_000n };
    const amounts = strategyAmountsAtTick(position.lower, position.upper, 0, position.liquidity);
    const target = amounts.amount0;
    const effectiveShort = (target * BigInt(effectiveBps)) / 10_000n;
    const dn = {
        configured: true,
        collateralBase: (target * 10n).toString(),
        debtBase: effectiveShort.toString(),
        availableBorrowsBase: (target * 10n).toString(),
        idleStableBase: '0',
        effectiveShortToken0: effectiveShort.toString(),
        hedgeTargetBps: 10_000,
        price0: '1',
        price1: '1',
        token0Decimals: 0,
        token1Decimals: 0,
        liquidationThresholdBps: 8000,
        variableBorrowRateRay: '30000000000000000000000000',
        adjustThresholdBps: 2000,
        criticalHedgeBps: 2500,
        cooldownSeconds: 14_400,
        lastAdjustmentAt: 0,
        hfRepairTriggerBps: 14_000,
        healthFactorBps: 30_000,
        reserveHfTargetBps: 15_000,
        operationalHfTargetBps: 25_000,
        borrowLtvBps: 7500,
        swapSlippageBps: 100,
    };
    return { state, position, dn, target };
}

test('DN candidate parity rejects an unfundable projection even below the adjustment threshold', () => {
    const { state, position, dn } = hedgeControlFixture(9900);
    const unfundable = { ...dn, availableBorrowsBase: '0' };
    const projectedTarget = dnCandidateTargetShort(position, position, 0, unfundable);
    assert.equal(dnProjectedHedgeState(state, projectedTarget, unfundable).admissible, false);
    const candidate = dnCandidatePenalty(state, position, position, 0, unfundable);
    assert.ok(candidate.hedgeDriftBps < dn.adjustThresholdBps);
    assert.equal(candidate.admissible, false);
    assert.equal(dnCandidatePenalty(state, position, position, 0, dn).admissible, true);
});

test('DN mirror continues recorded inventory below ordinary gates without borrowing on the final chunk', () => {
    const { state, position, dn, target } = hedgeControlFixture(9400);
    Object.assign(dn, { debtToken0: target * 9500n / 10000n, inventoryNormalizationPending: true,
        maxInventorySwapToken0: target, lastAdjustmentAt: 100_000 });
    const control = hedgeControl(state, position, 0, dn, 100_000);
    assert.equal(control.eligible, true);
    assert.equal(control.direction, 1);
    assert.equal(control.normalConfirmed, false);
    assert.equal(dnProjectedHedgeState(state, target, dn, true).projectedDebtBase, BigInt(dn.debtBase));
    assert.ok(dnProjectedHedgeState(state, target, dn, false).projectedDebtBase > BigInt(dn.debtBase),
        'range settlement still projects full alignment');
    assert.equal(hedgeControl(state, position, 0, { ...dn, inventoryNormalizationPending: false }, 100_000).eligible, false);
    assert.equal(hedgeControl(state, position, 0, { ...dn, debtToken0: dn.effectiveShortToken0 }, 100_000).eligible, false);
});

test('DN mirror rejects a recorded inventory swap whose oracle output rounds to zero', () => {
    const { state, position, dn, target } = hedgeControlFixture(10000);
    Object.assign(dn, { debtToken0: target, effectiveShortToken0: target - 1n,
        inventoryNormalizationPending: true, maxInventorySwapToken0: target });
    assert.equal(hedgeControl(state, position, 0, dn, 100_000).eligible, false);
});

test('DN recovery projects released inventory once and rejects unfundable ranges', () => {
    const { state, dn } = hedgeControlFixture();
    Object.assign(dn, {
        collateralBase: 3743328026000n, debtBase: 1458825042481n,
        availableBorrowsBase: 1348670977018n, idleStableBase: 15480339000n,
        price0: 368156089026n, price1: 100000000n, token0Decimals: 18, token1Decimals: 6,
        liquidationThresholdBps: 7800, operationalHfTargetBps: 20000,
        effectiveShortToken0: 1962517763433465097n, countedIdleRmToken0: 2000000000000000000n,
        idleRmValueBase: 5605365727884n,
    });
    state.config.tailRiskBps = 2500;
    state.config.dnMinStressHfBps = 12500;
    const unsafe = { lower: -194550, upper: -193790 };
    const feasible = { lower: -194830, upper: -193830 };
    assert.equal(dnCandidatePenalty(state, null, unsafe, -194200, dn).admissible, false);
    assert.equal(dnCandidatePenalty(state, null, feasible, -194200, dn).admissible, true);
    assert.ok(dnCandidateTargetShort(null, feasible, -194200, dn) > 0n);
    assert.equal(dnCandidatePenalty(state, null, feasible, -194200, { ...dn, countedIdleRmToken0: 0n }).admissible, false);
    assert.equal(dnCandidatePenalty(state, null, feasible, -194200, { ...dn, availableBorrowsBase: 0n, idleStableBase: 0n }).admissible, false);
    assert.equal(dnCandidatePenalty(state, null, feasible, -194200, { ...dn, idleRmValueBase: 0n }).admissible, false);
});

test('DN bootstrap remains available despite unsolicited tokens before the first deposit', () => {
    const { state, dn } = hedgeControlFixture();
    const bootstrap = { ...dn, collateralBase: 0n, debtBase: 0n, effectiveShortToken0: -10n, idleRmValueBase: 10n };
    assert.equal(dnCandidatePenalty(state, null, { lower: -600, upper: 600 }, 0, bootstrap).admissible, true);
});

test('DN ordinary hedge drift requires two same-direction checkpoints and resets below hysteresis', () => {
    const { state, position, dn, target } = hedgeControlFixture();
    const first = hedgeControl(state, position, 0, dn, 100_000);
    assert.equal(first.driftBps, 2200);
    assert.equal(first.critical, false);
    assert.equal(first.normalConfirmed, false);
    assert.equal(first.eligible, false);

    state.hedgeSignalSince = first.signalSince;
    state.hedgeSignalDirection = first.direction;
    const confirmed = hedgeControl(state, position, 0, dn, 100_900);
    assert.equal(confirmed.normalConfirmed, true);
    assert.equal(confirmed.eligible, true);

    const withinHysteresis = {
        ...dn,
        effectiveShortToken0: ((target * 8300n) / 10_000n).toString(),
    };
    const held = hedgeControl(state, position, 0, withinHysteresis, 101_000);
    assert.equal(held.signalSince, first.signalSince);
    assert.equal(held.eligible, false);

    const belowReset = {
        ...dn,
        effectiveShortToken0: ((target * 8600n) / 10_000n).toString(),
    };
    const reset = hedgeControl(state, position, 0, belowReset, 101_100);
    assert.equal(reset.signalSince, 0);
    assert.equal(reset.direction, 0);
});

test('DN zero-target inventory recovery finishes a small remainder without pending deposits', () => {
    const { state, position, dn, target } = hedgeControlFixture(10000);
    state.config.dnMinHedgeDeltaBps = 650;
    Object.assign(dn, { debtToken0: target, effectiveShortToken0: -10000n,
        maxInventorySwapToken0: 10000n, depositPending: false, countedIdleRmToken0: 0n });
    const liveTick = position.upper + 10;
    const sale = hedgeControl(state, position, liveTick, dn, 100_000);
    assert.equal(sale.exposureBps, 0);
    assert.equal(sale.eligible, true, 'safe inventory remainder is not trapped by the economic floor');
    assert.equal(sale.direction, 1);
    const repayment = hedgeControl(state, position, liveTick, { ...dn, effectiveShortToken0: 0n }, 100_000);
    assert.equal(repayment.eligible, true);
    assert.equal(repayment.direction, 3, 'matching HM inventory and debt can shrink together');
    assert.equal(hedgeControl(state, position, liveTick, { ...dn, maxInventorySwapToken0: 0n }, 100_000).eligible, false);
    assert.equal(hedgeControl(state, position, liveTick, { ...dn, collateralBase: 0n }, 100_000).eligible, false);
    assert.equal(hedgeControl(state, position, liveTick,
        { ...dn, effectiveShortToken0: 0n, countedIdleRmToken0: target }, 100_000).eligible, false,
    'RM funds earmarked for the NFT are not projected as HM debt repayment');
});

test('DN direction reversal re-arms confirmation while critical drift bypasses cooldown', () => {
    const { state, position, dn, target } = hedgeControlFixture();
    const first = hedgeControl(state, position, 0, dn, 100_000);
    state.hedgeSignalSince = first.signalSince;
    state.hedgeSignalDirection = first.direction;

    const reversedDn = {
        ...dn,
        effectiveShortToken0: ((target * 12_200n) / 10_000n).toString(),
    };
    const reversed = hedgeControl(state, position, 0, reversedDn, 100_900);
    assert.notEqual(reversed.direction, first.direction);
    assert.equal(reversed.signalSince, 100_900);
    assert.equal(reversed.eligible, false);

    const criticalDn = {
        ...dn,
        effectiveShortToken0: ((target * 7500n) / 10_000n).toString(),
        lastAdjustmentAt: 100_899,
    };
    const critical = hedgeControl(state, position, 0, criticalDn, 100_900);
    assert.equal(critical.critical, true);
    assert.equal(critical.cooldownElapsed, false);
    assert.equal(critical.eligible, true);
});

test('TickMath mirror retains canonical boundary and representative values', () => {
    assert.equal(getSqrtRatioAtTick(0), 79228162514264337593543950336n);
    assert.equal(getSqrtRatioAtTick(-1), 79224201403219477170569942574n);
    assert.equal(getSqrtRatioAtTick(1), 79232123823359799118286999568n);
});

test('candidate skew grids match the deployed Exposed and Delta Neutral engines', () => {
    assert.deepEqual(strategySkewFactors('EXPOSED'), [-5000, 0, 5000]);
    assert.deepEqual(strategySkewFactors('STABLE'), [-5000, 0, 5000]);
    assert.deepEqual(
        strategySkewFactors('DELTA_NEUTRAL'),
        [-10_000, -5000, 0, 5000, 10_000],
    );
});

test('new ranges cannot hide a near-edge live price behind a wide total width', () => {
    const state = makeEngineState({
        ...strategyConfig('EXPOSED'),
        maxSkewBps: 3000,
        tickSpacing: 10,
    });

    assert.equal(rangeSkewWithinBounds(state, { lower: -1800, upper: 1800 }, 500), true);
    assert.equal(rangeSkewWithinBounds(state, { lower: -1800, upper: 1800 }, 1750), false);

    state.market = {
        forecastTrendTicks: 0,
        forecastVolatilityTicks: 100,
        forecastFeeRateBps: 100,
        uncertaintyBps: 0,
    };
    const candidate = evaluateCandidate(
        state,
        { lower: -2000, upper: 2000, liquidity: 1_000_000_000_000n },
        { lower: -1800, upper: 1800 },
        1750,
        { anchor: 0, width: 1800 },
        null,
        false,
    );
    assert.equal(candidate.admissible, false);
});

test('RANGE_STRATEGY_MIRROR_VECTOR_V1 matches the Solidity fixed-point vectors', () => {
    assert.deepEqual(
        evaluateStrategyScenarios({
            lower: -600,
            upper: 600,
            liveTick: 0,
            trendTicks: 40,
            volatilityTicks: 80,
            forecastFeeRateBps: 120,
            analyticalWidthTicks: 600,
            tailRiskBps: 1000,
        }),
        { scoreBps: 116, expectedFeesBps: 120, riskPenaltyBps: 3 },
    );
    assert.deepEqual(
        updateTrendExpertWeights([2500, 2500, 2500, 2500], [100, -50, 20, 0], 80),
        [2634, 2433, 2499, 2434],
    );
    assert.deepEqual(
        updateUnsignedExpertWeights([3334, 3333, 3333], [100, 200, 300], 180, 25),
        [3320, 3435, 3245],
    );
    assert.deepEqual(
        combineStrategyForecasts(
            { trend: [100, -50, 20, 0], volatility: [100, 200, 300], fees: [30, 60, 90] },
            { trend: [2700, 2300, 2600, 2400], volatility: [3500, 3000, 3500], fees: [3000, 4000, 3000] },
            2500,
        ),
        { trend: 18, volatility: 199, fees: 59, uncertainty: 126 },
    );
    assert.deepEqual(
        strategyAmountsAtTick(-600, 600, 0, 1_000_000_000_000n),
        { amount0: 29_553_010_879n, amount1: 29_553_010_879n },
    );
});

test('current out-of-range NFT keeps the same negative score semantics as Solidity', () => {
    const state = makeEngineState(strategyConfig());
    state.market = {
        forecastVolatilityTicks: 80,
        uncertaintyBps: 100,
        forecastFeeRateBps: 120,
        forecastTrendTicks: 40,
    };
    const decision = buildDecision(
        state,
        { spotTick: 600, timestamp: 100_000 },
        { lower: -600, upper: -300, liquidity: 1_000_000_000_000n },
    );

    assert.equal(decision.reason, 'OUT_OF_RANGE_DEEP');
    assert.ok(decision.currentScoreBps < 0);
});

test('shallow exits require TWAP, persistence or material depth confirmation', () => {
    const config = {
        ...strategyConfig(),
        epochSeconds: 900,
        exitConfirmationDepthBps: 1000,
    };
    const state = makeEngineState(config);
    const position = { lower: -600, upper: 600, liquidity: 1_000_000_000_000n };
    state.outOfRangeSince = 100_000;

    assert.equal(exitConfirmationDepth(config, 600), 120, 'two tick spacings dominate the 10% rule');
    assert.equal(exitConfirmed(
        state,
        { spotTick: 610, tacticalTwapTick: 0, timestamp: 100_000 },
        position,
        false,
        10,
        600,
    ), false);
    assert.equal(exitConfirmed(
        state,
        { spotTick: 610, tacticalTwapTick: 610, timestamp: 100_000 },
        position,
        false,
        10,
        600,
    ), true);
    assert.equal(exitConfirmed(
        state,
        { spotTick: 610, tacticalTwapTick: 0, timestamp: 100_900 },
        position,
        false,
        10,
        600,
    ), true);
    assert.equal(exitConfirmed(
        state,
        { spotTick: 730, tacticalTwapTick: 0, timestamp: 100_000 },
        position,
        false,
        130,
        600,
    ), true);
});

test('exit hysteresis resets only after spot and tactical TWAP return inside the reset band', () => {
    const state = makeEngineState({
        ...strategyConfig(),
        exitConfirmationDepthBps: 1000,
    });
    const position = { lower: -600, upper: 600, liquidity: 1_000_000_000_000n };
    state.outOfRangeSince = 100_000;

    assert.equal(nextRangeExitSignalSince(
        state,
        { spotTick: 590, tacticalTwapTick: 590, timestamp: 100_900 },
        position,
    ), 100_000);
    assert.equal(nextRangeExitSignalSince(
        state,
        { spotTick: 0, tacticalTwapTick: 0, timestamp: 101_800 },
        position,
    ), 0);
});

test('DN persistent out-of-range state bypasses range cooldown after its configured delay', () => {
    const state = makeEngineState({
        ...strategyConfig('DELTA_NEUTRAL'),
        rebalanceCooldownSeconds: 14_400,
        maxOutOfRangeSeconds: 900,
        dnHedgeOnlyMinEdgeBps: 1000,
        dnMinHedgeDeltaBps: 100,
        token0Decimals: 0,
        token1Decimals: 0,
    });
    state.market = {
        forecastVolatilityTicks: 80,
        uncertaintyBps: 100,
        forecastFeeRateBps: 120,
        forecastTrendTicks: 0,
    };
    state.lastRebalanceTime = 99_900;
    state.outOfRangeSince = 99_000;

    const decision = buildDecision(
        state,
        {
            spotTick: 0,
            timestamp: 100_000,
            dn: {
                configured: true,
                collateralBase: '1000000000000000000',
                debtBase: '1',
                availableBorrowsBase: '1000000000000000000',
                idleStableBase: '0',
                effectiveShortToken0: '1',
                hedgeTargetBps: 10_000,
                price0: '1',
                price1: '1',
                token0Decimals: 0,
                token1Decimals: 0,
                liquidationThresholdBps: 8000,
                variableBorrowRateRay: '30000000000000000000000000',
                adjustThresholdBps: 300,
                criticalHedgeBps: 600,
                cooldownSeconds: 1200,
                lastAdjustmentAt: 99_999,
                hfRepairTriggerBps: 14_000,
                healthFactorBps: 20_000,
                reserveHfTargetBps: 15_000,
                operationalHfTargetBps: 25_000,
                borrowLtvBps: 7500,
                swapSlippageBps: 100,
            },
        },
        { lower: -600, upper: -100, liquidity: 1_000_000_000_000n },
    );

    assert.equal(decision.action, 'RANGE_AND_HEDGE');
    assert.equal(decision.reason, 'OUT_OF_RANGE_PERSISTENT');
});

test('Exposed decisions never require a Delta Neutral hedge context', () => {
    const state = makeEngineState(strategyConfig('EXPOSED'));
    state.market = {
        forecastVolatilityTicks: 80,
        uncertaintyBps: 100,
        forecastFeeRateBps: 120,
        forecastTrendTicks: 0,
    };

    assert.doesNotThrow(() => buildDecision(
        state,
        { spotTick: 0, timestamp: 100_000 },
        { lower: -600, upper: 600, liquidity: 1_000_000_000_000n },
    ));
});

test('DN mirror applies the Solidity conservative collateral withdrawal before stressed HF', () => {
    const state = makeEngineState(strategyConfig('DELTA_NEUTRAL'));
    const result = dnProjectedHedgeState(
        state,
        5000n,
        {
            configured: true,
            collateralBase: '12000',
            debtBase: '10000',
            availableBorrowsBase: '0',
            idleStableBase: '0',
            effectiveShortToken0: '10000',
            price0: '1',
            token0Decimals: 0,
            liquidationThresholdBps: 8000,
            reserveHfTargetBps: 15_000,
            operationalHfTargetBps: 25_000,
            borrowLtvBps: 7500,
            swapSlippageBps: 100,
        },
    );

    assert.equal(result.admissible, false);
    assert.equal(result.hedgeDriftBps, 10_000);
});

test('DN projection reuses idle stable reserve to restore Aave borrow capacity', () => {
    const state = makeEngineState(strategyConfig('DELTA_NEUTRAL'));
    const result = dnProjectedHedgeState(state, 150n, {
        configured: true,
        collateralBase: '250',
        debtBase: '100',
        availableBorrowsBase: '0',
        idleStableBase: '200',
        effectiveShortToken0: '100',
        price0: '1',
        token0Decimals: 0,
        liquidationThresholdBps: 8000,
        reserveHfTargetBps: 15_000,
        operationalHfTargetBps: 25_000,
        borrowLtvBps: 7500,
        swapSlippageBps: 100,
    });

    assert.equal(result.admissible, true);
    assert.equal(result.projectedDebtBase, 150n);
    assert.equal(result.projectedCollateralBase, 469n);
});

test('DN projection rejects an under-hedge when supplied reserve still cannot fund the borrow', () => {
    const state = makeEngineState(strategyConfig('DELTA_NEUTRAL'));
    const result = dnProjectedHedgeState(state, 200n, {
        configured: true,
        collateralBase: '200',
        debtBase: '100',
        availableBorrowsBase: '0',
        idleStableBase: '10',
        effectiveShortToken0: '100',
        price0: '1',
        token0Decimals: 0,
        liquidationThresholdBps: 8000,
        reserveHfTargetBps: 15_000,
        operationalHfTargetBps: 25_000,
        borrowLtvBps: 7500,
        swapSlippageBps: 100,
    });

    assert.equal(result.admissible, false);
    assert.equal(result.hedgeDriftBps, 5000);
});

test('DN range allocation preserves one net capital budget across LP and Aave', () => {
    const totalEquityBase = 100_000_000_000_000n;
    const allocation = dnCapitalAllocationForEquity(
        { lower: -600, upper: 600 },
        0,
        totalEquityBase,
        {
            configured: true,
            hedgeTargetBps: 10_000,
            liquidationThresholdBps: 7800,
            reserveHfTargetBps: 15_000,
            operationalHfBufferBps: 10_000,
            price0: '100000000',
            price1: '100000000',
            token0Decimals: 18,
            token1Decimals: 18,
        },
    );

    assert.equal(allocation.admissible, true);
    const reconstructed = allocation.targetLpBase
        + allocation.targetCollateralBase - allocation.targetShortBase;
    assert.ok(reconstructed <= totalEquityBase);
    assert.ok(totalEquityBase - reconstructed <= 2n);
    assert.ok(allocation.targetLpBase < totalEquityBase);
    assert.equal(allocation.token0ShareBps, 5000);
});

test('DN hedge-only adjustment remains eligible while the range rebalance cooldown is active', () => {
    const config = {
        ...strategyConfig('DELTA_NEUTRAL'),
        dnHedgeOnlyMinEdgeBps: 1000,
        dnMinHedgeDeltaBps: 100,
        token0Decimals: 0,
        token1Decimals: 0,
    };
    const state = makeEngineState(config);
    state.market = {
        forecastVolatilityTicks: 80,
        uncertaintyBps: 100,
        forecastFeeRateBps: 120,
        forecastTrendTicks: 400,
    };
    state.lastRebalanceTime = 99_500;
    const decision = buildDecision(
        state,
        {
            spotTick: 0,
            timestamp: 100_000,
            dn: {
                configured: true,
                collateralBase: '100000000000',
                debtBase: '25000000000',
                availableBorrowsBase: '100000000000',
                idleStableBase: '0',
                effectiveShortToken0: '25000000000',
                hedgeTargetBps: 10_000,
                price0: '1',
                price1: '1',
                token0Decimals: 0,
                token1Decimals: 0,
                liquidationThresholdBps: 8000,
                variableBorrowRateRay: '30000000000000000000000000',
                adjustThresholdBps: 100,
                criticalHedgeBps: 200,
                cooldownSeconds: 0,
                lastAdjustmentAt: 0,
                hfRepairTriggerBps: 14_000,
                healthFactorBps: 20_000,
                reserveHfTargetBps: 15_000,
                operationalHfTargetBps: 25_000,
                borrowLtvBps: 7500,
                swapSlippageBps: 100,
            },
        },
        { lower: -600, upper: 600, liquidity: 1_000_000_000_000n },
    );

    assert.equal(decision.action, 'HEDGE_ONLY');
    assert.equal(decision.reason, 'HEDGE_DRIFT');
});

test('DN infeasible direct hedge cannot chase the hedge with range changes during cooldown', () => {
    const config = {
        ...strategyConfig('DELTA_NEUTRAL'),
        rebalanceCooldownSeconds: 14_400,
        dnHedgeOnlyMinEdgeBps: 1000,
        dnMinHedgeDeltaBps: 100,
        token0Decimals: 18,
        token1Decimals: 18,
    };
    const state = makeEngineState(config);
    state.market = {
        forecastVolatilityTicks: 0,
        uncertaintyBps: 0,
        forecastFeeRateBps: 0,
        forecastTrendTicks: 0,
    };
    state.lastRebalanceTime = 999_999;
    const position = { lower: -600, upper: 600, liquidity: 1_000_000_000_000n };
    const targetShort = strategyAmountsAtTick(
        position.lower,
        position.upper,
        0,
        position.liquidity,
    ).amount0;
    const effectiveShort = (targetShort * 9000n) / 10_000n;
    const decision = buildDecision(
        state,
        {
            spotTick: 0,
            timestamp: 1_000_000,
            dn: {
                configured: true,
                collateralBase: '9387',
                debtBase: '5319',
                availableBorrowsBase: '0',
                idleStableBase: '0',
                effectiveShortToken0: effectiveShort.toString(),
                hedgeTargetBps: 10_000,
                price0: '200000000000',
                price1: '100000000',
                token0Decimals: 18,
                token1Decimals: 18,
                liquidationThresholdBps: 8500,
                variableBorrowRateRay: '30000000000000000000000000',
                adjustThresholdBps: 300,
                criticalHedgeBps: 600,
                cooldownSeconds: 1200,
                lastAdjustmentAt: 0,
                hfRepairTriggerBps: 14_000,
                healthFactorBps: 15_000,
                reserveHfTargetBps: 15_000,
                operationalHfTargetBps: 25_000,
                borrowLtvBps: 7500,
                swapSlippageBps: 100,
            },
        },
        position,
    );

    assert.equal(decision.action, 'NO_ACTION');
    assert.ok(['COOLDOWN_ACTIVE', 'AAVE_CONSTRAINT'].includes(decision.reason));

    const persistentDecision = buildDecision(
        state,
        {
            spotTick: 0,
            timestamp: 1_003_601,
            dn: {
                configured: true,
                collateralBase: '9387',
                debtBase: '5319',
                availableBorrowsBase: '0',
                idleStableBase: '0',
                effectiveShortToken0: effectiveShort.toString(),
                hedgeTargetBps: 10_000,
                price0: '200000000000',
                price1: '100000000',
                token0Decimals: 18,
                token1Decimals: 18,
                liquidationThresholdBps: 8500,
                variableBorrowRateRay: '30000000000000000000000000',
                adjustThresholdBps: 300,
                criticalHedgeBps: 600,
                cooldownSeconds: 1200,
                lastAdjustmentAt: 0,
                hfRepairTriggerBps: 14_000,
                healthFactorBps: 15_000,
                reserveHfTargetBps: 15_000,
                operationalHfTargetBps: 25_000,
                borrowLtvBps: 7500,
                swapSlippageBps: 100,
            },
        },
        position,
    );

    assert.equal(persistentDecision.action, 'RANGE_AND_HEDGE');
    assert.equal(persistentDecision.reason, 'HEDGE_DRIFT');
});

test('DN critical drift near a range edge uses a feasible hedge adjustment without moving the range', () => {
    const config = {
        ...strategyConfig('DELTA_NEUTRAL'),
        dnHedgeOnlyMinEdgeBps: 1000,
        dnMinHedgeDeltaBps: 100,
        token0Decimals: 0,
        token1Decimals: 0,
    };
    const state = makeEngineState(config);
    state.market = {
        forecastVolatilityTicks: 80,
        uncertaintyBps: 100,
        forecastFeeRateBps: 120,
        forecastTrendTicks: 400,
    };
    state.lastRebalanceTime = 99_500;
    const position = { lower: -60, upper: 600, liquidity: 1_000_000_000_000n };
    const targetShort = strategyAmountsAtTick(
        position.lower,
        position.upper,
        0,
        position.liquidity,
    ).amount0;
    const effectiveShort = (targetShort * 9000n) / 10_000n;
    const decision = buildDecision(
        state,
        {
            spotTick: 0,
            timestamp: 100_000,
            dn: {
                configured: true,
                collateralBase: (targetShort * 4n).toString(),
                debtBase: effectiveShort.toString(),
                availableBorrowsBase: (targetShort * 4n).toString(),
                idleStableBase: '0',
                effectiveShortToken0: effectiveShort.toString(),
                hedgeTargetBps: 10_000,
                price0: '1',
                price1: '1',
                token0Decimals: 0,
                token1Decimals: 0,
                liquidationThresholdBps: 8000,
                variableBorrowRateRay: '30000000000000000000000000',
                adjustThresholdBps: 300,
                criticalHedgeBps: 600,
                cooldownSeconds: 1200,
                lastAdjustmentAt: 99_999,
                hfRepairTriggerBps: 14_000,
                healthFactorBps: 20_000,
                reserveHfTargetBps: 15_000,
                operationalHfTargetBps: 25_000,
                borrowLtvBps: 7500,
                swapSlippageBps: 100,
            },
        },
        position,
    );

    assert.equal(decision.action, 'HEDGE_ONLY');
    assert.equal(decision.reason, 'HEDGE_DRIFT');
});

// Historical calibration remains unchanged unless a pending deposit is explicitly modeled.
test('DN queued-deposit maintenance bypasses only the economic gate and stops after alignment', () => {
    const { state, position, dn, target } = hedgeControlFixture(7500);
    state.config.dnMinHedgeDeltaBps = 2000;
    assert.equal(hedgeControl(state, position, 0, dn, 100_000).eligible, false);
    const pending = { ...dn, depositPending: true };
    assert.equal(hedgeControl(state, position, 0, pending, 100_000).eligible, true);
    assert.equal(hedgeControl(state, position, 0, { ...pending, effectiveShortToken0: target.toString() }, 100_000).eligible, false);
    assert.equal(hedgeControl(state, position, 0, { ...pending, collateralBase: '0', availableBorrowsBase: '0' }, 100_000).eligible, false);
});

test('DN negative inventory uses a bounded hedge without extra borrow headroom', () => {
    const { state, position, dn, target } = hedgeControlFixture();
    const inventory = {
        ...dn,
        debtBase: target.toString(),
        debtToken0: target.toString(),
        effectiveShortToken0: (-target).toString(),
        maxInventorySwapToken0: (target / 2n).toString(),
        availableBorrowsBase: '0',
    };
    const control = hedgeControl(state, position, 0, inventory, 100_000);
    assert.equal(control.direction, 1);
    assert.equal(control.driftBps, 20_000);
    assert.equal(control.adjustmentFeasible, true);
    assert.equal(control.eligible, true);
    assert.equal(hedgeControl(state, position, 0, { ...inventory, maxInventorySwapToken0: '0' }, 100_000).eligible, false);
    assert.equal(hedgeControl(state, position, 0, {
        ...inventory,
        collateralBase: '0',
        idleStableBase: '0',
        maxInventorySwapToken0: '1',
    }, 100_000).eligible, false, 'stressed HF protection stays mandatory for a capped leg');
});

test('DN inventory can repair a positive short when a borrow-only projection cannot', () => {
    const { state, position, dn, target } = hedgeControlFixture();
    const inventory = {
        ...dn,
        debtBase: target.toString(),
        debtToken0: target.toString(),
        effectiveShortToken0: (target / 2n).toString(),
        maxInventorySwapToken0: target.toString(),
        availableBorrowsBase: '0',
    };
    assert.equal(dnProjectedHedgeState(state, target, inventory).admissible, true,
        'range projection now accounts for the same inventory as hedge execution');
    assert.equal(dnProjectedHedgeState(state, target, { ...inventory, debtToken0: inventory.effectiveShortToken0 }).admissible, false,
        'without consumable inventory or borrow headroom the same target remains inadmissible');
    assert.equal(hedgeControl(state, position, 0, inventory, 100_000).eligible, true);
});

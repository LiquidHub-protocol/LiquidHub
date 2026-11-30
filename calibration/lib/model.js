'use strict';

const BPS = 10_000;
const MAX_UINT256 = (1n << 256n) - 1n;
const Q128 = 1n << 128n;
const SAMPLE_LIQUIDITY = 1_000_000_000_000n;
const MIN_TICK = -887272;
const MAX_TICK = 887272;
const DEFAULT_EXIT_CONFIRMATION_DEPTH_BPS = 1_000;
const EXIT_CONFIRMATION_MIN_SPACINGS = 2;

const ACTION = Object.freeze({
    NO_ACTION: 'NO_ACTION',
    CHECKPOINT_ONLY: 'CHECKPOINT_ONLY',
    RANGE_REBALANCE: 'RANGE_REBALANCE',
    HEDGE_ONLY: 'HEDGE_ONLY',
    RANGE_AND_HEDGE: 'RANGE_AND_HEDGE',
    HF_REPAIR: 'HF_REPAIR',
});

const REASON = Object.freeze({
    INITIAL_MINT_REQUIRED: 'INITIAL_MINT_REQUIRED',
    NO_ADMISSIBLE_CANDIDATE: 'NO_ADMISSIBLE_CANDIDATE',
    AAVE_CONSTRAINT: 'AAVE_CONSTRAINT',
    IN_RANGE_EDGE_LOW: 'IN_RANGE_EDGE_LOW',
    OUT_OF_RANGE_EVALUATING: 'OUT_OF_RANGE_EVALUATING',
    OUT_OF_RANGE_PERSISTENT: 'OUT_OF_RANGE_PERSISTENT',
    OUT_OF_RANGE_DEEP: 'OUT_OF_RANGE_DEEP',
    EDGE_SUFFICIENT: 'EDGE_SUFFICIENT',
    COOLDOWN_ACTIVE: 'COOLDOWN_ACTIVE',
    HEDGE_DRIFT: 'HEDGE_DRIFT',
    HEALTH_FACTOR_CRITICAL: 'HEALTH_FACTOR_CRITICAL',
    HEDGE_CONFIRMING: 'HEDGE_CONFIRMING',
    HEDGE_COALESCING: 'HEDGE_COALESCING',
    ORACLE_GUARD: 'ORACLE_GUARD',
});

function clamp(value, minimum, maximum) {
    return value < minimum ? minimum : value > maximum ? maximum : value;
}

function absDiff(a, b) {
    return a > b ? a - b : b - a;
}

function min(a, b) {
    return a < b ? a : b;
}

function max(a, b) {
    return a > b ? a : b;
}

function exitConfirmationDepth(config, halfWidth) {
    const depthBps = config.exitConfirmationDepthBps
        ?? DEFAULT_EXIT_CONFIRMATION_DEPTH_BPS;
    if (depthBps <= 0) return 0;
    return max(
        config.tickSpacing * EXIT_CONFIRMATION_MIN_SPACINGS,
        Math.trunc((halfWidth * depthBps) / BPS),
    );
}

function exitConfirmed(state, observation, position, inRange, outsideDepth, currentHalfWidth) {
    if (inRange) return true;
    const depthBps = state.config.exitConfirmationDepthBps
        ?? DEFAULT_EXIT_CONFIRMATION_DEPTH_BPS;
    if (depthBps <= 0) return true;
    const tacticalTwapTick = Number.isInteger(observation.tacticalTwapTick)
        ? observation.tacticalTwapTick
        : state.market.tacticalTwapTick;
    const twapOutsideSameSide = Number.isInteger(tacticalTwapTick) && (
        (observation.spotTick <= position.lower && tacticalTwapTick <= position.lower)
        || (observation.spotTick >= position.upper && tacticalTwapTick >= position.upper)
    );
    const persistedOneEpoch = state.outOfRangeSince > 0
        && Number.isInteger(state.config.epochSeconds)
        && observation.timestamp >= state.outOfRangeSince + state.config.epochSeconds;
    return twapOutsideSameSide || persistedOneEpoch
        || outsideDepth >= exitConfirmationDepth(state.config, currentHalfWidth);
}

function nextRangeExitSignalSince(state, observation, position) {
    if (!position) return 0;
    const inRange = observation.spotTick > position.lower && observation.spotTick < position.upper;
    if (!inRange) return state.outOfRangeSince === 0 ? observation.timestamp : state.outOfRangeSince;
    if (state.outOfRangeSince === 0) return 0;
    const depthBps = state.config.exitConfirmationDepthBps
        ?? DEFAULT_EXIT_CONFIRMATION_DEPTH_BPS;
    if (depthBps <= 0) return 0;
    const depth = state.config.tickSpacing;
    const resetLower = position.lower + depth;
    const resetUpper = position.upper - depth;
    const tacticalTwapTick = observation.tacticalTwapTick;
    const deeplyInside = resetLower < resetUpper
        && observation.spotTick > resetLower && observation.spotTick < resetUpper
        && tacticalTwapTick > resetLower && tacticalTwapTick < resetUpper;
    return deeplyInside ? 0 : state.outOfRangeSince;
}

function ceilDivBigInt(numerator, denominator) {
    return numerator === 0n ? 0n : ((numerator - 1n) / denominator) + 1n;
}

function floorToSpacing(tick, spacing) {
    const remainder = tick % spacing;
    if (remainder === 0) return tick;
    return tick < 0 ? tick - remainder - spacing : tick - remainder;
}

function ceilToSpacing(tick, spacing) {
    const remainder = tick % spacing;
    if (remainder === 0) return tick;
    return tick < 0 ? tick - remainder : tick - remainder + spacing;
}

function alignedRange(center, down, up, spacing) {
    let lower = floorToSpacing(clamp(center - down, MIN_TICK + 1, MAX_TICK - 1), spacing);
    let upper = ceilToSpacing(clamp(center + up, MIN_TICK + 1, MAX_TICK - 1), spacing);
    if (lower <= MIN_TICK) lower = ceilToSpacing(MIN_TICK + spacing, spacing);
    if (upper >= MAX_TICK) upper = floorToSpacing(MAX_TICK - spacing, spacing);
    return { lower, upper };
}

function alignedCandidateRange(center, requestedHalf, config) {
    const spacing = config.tickSpacing;
    let half = Math.floor(requestedHalf / spacing) * spacing;
    if (half < config.minHalfRangeTicks) half += spacing;
    const alignedCenter = floorToSpacing(center, spacing);
    return alignedRange(alignedCenter, half, half, spacing);
}

function getSqrtRatioAtTick(tick) {
    const absTick = Math.abs(tick);
    if (!Number.isInteger(tick) || absTick > 887272) throw new Error(`Invalid tick: ${tick}`);
    let ratio = 0x100000000000000000000000000000000n;
    if ((absTick & 0x1) !== 0) ratio = (ratio * 0xfffcb933bd6fad37aa2d162d1a594001n) >> 128n;
    if ((absTick & 0x2) !== 0) ratio = (ratio * 0xfff97272373d413259a46990580e213an) >> 128n;
    if ((absTick & 0x4) !== 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdccn) >> 128n;
    if ((absTick & 0x8) !== 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0n) >> 128n;
    if ((absTick & 0x10) !== 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644n) >> 128n;
    if ((absTick & 0x20) !== 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0n) >> 128n;
    if ((absTick & 0x40) !== 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861n) >> 128n;
    if ((absTick & 0x80) !== 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053n) >> 128n;
    if ((absTick & 0x100) !== 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4n) >> 128n;
    if ((absTick & 0x200) !== 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54n) >> 128n;
    if ((absTick & 0x400) !== 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3n) >> 128n;
    if ((absTick & 0x800) !== 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9n) >> 128n;
    if ((absTick & 0x1000) !== 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825n) >> 128n;
    if ((absTick & 0x2000) !== 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5n) >> 128n;
    if ((absTick & 0x4000) !== 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7n) >> 128n;
    if ((absTick & 0x8000) !== 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6n) >> 128n;
    if ((absTick & 0x10000) !== 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9n) >> 128n;
    if ((absTick & 0x20000) !== 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604n) >> 128n;
    if ((absTick & 0x40000) !== 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98n) >> 128n;
    if ((absTick & 0x80000) !== 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2n) >> 128n;
    if (tick > 0) ratio = ((1n << 256n) - 1n) / ratio;
    return (ratio >> 32n) + (ratio % (1n << 32n) === 0n ? 0n : 1n);
}

function getAmount0ForLiquidity(sqrtA, sqrtB, liquidity) {
    if (sqrtA > sqrtB) [sqrtA, sqrtB] = [sqrtB, sqrtA];
    return (((liquidity << 96n) * (sqrtB - sqrtA)) / sqrtB) / sqrtA;
}

function getAmount1ForLiquidity(sqrtA, sqrtB, liquidity) {
    if (sqrtA > sqrtB) [sqrtA, sqrtB] = [sqrtB, sqrtA];
    return (liquidity * (sqrtB - sqrtA)) >> 96n;
}

function strategyAmountsAtTick(lower, upper, tick, liquidity) {
    const sqrtP = getSqrtRatioAtTick(tick);
    const sqrtA = getSqrtRatioAtTick(lower);
    const sqrtB = getSqrtRatioAtTick(upper);
    if (sqrtP <= sqrtA) return { amount0: getAmount0ForLiquidity(sqrtA, sqrtB, liquidity), amount1: 0n };
    if (sqrtP >= sqrtB) return { amount0: 0n, amount1: getAmount1ForLiquidity(sqrtA, sqrtB, liquidity) };
    return {
        amount0: getAmount0ForLiquidity(sqrtP, sqrtB, liquidity),
        amount1: getAmount1ForLiquidity(sqrtA, sqrtP, liquidity),
    };
}

function quote0To1(tick, amount0) {
    if (amount0 === 0n) return 0n;
    const sqrt = getSqrtRatioAtTick(tick);
    const ratioX128 = (sqrt * sqrt) / (1n << 64n);
    return (ratioX128 * amount0) / Q128;
}

function positionValue1(position, tick) {
    const amounts = strategyAmountsAtTick(position.lower, position.upper, tick, position.liquidity);
    return amounts.amount1 + quote0To1(tick, amounts.amount0);
}

function liquidityForValue1(lower, upper, tick, value1) {
    const sample = strategyAmountsAtTick(lower, upper, tick, SAMPLE_LIQUIDITY);
    const sampleValue = sample.amount1 + quote0To1(tick, sample.amount0);
    if (sampleValue === 0n) return 0n;
    return (value1 * SAMPLE_LIQUIDITY) / sampleValue;
}

function strategyLvrBps(lower, upper, startTick, endTick) {
    const initial = strategyAmountsAtTick(lower, upper, startTick, SAMPLE_LIQUIDITY);
    const final = strategyAmountsAtTick(lower, upper, endTick, SAMPLE_LIQUIDITY);
    const holdValue = initial.amount1 + quote0To1(endTick, initial.amount0);
    const lpValue = final.amount1 + quote0To1(endTick, final.amount0);
    if (holdValue === 0n || holdValue <= lpValue) return 0;
    return Number(min(((holdValue - lpValue) * 10_000n) / holdValue, 5_000n));
}

function outsideDistance(tick, lower, upper) {
    if (tick <= lower) return lower - tick;
    if (tick >= upper) return tick - upper;
    return 0;
}

function evaluateStrategyScenarios(input) {
    const concentration = clamp(
        Math.trunc((input.analyticalWidthTicks * BPS) / max(Math.trunc((input.upper - input.lower) / 2), 1)),
        5_000,
        20_000,
    );
    const baseFee = Math.trunc((input.forecastFeeRateBps * concentration) / BPS);
    const volatility = max(input.volatilityTicks, 10);
    const trend = input.trendTicks;
    const moves = [trend, trend + volatility, trend - volatility, trend + 2 * volatility, trend - 2 * volatility, 0, 0];
    const weights = [2500, 1500, 1500, 1000, 1000, 1250, 1250];
    let weightedScore = 0n;
    let totalFees = 0n;
    let totalRisk = 0n;
    for (let i = 0; i < moves.length; i += 1) {
        const endTick = clamp(input.liveTick + moves[i], MIN_TICK + 1, MAX_TICK - 1);
        const pathTick = i === 5
            ? clamp(input.liveTick + volatility, MIN_TICK + 1, MAX_TICK - 1)
            : i === 6 ? clamp(input.liveTick - volatility, MIN_TICK + 1, MAX_TICK - 1) : endTick;
        const active = endTick > input.lower && endTick < input.upper && pathTick > input.lower && pathTick < input.upper;
        const fees = active ? baseFee : 0;
        const lvr = strategyLvrBps(input.lower, input.upper, input.liveTick, endTick);
        const exitPenalty = active ? 0 : 50 + Math.trunc(outsideDistance(endTick, input.lower, input.upper) / 10);
        const tailPenalty = i === 3 || i === 4 ? Math.trunc((lvr * input.tailRiskBps) / BPS) : 0;
        const risk = lvr + exitPenalty + tailPenalty;
        weightedScore += BigInt(fees - risk) * BigInt(weights[i]);
        totalFees += BigInt(fees * weights[i]);
        totalRisk += BigInt(risk * weights[i]);
    }
    return {
        scoreBps: Number(weightedScore / 10_000n),
        expectedFeesBps: Number(totalFees / 10_000n),
        riskPenaltyBps: Number(totalRisk / 10_000n),
    };
}

function updateTrendExpertWeights(weights, predictions, realized) {
    const scale = max(Math.abs(realized), 25);
    const next = predictions.map((prediction, index) => {
        const loss = min(Math.trunc((Math.abs(prediction - realized) * BPS) / scale), BPS);
        const factor = BPS - Math.trunc(loss / 10);
        let value = Math.trunc((weights[index] * factor) / BPS);
        value = Math.trunc((value * 9950 + 2500 * 50) / BPS);
        return max(value, 500);
    });
    const sum = next.reduce((acc, value) => acc + value, 0);
    const updated = [0, 0, 0, 0];
    let assigned = 0;
    for (let i = 0; i < 3; i += 1) {
        updated[i] = Math.trunc((next[i] * BPS) / sum);
        assigned += updated[i];
    }
    updated[3] = BPS - assigned;
    return updated;
}

function updateUnsignedExpertWeights(weights, predictions, realized, scaleFloor) {
    const scale = max(realized, scaleFloor);
    const next = predictions.map((prediction, index) => {
        const loss = min(Math.trunc((Math.abs(prediction - realized) * BPS) / scale), BPS);
        const factor = BPS - Math.trunc(loss / 10);
        let value = Math.trunc((weights[index] * factor) / BPS);
        value = Math.trunc((value * 9950 + 3333 * 50) / BPS);
        return max(value, 500);
    });
    const sum = next.reduce((acc, value) => acc + value, 0);
    const first = Math.trunc((next[0] * BPS) / sum);
    const second = Math.trunc((next[1] * BPS) / sum);
    return [first, second, BPS - first - second];
}

function combineStrategyForecasts(predictions, weights, learningInfluenceBps) {
    let trendTotal = 0n;
    let volatilityTotal = 0n;
    let feeTotal = 0n;
    const uniform = [3334, 3333, 3333];
    for (let i = 0; i < 4; i += 1) {
        const weight = Math.trunc(
            (weights.trend[i] * learningInfluenceBps + 2500 * (BPS - learningInfluenceBps)) / BPS,
        );
        trendTotal += BigInt(predictions.trend[i]) * BigInt(weight);
    }
    for (let i = 0; i < 3; i += 1) {
        const volatilityWeight = Math.trunc(
            (weights.volatility[i] * learningInfluenceBps + uniform[i] * (BPS - learningInfluenceBps)) / BPS,
        );
        const feeWeight = Math.trunc(
            (weights.fees[i] * learningInfluenceBps + uniform[i] * (BPS - learningInfluenceBps)) / BPS,
        );
        volatilityTotal += BigInt(predictions.volatility[i] * volatilityWeight);
        feeTotal += BigInt(predictions.fees[i] * feeWeight);
    }
    const trend = Number(trendTotal / 10_000n);
    const volatility = min(Number(volatilityTotal / 10_000n), 20_000);
    const fees = min(Number(feeTotal / 10_000n), 2_000);
    let spread = 0;
    for (const prediction of predictions.trend) spread += Math.trunc(Math.abs(prediction - trend) / 4);
    for (let i = 0; i < 3; i += 1) {
        spread += Math.trunc(Math.abs(predictions.volatility[i] - volatility) / 3);
        spread += Math.trunc(Math.abs(predictions.fees[i] - fees) / 3);
    }
    return { trend, volatility, fees, uncertainty: min(spread, 5_000) };
}

function ewma(previous, observed, alphaBps) {
    const value = previous === 0
        ? observed
        : Math.trunc((previous * (BPS - alphaBps) + observed * alphaBps) / BPS);
    return min(value, 20_000);
}

function mulQ128(x, y) {
    const hi = x >> 128n;
    const lo = x & (Q128 - 1n);
    return hi * y + ((lo * y) >> 128n);
}

function observedFeeRateBps(observation, previous, config) {
    if (!previous || observation.timestamp <= previous.timestamp) return 0;
    const elapsed = BigInt(observation.timestamp - previous.timestamp);
    const delta0 = (BigInt(observation.feeGrowthGlobal0X128) - BigInt(previous.feeGrowthGlobal0X128)) & MAX_UINT256;
    const delta1 = (BigInt(observation.feeGrowthGlobal1X128) - BigInt(previous.feeGrowthGlobal1X128)) & MAX_UINT256;
    const amount0 = mulQ128(delta0, SAMPLE_LIQUIDITY);
    const amount1 = mulQ128(delta1, SAMPLE_LIQUIDITY);
    const price0 = BigInt(observation.price0);
    const price1 = BigInt(observation.price1);
    const feeValue = (amount0 * price0) / (10n ** BigInt(config.token0Decimals))
        + (amount1 * price1) / (10n ** BigInt(config.token1Decimals));
    const fallback = alignedRange(
        observation.spotTick,
        config.fallbackRangeDownTicks,
        config.fallbackRangeUpTicks,
        config.tickSpacing,
    );
    const reference = strategyAmountsAtTick(fallback.lower, fallback.upper, observation.spotTick, SAMPLE_LIQUIDITY);
    const referenceValue = (reference.amount0 * price0) / (10n ** BigInt(config.token0Decimals))
        + (reference.amount1 * price1) / (10n ** BigInt(config.token1Decimals));
    if (referenceValue === 0n) return 0;
    return Number(min((feeValue * 10_000n * BigInt(config.epochSeconds)) / (referenceValue * elapsed), 2_000n));
}

function makeEngineState(config, mode = 'HYBRID') {
    return {
        config: { ...config },
        mode,
        weights: {
            trend: [2500, 2500, 2500, 2500],
            volatility: [3334, 3333, 3333],
            fees: [3334, 3333, 3333],
        },
        predictions: { trend: [0, 0, 0, 0], volatility: [0, 0, 0], fees: [0, 0, 0] },
        market: null,
        previousObservation: null,
        outOfRangeSince: 0,
        hedgeRecoverySince: 0,
        hedgeSignalSince: 0,
        hedgeSignalDirection: 0,
        lastRebalanceTime: 0,
    };
}

function analyticalRange(state, liveTick) {
    const { config, market } = state;
    const fallbackWidth = Math.trunc((config.fallbackRangeUpTicks + config.fallbackRangeDownTicks) / 2);
    let width = fallbackWidth + market.forecastVolatilityTicks * 2
        + Math.trunc((fallbackWidth * market.uncertaintyBps) / (BPS * 2));
    const feeNarrowing = Math.trunc((width * min(market.forecastFeeRateBps, 1000)) / 6000);
    if (feeNarrowing < Math.trunc(width / 3)) width -= feeNarrowing;
    if (config.profile === 'DELTA_NEUTRAL') width = Math.trunc((width * 11_000) / BPS);
    if (config.profile === 'STABLE') width = Math.trunc((width * 7_500) / BPS);
    width = clamp(width, config.minHalfRangeTicks, config.maxHalfRangeTicks);
    const maxShift = Math.trunc((width * config.maxSkewBps) / BPS);
    const trend = clamp(market.forecastTrendTicks, -maxShift, maxShift);
    return { anchor: clamp(liveTick + trend, -(1 << 23), (1 << 23) - 1), width };
}

function transitionCost(config, position, next, analyticalAnchor) {
    const oldWidth = position.upper - position.lower;
    const newWidth = next.upper - next.lower;
    const oldCenter = Math.trunc((position.lower + position.upper) / 2);
    const newCenter = Math.trunc((next.lower + next.upper) / 2);
    const movement = Math.abs(newCenter - oldCenter)
        + Math.trunc(Math.abs(newWidth - oldWidth) / 2)
        + Math.trunc(Math.abs(newCenter - analyticalAnchor) / 4);
    return config.transitionCostBps
        + min(Math.trunc(Math.trunc((movement * BPS) / Math.max(oldWidth, 1)) / 20), 500);
}

function dnProjectedHedgeState(state, targetShort, dn, allowInventoryStep = false) {
    const operationalHfTargetBps = Number.isInteger(dn?.operationalHfTargetBps)
        ? dn.operationalHfTargetBps
        : dn?.reserveHfTargetBps + (dn?.operationalHfBufferBps || 0);
    const borrowLtvBps = Number.isInteger(dn?.borrowLtvBps)
        ? dn.borrowLtvBps
        : dn?.maximumLtvBps;
    if (
        !dn || !dn.configured || (targetShort === 0n && (!allowInventoryStep || BigInt(dn.effectiveShortToken0) >= 0n))
        || !Number.isInteger(dn.reserveHfTargetBps) || dn.reserveHfTargetBps <= 0
        || !Number.isInteger(operationalHfTargetBps) || operationalHfTargetBps < dn.reserveHfTargetBps
        || !Number.isInteger(borrowLtvBps) || borrowLtvBps <= 0 || borrowLtvBps > BPS
        || !Number.isInteger(dn.swapSlippageBps) || dn.swapSlippageBps < 0 || dn.swapSlippageBps >= BPS
    ) return { admissible: false, hedgeDriftBps: 0 };
    let effectiveShort = BigInt(dn.effectiveShortToken0);
    const price0 = BigInt(dn.price0);
    const units = 10n ** BigInt(dn.token0Decimals);
    const difference = absDiff(targetShort, effectiveShort);
    const hedgeDriftBps = targetShort === 0n ? Number.MAX_SAFE_INTEGER : Number(difference * 10_000n / targetShort);
    let projectedDebtBase;
    let idleStableBase = BigInt(dn.idleStableBase || 0);
    let inventoryRemaining = false;
    const debtToken0 = BigInt(dn.debtToken0 ?? max(0n, effectiveShort));
    if (effectiveShort < targetShort && effectiveShort < debtToken0) {
        const needed = min(difference, debtToken0 - effectiveShort);
        const amount = min(needed, BigInt(dn.maxInventorySwapToken0 || 0));
        if (amount === 0n || (!allowInventoryStep && amount < needed)) return { admissible: false, hedgeDriftBps };
        const theoretical = amount * price0 * (10n ** BigInt(dn.token1Decimals)) / (BigInt(dn.price1) * units);
        if (theoretical * BigInt(BPS - dn.swapSlippageBps) / 10_000n === 0n) {
            return { admissible: false, hedgeDriftBps };
        }
        inventoryRemaining = amount < needed || (allowInventoryStep && dn.inventoryNormalizationPending === true);
        effectiveShort += amount;
        idleStableBase += (amount * price0 / units) * BigInt(BPS - dn.swapSlippageBps) / 10_000n;
    }
    const targetBase = targetShort * price0 / units;
    const currentEffectiveBase = max(0n, effectiveShort) * price0 / units;
    let stableAssetsBase = BigInt(dn.collateralBase) + idleStableBase;
    if (inventoryRemaining) {
        projectedDebtBase = BigInt(dn.debtBase);
    } else if (targetBase >= currentEffectiveBase) {
        const additional = targetBase - currentEffectiveBase;
        const reserveBorrowCapacity = (idleStableBase * BigInt(borrowLtvBps)) / BigInt(BPS);
        if (
            additional > BigInt(dn.availableBorrowsBase) + reserveBorrowCapacity
        ) return { admissible: false, hedgeDriftBps };
        projectedDebtBase = BigInt(dn.debtBase) + additional;
        stableAssetsBase += (
            additional * BigInt(BPS - dn.swapSlippageBps)
        ) / BigInt(BPS);
    } else {
        const repayment = currentEffectiveBase - targetBase;
        projectedDebtBase = repayment < BigInt(dn.debtBase) ? BigInt(dn.debtBase) - repayment : 0n;
        const repaymentCostBps = dn.swapSlippageBps + 10;
        const conservativeWithdrawal = (repayment * BigInt(BPS + repaymentCostBps)) / BigInt(BPS);
        if (conservativeWithdrawal >= stableAssetsBase) {
            return { admissible: false, hedgeDriftBps };
        }
        stableAssetsBase -= conservativeWithdrawal;
    }
    let projectedCollateralBase = stableAssetsBase;
    if (projectedDebtBase > 0n) {
        const liquidationThreshold = BigInt(dn.liquidationThresholdBps);
        const minimumCollateral = ceilDivBigInt(
            projectedDebtBase * BigInt(dn.reserveHfTargetBps),
            liquidationThreshold,
        );
        if (stableAssetsBase < minimumCollateral) return { admissible: false, hedgeDriftBps };
        const operatingCollateral = ceilDivBigInt(
            projectedDebtBase * BigInt(operationalHfTargetBps),
            liquidationThreshold,
        );
        projectedCollateralBase = min(stableAssetsBase, operatingCollateral);
    }
    if (
        projectedDebtBase > 0n
        && (projectedCollateralBase * BigInt(dn.liquidationThresholdBps)) / projectedDebtBase
            < BigInt(dn.reserveHfTargetBps)
    ) return { admissible: false, hedgeDriftBps };
    const stressedDebt = (projectedDebtBase * BigInt(BPS + state.config.tailRiskBps)) / 10_000n;
    if (
        stressedDebt > 0n
        && (projectedCollateralBase * BigInt(dn.liquidationThresholdBps)) / stressedDebt
            < BigInt(state.config.dnMinStressHfBps)
    ) return { admissible: false, hedgeDriftBps };
    return { admissible: true, hedgeDriftBps, projectedDebtBase, projectedCollateralBase };
}

function dnCapitalAllocationForEquity(candidate, liveTick, totalEquityBase, dn) {
    if (
        !dn || !dn.configured || totalEquityBase <= 0n
        || !Number.isInteger(dn.hedgeTargetBps) || dn.hedgeTargetBps <= 0
        || !Number.isInteger(dn.liquidationThresholdBps) || dn.liquidationThresholdBps <= 0
    ) return { admissible: false };
    const operationalHfTargetBps = Number.isInteger(dn.operationalHfTargetBps)
        ? dn.operationalHfTargetBps
        : dn.reserveHfTargetBps + (dn.operationalHfBufferBps || 0);
    if (operationalHfTargetBps <= dn.liquidationThresholdBps) {
        return { admissible: false };
    }
    const sample = strategyAmountsAtTick(
        candidate.lower,
        candidate.upper,
        liveTick,
        SAMPLE_LIQUIDITY,
    );
    const units0 = 10n ** BigInt(dn.token0Decimals);
    const units1 = 10n ** BigInt(dn.token1Decimals);
    const sampleToken0Base = (sample.amount0 * BigInt(dn.price0)) / units0;
    const sampleToken1Base = (sample.amount1 * BigInt(dn.price1)) / units1;
    const sampleTotalBase = sampleToken0Base + sampleToken1Base;
    if (sampleTotalBase === 0n) return { admissible: false };

    const bps = 10_000n;
    const hedgeTargetBps = BigInt(dn.hedgeTargetBps);
    const liquidationThresholdBps = BigInt(dn.liquidationThresholdBps);
    const operationalTarget = BigInt(operationalHfTargetBps);
    const denominator = bps * liquidationThresholdBps
        + hedgeTargetBps * sampleToken0Base * (operationalTarget - liquidationThresholdBps)
            / sampleTotalBase;
    if (denominator === 0n) return { admissible: false };
    const targetLpBase = (totalEquityBase * bps * liquidationThresholdBps) / denominator;
    const targetShortBase = (
        targetLpBase * hedgeTargetBps * sampleToken0Base
    ) / (10_000n * sampleTotalBase);
    const targetCollateralBase = (
        targetShortBase * operationalTarget + liquidationThresholdBps - 1n
    ) / liquidationThresholdBps;
    const targetShortToken0 = (targetShortBase * units0) / BigInt(dn.price0);
    if (targetLpBase === 0n || targetShortToken0 === 0n) return { admissible: false };
    return {
        admissible: true,
        totalEquityBase,
        targetLpBase,
        targetShortBase,
        targetShortToken0,
        targetCollateralBase,
        token0ShareBps: Number((sampleToken0Base * 10_000n) / sampleTotalBase),
        operationalHfTargetBps,
    };
}

function dnCandidateCapitalAllocation(position, candidate, liveTick, dn) {
    if (!position || !dn || !dn.configured) return { admissible: false };
    const current = strategyAmountsAtTick(
        position.lower,
        position.upper,
        liveTick,
        position.liquidity,
    );
    const currentLpBase = (current.amount0 * BigInt(dn.price0))
            / (10n ** BigInt(dn.token0Decimals))
        + (current.amount1 * BigInt(dn.price1))
            / (10n ** BigInt(dn.token1Decimals));
    const aaveAssetsBase = BigInt(dn.collateralBase) + BigInt(dn.idleStableBase || 0);
    const debtBase = BigInt(dn.debtBase);
    if (currentLpBase + aaveAssetsBase <= debtBase) return { admissible: false };
    return dnCapitalAllocationForEquity(
        candidate,
        liveTick,
        currentLpBase + aaveAssetsBase - debtBase,
        dn,
    );
}

function strategyCandidateToken0ForCurrentValue(position, candidate, liveTick) {
    if (!position || !candidate) return 0n;
    const current = strategyAmountsAtTick(
        position.lower,
        position.upper,
        liveTick,
        position.liquidity,
    );
    const projected = strategyAmountsAtTick(
        candidate.lower,
        candidate.upper,
        liveTick,
        position.liquidity,
    );
    const currentValue1 = current.amount1 + quote0To1(liveTick, current.amount0);
    const projectedValue1 = projected.amount1 + quote0To1(liveTick, projected.amount0);
    if (currentValue1 === 0n || projectedValue1 === 0n) return 0n;
    return (projected.amount0 * currentValue1) / projectedValue1;
}

function dnCandidateTargetShort(position, candidate, liveTick, dn) {
    const amounts = strategyAmountsAtTick(candidate.lower, candidate.upper, liveTick, SAMPLE_LIQUIDITY);
    const value = amounts.amount0 * BigInt(dn.price0) / (10n ** BigInt(dn.token0Decimals))
        + amounts.amount1 * BigInt(dn.price1) / (10n ** BigInt(dn.token1Decimals));
    if (value === 0n) return 0n;
    let candidateToken0 = amounts.amount0 * BigInt(dn.idleRmValueBase || 0) / value;
    if (position) candidateToken0 += strategyCandidateToken0ForCurrentValue(position, candidate, liveTick);
    return candidateToken0 * BigInt(dn.hedgeTargetBps) / 10_000n;
}

function dnRecoveryContext(dn) {
    // RM token0 is reminted even when the old NFT still exists; only HM inventory finances the hedge.
    return { ...dn, effectiveShortToken0: BigInt(dn.effectiveShortToken0) + BigInt(dn.countedIdleRmToken0 || 0) };
}

function movementWithinBounds(state, position, range) {
    const oldCenter = Math.trunc((position.lower + position.upper) / 2);
    const newCenter = Math.trunc((range.lower + range.upper) / 2);
    const oldWidth = position.upper - position.lower;
    return Math.abs(newCenter - oldCenter) * BPS <= oldWidth * state.config.maxCenterMoveBps
        && Math.abs((range.upper - range.lower) - oldWidth) * BPS
            <= oldWidth * state.config.maxWidthChangeBps;
}

function rangeSkewWithinBounds(state, range, liveTick) {
    const halfWidth = Math.trunc((range.upper - range.lower) / 2);
    if (halfWidth <= 0) return false;
    const center = Math.trunc((range.lower + range.upper) / 2);
    const alignmentTolerance = Math.abs(state.config.tickSpacing || 0);
    return Math.abs(center - liveTick) * BPS
        <= halfWidth * state.config.maxSkewBps + alignmentTolerance * BPS;
}

function dnHedgeAlignedRange(state, position, liveTick, dn, width, enforceMovementBounds) {
    if (!dn || !dn.configured) return null;
    if (!position) {
        if (BigInt(dn.idleRmValueBase || 0) === 0n || (BigInt(dn.collateralBase) === 0n && BigInt(dn.debtBase) === 0n)) return null;
    }
    dn = dnRecoveryContext(dn);
    const effectiveShort = max(0n, BigInt(dn.effectiveShortToken0));
    let low = liveTick - width + state.config.tickSpacing;
    let high = liveTick + width - state.config.tickSpacing;
    if (enforceMovementBounds) {
        const oldCenter = Math.trunc((position.lower + position.upper) / 2);
        const oldWidth = position.upper - position.lower;
        const maxCenterMove = Math.trunc((oldWidth * state.config.maxCenterMoveBps) / BPS);
        low = Math.max(low, oldCenter - maxCenterMove);
        high = Math.min(high, oldCenter + maxCenterMove);
    }
    if (low > high) return null;
    const minimumSearchCenter = low;
    const maximumSearchCenter = high;
    let best = null;

    const consider = (center) => {
        const range = alignedCandidateRange(center, width, state.config);
        if (liveTick <= range.lower || liveTick >= range.upper) return { target: 0n, range: null };
        if (!rangeSkewWithinBounds(state, range, liveTick)) return { target: 0n, range: null };
        const target = dnCandidateTargetShort(position, range, liveTick, dn);
        if (target === 0n) return { target, range };
        const difference = absDiff(target, effectiveShort);
        if (
            (!enforceMovementBounds || movementWithinBounds(state, position, range))
            && (!best || difference < best.difference)
        ) best = { range, difference };
        return { target, range };
    };

    for (let iteration = 0; iteration < 12 && low <= high; iteration += 1) {
        const center = Math.trunc((low + high) / 2);
        const { target } = consider(center);
        if (target < effectiveShort) low = center + state.config.tickSpacing;
        else high = center - state.config.tickSpacing;
    }
    consider(clamp(low, minimumSearchCenter, maximumSearchCenter));
    consider(clamp(high, minimumSearchCenter, maximumSearchCenter));
    return best?.range || null;
}

function dnCandidatePenalty(state, position, candidate, liveTick, dn) {
    if (!dn || !dn.configured) return { admissible: false, penaltyBps: 0 };
    if (!position) {
        if (BigInt(dn.collateralBase) === 0n && BigInt(dn.debtBase) === 0n) return { admissible: true, penaltyBps: 0, hedgeDriftBps: 0 };
    }
    dn = dnRecoveryContext(dn);
    const targetShort = dnCandidateTargetShort(position, candidate, liveTick, dn);
    if (targetShort === 0n) return { admissible: false, penaltyBps: 0 };
    const effectiveShort = BigInt(dn.effectiveShortToken0);
    const hedgeDriftBps = Number(
        (absDiff(targetShort, effectiveShort) * 10_000n) / max(targetShort, 1n),
    );
    const projected = dnProjectedHedgeState(state, targetShort, dn);
    // Match RangeStrategyDnLib: a range candidate must have a feasible hedge
    // projection, even if the current position is healthy and its drift is small.
    if (!projected.admissible) return { admissible: false, penaltyBps: 0, hedgeDriftBps };
    const projectedDebtBase = projected.projectedDebtBase;
    const turnover = min(Number((absDiff(targetShort, effectiveShort) * 10_000n) / max(targetShort, 1n) / 4n), 2000);
    let horizonRate = Number(
        (BigInt(dn.variableBorrowRateRay) * BigInt(state.config.strategicHorizonSeconds) * 10_000n)
        / (10n ** 27n * 31_536_000n),
    );
    if (horizonRate === 0) horizonRate = 1;
    const borrow = Number(
        (projectedDebtBase * BigInt(horizonRate))
            / max(BigInt(dn.collateralBase), 1n),
    );
    return {
        admissible: true,
        penaltyBps: min(turnover + borrow, 3000),
        hedgeDriftBps,
    };
}

function evaluateCandidate(state, position, range, liveTick, analytical, dn, enforceMovementBounds) {
    const candidate = {
        ...range,
        scoreBps: 0,
        expectedFeesBps: 0,
        transitionCostBps: 0,
        riskPenaltyBps: 0,
        dnHedgeDriftBps: Number.MAX_SAFE_INTEGER,
        admissible: false,
    };
    const isCurrentRange = Boolean(
        position && range.lower === position.lower && range.upper === position.upper
    );
    if (
        range.lower >= range.upper || range.lower <= MIN_TICK || range.upper >= MAX_TICK
        || (!isCurrentRange && (liveTick <= range.lower || liveTick >= range.upper))
    ) return candidate;
    const halfWidth = Math.trunc((range.upper - range.lower) / 2);
    if (
        !isCurrentRange
        && (halfWidth < state.config.minHalfRangeTicks || halfWidth > state.config.maxHalfRangeTicks)
    ) return candidate;
    if (!isCurrentRange && !rangeSkewWithinBounds(state, range, liveTick)) return candidate;
    if (enforceMovementBounds && position && !movementWithinBounds(state, position, range)) return candidate;
    const scenario = evaluateStrategyScenarios({
        lower: range.lower,
        upper: range.upper,
        liveTick,
        trendTicks: state.market.forecastTrendTicks,
        volatilityTicks: max(state.market.forecastVolatilityTicks, 10),
        forecastFeeRateBps: state.market.forecastFeeRateBps,
        analyticalWidthTicks: analytical.width,
        tailRiskBps: state.config.tailRiskBps,
    });
    let score = scenario.scoreBps;
    const cost = position && (position.lower !== range.lower || position.upper !== range.upper)
        ? transitionCost(state.config, position, range, analytical.anchor)
        : 0;
    score -= cost;
    let risk = scenario.riskPenaltyBps;
    let dnHedgeDriftBps = 0;
    if (state.config.profile === 'DELTA_NEUTRAL') {
        const penalty = dnCandidatePenalty(state, position, range, liveTick, dn);
        if (!penalty.admissible) return candidate;
        score -= penalty.penaltyBps;
        risk += penalty.penaltyBps;
        dnHedgeDriftBps = penalty.hedgeDriftBps;
    }
    return {
        ...candidate,
        scoreBps: score,
        expectedFeesBps: scenario.expectedFeesBps,
        transitionCostBps: cost,
        riskPenaltyBps: risk,
        dnHedgeDriftBps,
        admissible: true,
    };
}

function strategySkewFactors(profile) {
    return profile === 'DELTA_NEUTRAL'
        ? [-10_000, -5000, 0, 5000, 10_000]
        : [-5000, 0, 5000];
}

function hedgeOnlyStatus(state, position, liveTick, dn) {
    if (!dn || !dn.configured || !position || BigInt(position.liquidity) === 0n) {
        return { driftBps: 0, exposureBps: 0, adjustmentFeasible: false, direction: 0 };
    }
    const amounts = strategyAmountsAtTick(position.lower, position.upper, liveTick, position.liquidity);
    const target = (amounts.amount0 * BigInt(dn.hedgeTargetBps)) / 10_000n;
    const effectiveShort = BigInt(dn.effectiveShortToken0);
    const direction = target > effectiveShort ? 1 : target < effectiveShort ? 2 : 0;
    const portfolioBase = (amounts.amount0 * BigInt(dn.price0))
            / (10n ** BigInt(dn.token0Decimals))
        + (amounts.amount1 * BigInt(dn.price1))
            / (10n ** BigInt(dn.token1Decimals));
    const exposureBase = (absDiff(effectiveShort, target) * BigInt(dn.price0))
        / (10n ** BigInt(dn.token0Decimals));
    const exposureBps = portfolioBase === 0n
        ? Number.MAX_SAFE_INTEGER
        : Number((exposureBase * 10_000n) / portfolioBase);
    if (target === 0n && effectiveShort >= 0n) {
        const debtToken0 = BigInt(dn.debtToken0 ?? effectiveShort);
        const hmIdle = max(0n, debtToken0 - effectiveShort - BigInt(dn.countedIdleRmToken0 || 0));
        const repay = min(min(hmIdle, debtToken0), BigInt(dn.maxInventorySwapToken0 || 0));
        if (repay > 0n) {
            const repaidBase = repay * BigInt(dn.price0) / (10n ** BigInt(dn.token0Decimals));
            const afterRepay = { ...dn, debtBase: max(0n, BigInt(dn.debtBase) - repaidBase),
                debtToken0: 0n, effectiveShortToken0: 1n };
            return { driftBps: Number.MAX_SAFE_INTEGER, exposureBps,
                adjustmentFeasible: dnProjectedHedgeState(state, 1n, afterRepay).admissible, direction: 3 };
        }
    }
    const drift = target === 0n ? (effectiveShort === 0n ? 0 : Number.MAX_SAFE_INTEGER)
        : Number(absDiff(effectiveShort, target) * 10_000n / target);
    return {
        driftBps: drift,
        exposureBps,
        adjustmentFeasible: dnProjectedHedgeState(state, target, dn, true).admissible,
        direction,
    };
}

function hedgeOnlyRangeStable(state, position, liveTick) {
    if (!position) return false;
    const minimumEdgeBps = state.config.dnHedgeOnlyMinEdgeBps || 0;
    if (minimumEdgeBps === 0) return true;
    const width = position.upper - position.lower;
    const edgeDistance = Math.min(liveTick - position.lower, position.upper - liveTick);
    return edgeDistance > 0 && edgeDistance * BPS >= width * minimumEdgeBps;
}

function hedgeControl(state, position, liveTick, dn, timestamp) {
    if (state.config.profile !== 'DELTA_NEUTRAL' || !dn || !dn.configured) {
        return {
            driftBps: 0,
            exposureBps: 0,
            adjustmentFeasible: false,
            signalSince: 0,
            direction: 0,
            normalConfirmed: false,
            critical: false,
            cooldownElapsed: true,
            eligible: false,
        };
    }
    const status = hedgeOnlyStatus(state, position, liveTick, dn);
    // Match the on-chain exceptions for pending deposits and zero-target inventory
    // recovery; ordinary directional hedges retain the calibrated economic filter.
    const exposureLargeEnough = status.exposureBps >= (state.config.dnMinHedgeDeltaBps || 0)
        || dn.depositPending === true || status.driftBps === Number.MAX_SAFE_INTEGER;
    const resetThreshold = Math.trunc((dn.adjustThresholdBps * 7500) / BPS);
    let signalSince = state.hedgeSignalSince || 0;
    let direction = state.hedgeSignalDirection || 0;
    let normalConfirmed = false;
    if (
        !status.adjustmentFeasible || !exposureLargeEnough || status.direction === 0
        || status.driftBps < resetThreshold
    ) {
        signalSince = 0;
        direction = 0;
    } else if (signalSince === 0 || direction !== status.direction) {
        if (status.driftBps >= dn.adjustThresholdBps) {
            signalSince = timestamp;
            direction = status.direction;
            normalConfirmed = (state.config.tacticalHorizonSeconds || 0) === 0;
        } else {
            signalSince = 0;
            direction = 0;
        }
    } else {
        normalConfirmed = status.driftBps >= dn.adjustThresholdBps
            && timestamp >= signalSince + state.config.tacticalHorizonSeconds;
    }
    const critical = status.adjustmentFeasible && exposureLargeEnough
        && status.driftBps >= dn.criticalHedgeBps;
    const cooldownElapsed = timestamp >= dn.lastAdjustmentAt + dn.cooldownSeconds;
    const normalEligible = status.adjustmentFeasible && exposureLargeEnough && normalConfirmed
        && status.driftBps >= dn.adjustThresholdBps && cooldownElapsed
        && (dn.depositPending === true || hedgeOnlyRangeStable(state, position, liveTick));
    const inventoryContinuation = dn.inventoryNormalizationPending === true && status.direction === 1
        && status.adjustmentFeasible && BigInt(dn.effectiveShortToken0) < BigInt(dn.debtToken0 ?? dn.effectiveShortToken0);
    if (inventoryContinuation) direction = status.direction;
    return {
        ...status,
        signalSince,
        direction,
        normalConfirmed,
        critical,
        cooldownElapsed,
        eligible: critical || normalEligible || inventoryContinuation,
    };
}

function buildDecision(state, observation, position) {
    const liveTick = observation.spotTick;
    const inRange = Boolean(position && liveTick > position.lower && liveTick < position.upper);
    const dn = observation.dn || null;
    const decision = {
        action: ACTION.NO_ACTION,
        reason: REASON.IN_RANGE_EDGE_LOW,
        currentTick: liveTick,
        currentTickLower: position ? position.lower : 0,
        currentTickUpper: position ? position.upper : 0,
        targetTickLower: position ? position.lower : 0,
        targetTickUpper: position ? position.upper : 0,
        inRange,
        currentScoreBps: 0,
        targetScoreBps: 0,
        edgeBps: 0,
        thresholdBps: 0,
        uncertaintyBps: state.market.uncertaintyBps,
        learningInfluenceBps: state.mode === 'HYBRID' ? state.config.learningInfluenceBps : 0,
        analyticalAnchorTick: 0,
        candidateCount: 0,
        admissibleCandidateCount: 0,
    };
    // Match the native engine's stable-pair guard before scoring or minting.
    // Relative oracle prices are observed in USD; never substitute a fixed $1.
    if (state.config.profile === 'STABLE') {
        const price0 = BigInt(observation.price0 || 0), price1 = BigInt(observation.price1 || 0);
        if (price0 <= 0n || price1 <= 0n || observation.oracleValid === false
            || absDiff(price0, price1) * 10_000n / max(price0, price1) > 200n) {
            decision.reason = REASON.ORACLE_GUARD;
            return decision;
        }
    }
    if (
        state.config.profile === 'DELTA_NEUTRAL' && dn && BigInt(dn.debtBase) > 0n
        && dn.hfRepairTriggerBps > 0 && dn.healthFactorBps < dn.hfRepairTriggerBps
    ) {
        state.hedgeRecoverySince = 0;
        decision.action = ACTION.HF_REPAIR;
        decision.reason = REASON.HEALTH_FACTOR_CRITICAL;
        return decision;
    }

    const analytical = analyticalRange(state, liveTick);
    decision.analyticalAnchorTick = analytical.anchor;
    const current = position
        ? evaluateCandidate(state, position, position, liveTick, analytical, dn, false)
        : { scoreBps: 0 };
    const hedgeStatus = state.config.profile === 'DELTA_NEUTRAL'
        ? hedgeControl(state, position, liveTick, dn, observation.timestamp)
        : {
            driftBps: 0,
            exposureBps: 0,
            adjustmentFeasible: false,
            signalSince: 0,
            direction: 0,
            normalConfirmed: false,
            critical: false,
            eligible: false,
        };
    state.hedgeSignalSince = hedgeStatus.signalSince;
    state.hedgeSignalDirection = hedgeStatus.direction;
    const hedgeRecoveryPending = Boolean(
        position && inRange && state.config.profile === 'DELTA_NEUTRAL'
        && !hedgeStatus.adjustmentFeasible
        && hedgeStatus.driftBps >= dn.criticalHedgeBps
        && (dn.depositPending === true || hedgeStatus.exposureBps >= (state.config.dnMinHedgeDeltaBps || 0)),
    );
    if (hedgeRecoveryPending && state.hedgeRecoverySince === 0) {
        state.hedgeRecoverySince = observation.timestamp;
    } else if (!hedgeRecoveryPending) {
        state.hedgeRecoverySince = 0;
    }
    const hedgeRecoveryPersistent = hedgeRecoveryPending
        && observation.timestamp >= state.hedgeRecoverySince + state.config.maxOutOfRangeSeconds;
    let best = null;
    let bestRecovery = null;
    const skewFactors = strategySkewFactors(state.config.profile);
    for (const widthFactor of [7500, 10_000, 12_500]) {
        const width = clamp(
            Math.trunc((analytical.width * widthFactor) / BPS),
            state.config.minHalfRangeTicks,
            state.config.maxHalfRangeTicks,
        );
        for (const skewFactor of skewFactors) {
            if (state.mode === 'ANALYTIC_ONLY' && (widthFactor !== 10_000 || skewFactor !== 0)) continue;
            decision.candidateCount += 1;
            const skew = Math.trunc(
                (width * skewFactor * state.config.maxSkewBps) / (BPS * BPS),
            );
            const center = analytical.anchor + skew;
            const range = alignedCandidateRange(center, width, state.config);
            const candidate = evaluateCandidate(state, position, range, liveTick, analytical, dn, inRange);
            if (candidate.admissible) {
                decision.admissibleCandidateCount += 1;
                if (!best || candidate.scoreBps > best.scoreBps) best = candidate;
                if (
                    state.config.profile === 'DELTA_NEUTRAL'
                    && (
                        !bestRecovery || candidate.dnHedgeDriftBps < bestRecovery.dnHedgeDriftBps
                        || (
                            candidate.dnHedgeDriftBps === bestRecovery.dnHedgeDriftBps
                            && candidate.scoreBps > bestRecovery.scoreBps
                        )
                    )
                ) bestRecovery = candidate;
            }
        }
        if (state.config.profile === 'DELTA_NEUTRAL') {
            const recoveryRange = dnHedgeAlignedRange(state, position, liveTick, dn, width, inRange);
            if (recoveryRange) {
                decision.candidateCount += 1;
                const candidate = evaluateCandidate(
                    state,
                    position,
                    recoveryRange,
                    liveTick,
                    analytical,
                    dn,
                    inRange,
                );
                if (candidate.admissible) {
                    decision.admissibleCandidateCount += 1;
                    if (!position && (!best || candidate.scoreBps > best.scoreBps)) best = candidate;
                    if (
                        !bestRecovery || candidate.dnHedgeDriftBps < bestRecovery.dnHedgeDriftBps
                        || (
                            candidate.dnHedgeDriftBps === bestRecovery.dnHedgeDriftBps
                            && candidate.scoreBps > bestRecovery.scoreBps
                        )
                    ) bestRecovery = candidate;
                }
            }
        }
    }
    decision.currentScoreBps = current.scoreBps;
    if (hedgeStatus.eligible && hedgeStatus.direction === 1 && hedgeStatus.driftBps !== Number.MAX_SAFE_INTEGER
        && BigInt(dn.debtToken0 ?? dn.effectiveShortToken0) > BigInt(dn.effectiveShortToken0)) {
        decision.action = ACTION.HEDGE_ONLY;
        decision.reason = REASON.HEDGE_DRIFT;
        decision.targetTickLower = position.lower;
        decision.targetTickUpper = position.upper;
        return decision;
    }
    const forceHedgeRecovery = Boolean(
        hedgeRecoveryPersistent && bestRecovery
        && bestRecovery.dnHedgeDriftBps < hedgeStatus.driftBps
        && (bestRecovery.lower !== position.lower || bestRecovery.upper !== position.upper),
    );
    const useOutOfRangeRecovery = Boolean(position && !inRange && !best && bestRecovery);
    if (!best) {
        if (forceHedgeRecovery || useOutOfRangeRecovery) {
            best = bestRecovery;
        } else if (hedgeStatus.eligible) {
            decision.action = ACTION.HEDGE_ONLY;
            decision.reason = REASON.HEDGE_DRIFT;
        } else {
            decision.reason = state.config.profile === 'DELTA_NEUTRAL'
                    ? REASON.AAVE_CONSTRAINT
                    : REASON.NO_ADMISSIBLE_CANDIDATE;
        }
        if (!best) return decision;
    }
    if (forceHedgeRecovery) best = bestRecovery;
    if (hedgeStatus.direction === 3) {
        hedgeStatus.eligible = false;
        hedgeStatus.critical = false;
    }
    decision.targetTickLower = best.lower;
    decision.targetTickUpper = best.upper;
    decision.targetScoreBps = best.scoreBps;
    decision.expectedFeesBps = best.expectedFeesBps;
    decision.transitionCostBps = best.transitionCostBps;
    decision.riskPenaltyBps = best.riskPenaltyBps;
    decision.edgeBps = max(best.scoreBps - current.scoreBps, 0);
    let threshold = state.config.minEdgeBps + max(best.transitionCostBps, 0)
        + Math.trunc(state.market.uncertaintyBps / 4);
    if (inRange) threshold *= 2;
    decision.thresholdBps = threshold;
    if (!position) {
        decision.reason = REASON.INITIAL_MINT_REQUIRED;
        return decision;
    }
    if (best.lower === position.lower && best.upper === position.upper) {
        if (hedgeStatus.eligible) {
            decision.action = ACTION.HEDGE_ONLY;
            decision.reason = REASON.HEDGE_DRIFT;
        } else {
            decision.reason = hedgeStatus.signalSince > 0 && !hedgeStatus.normalConfirmed
                    && !hedgeStatus.critical
                ? REASON.HEDGE_CONFIRMING
                : inRange ? REASON.IN_RANGE_EDGE_LOW : REASON.OUT_OF_RANGE_EVALUATING;
        }
        return decision;
    }
    const outsideDepth = liveTick < position.lower
        ? position.lower - liveTick
        : liveTick > position.upper ? liveTick - position.upper : 0;
    const currentHalfWidth = Math.trunc((position.upper - position.lower) / 2);
    const forcePersistent = !inRange && state.outOfRangeSince > 0
        && observation.timestamp >= state.outOfRangeSince + state.config.maxOutOfRangeSeconds;
    const forceDeep = !inRange && currentHalfWidth > 0 && outsideDepth >= currentHalfWidth;
    const urgentDnRangeRecovery = state.config.profile === 'DELTA_NEUTRAL'
        && (forcePersistent || forceDeep);
    const edgeEnough = decision.edgeBps > threshold;
    const actionableEdge = edgeEnough
        && exitConfirmed(state, observation, position, inRange, outsideDepth, currentHalfWidth);
    const rangeAvailableAt = state.lastRebalanceTime + state.config.rebalanceCooldownSeconds;
    const cooldownActive = observation.timestamp < rangeAvailableAt;
    const cooldownEndsSoon = cooldownActive
        && rangeAvailableAt <= observation.timestamp + state.config.strategicHorizonSeconds;
    const persistenceDueSoon = state.outOfRangeSince > 0
        && state.outOfRangeSince + state.config.maxOutOfRangeSeconds
            <= observation.timestamp + state.config.strategicHorizonSeconds;
    const rangeSignal = actionableEdge || !inRange;
    const coalesceHedge = state.config.profile === 'DELTA_NEUTRAL'
        && hedgeStatus.eligible && !hedgeStatus.critical && rangeSignal
        && (cooldownEndsSoon || persistenceDueSoon);
    if (
        !forceHedgeRecovery
        && !urgentDnRangeRecovery
        && cooldownActive
    ) {
        if (hedgeStatus.eligible && !coalesceHedge) {
            decision.action = ACTION.HEDGE_ONLY;
            decision.reason = REASON.HEDGE_DRIFT;
        } else {
            decision.reason = coalesceHedge
                ? REASON.HEDGE_COALESCING
                : hedgeStatus.signalSince > 0 && !hedgeStatus.normalConfirmed
                        && !hedgeStatus.critical
                    ? REASON.HEDGE_CONFIRMING
                    : REASON.COOLDOWN_ACTIVE;
        }
        return decision;
    }
    if (actionableEdge || forcePersistent || forceDeep || forceHedgeRecovery) {
        decision.action = state.config.profile === 'DELTA_NEUTRAL'
            ? ACTION.RANGE_AND_HEDGE
            : ACTION.RANGE_REBALANCE;
        decision.reason = forceHedgeRecovery
            ? REASON.HEDGE_DRIFT
            : forcePersistent
                ? REASON.OUT_OF_RANGE_PERSISTENT
                : forceDeep ? REASON.OUT_OF_RANGE_DEEP : REASON.EDGE_SUFFICIENT;
    } else if (hedgeStatus.eligible) {
        decision.action = coalesceHedge ? ACTION.NO_ACTION : ACTION.HEDGE_ONLY;
        decision.reason = coalesceHedge ? REASON.HEDGE_COALESCING : REASON.HEDGE_DRIFT;
    } else {
        decision.reason = hedgeStatus.signalSince > 0 && !hedgeStatus.normalConfirmed
                && !hedgeStatus.critical
            ? REASON.HEDGE_CONFIRMING
            : inRange ? REASON.IN_RANGE_EDGE_LOW : REASON.OUT_OF_RANGE_EVALUATING;
    }
    return decision;
}

function checkpointEngine(state, observation, position) {
    const previous = state.previousObservation;
    const realizedMove = previous ? observation.tacticalTwapTick - previous.tacticalTwapTick : 0;
    const absoluteMove = Math.abs(realizedMove);
    const observedFees = observedFeeRateBps(observation, previous, state.config);
    const learningUpdated = Boolean(previous && state.mode === 'HYBRID');
    if (learningUpdated) {
        state.weights.trend = updateTrendExpertWeights(state.weights.trend, state.predictions.trend, realizedMove);
        state.weights.volatility = updateUnsignedExpertWeights(
            state.weights.volatility,
            state.predictions.volatility,
            absoluteMove,
            25,
        );
        state.weights.fees = updateUnsignedExpertWeights(state.weights.fees, state.predictions.fees, observedFees, 5);
    }
    const previousMarket = state.market || {
        fastVolatilityTicks: 0,
        slowVolatilityTicks: 0,
        upsideSemivarianceTicks: 0,
        downsideSemivarianceTicks: 0,
        forecastFeeRateBps: 0,
    };
    const fastVol = ewma(previousMarket.fastVolatilityTicks, absoluteMove, 5000);
    const slowVol = ewma(previousMarket.slowVolatilityTicks, absoluteMove, 2000);
    const upside = ewma(previousMarket.upsideSemivarianceTicks, realizedMove > 0 ? absoluteMove : 0, 3000);
    const downside = ewma(previousMarket.downsideSemivarianceTicks, realizedMove < 0 ? absoluteMove : 0, 3000);
    const slowFees = ewma(previousMarket.forecastFeeRateBps, observedFees, 2000);
    state.predictions = {
        trend: [
            realizedMove,
            observation.tacticalTwapTick - observation.strategicTwapTick,
            Math.trunc((observation.strategicTwapTick - observation.tacticalTwapTick) / 2),
            0,
        ],
        volatility: [fastVol, slowVol, max(upside, downside)],
        fees: [observedFees, slowFees, Math.trunc((observedFees + slowFees) / 2)],
    };
    const forecast = combineStrategyForecasts(
        state.predictions,
        state.weights,
        state.mode === 'HYBRID' ? state.config.learningInfluenceBps : 0,
    );
    state.market = {
        epoch: observation.epoch,
        checkpointTimestamp: observation.timestamp,
        canonicalTick: observation.tacticalTwapTick,
        tacticalTwapTick: observation.tacticalTwapTick,
        strategicTwapTick: observation.strategicTwapTick,
        forecastTrendTicks: forecast.trend,
        fastVolatilityTicks: fastVol,
        slowVolatilityTicks: slowVol,
        forecastVolatilityTicks: forecast.volatility,
        upsideSemivarianceTicks: upside,
        downsideSemivarianceTicks: downside,
        observedFeeRateBps: observedFees,
        forecastFeeRateBps: forecast.fees,
        uncertaintyBps: forecast.uncertainty,
    };
    state.outOfRangeSince = nextRangeExitSignalSince(state, observation, position);
    state.previousObservation = observation;
    const decision = buildDecision(state, observation, position);
    return { decision, learningUpdated, market: { ...state.market }, weights: JSON.parse(JSON.stringify(state.weights)) };
}

function makeLegacyState(config) {
    return {
        config: {
            maxSnapshotsPerDay: 4,
            volatilityWindowDays: 7,
            trimEachSide: 1,
            rangeStepTicks: 50,
            rangeMultiplierBps: 10_000,
            minHalfRangeTicks: 100,
            maxHalfRangeTicks: 1000,
            fallbackHalfRangeTicks: 200,
            ...config,
        },
        snapshots: [],
        ringHead: 0,
        lastSnapshotAt: 0,
        halfRangeTicks: config?.fallbackHalfRangeTicks || 200,
    };
}

function updateLegacyRange(state, observation) {
    const interval = Math.trunc(86_400 / state.config.maxSnapshotsPerDay);
    if (state.lastSnapshotAt !== 0 && observation.timestamp < state.lastSnapshotAt + interval) {
        return state.halfRangeTicks;
    }
    const price = Number((BigInt(observation.price0) * 100_000_000n) / BigInt(observation.price1));
    const cap = state.config.volatilityWindowDays * state.config.maxSnapshotsPerDay;
    const snapshot = { price, timestamp: observation.timestamp };
    if (state.snapshots.length < cap) state.snapshots.push(snapshot);
    else state.snapshots[state.ringHead] = snapshot;
    state.ringHead = (state.ringHead + 1) % cap;
    state.lastSnapshotAt = observation.timestamp;
    const start = observation.timestamp - state.config.volatilityWindowDays * 86_400;
    const values = state.snapshots.filter((item) => item.timestamp >= start && item.price > 0).map((item) => item.price);
    const needed = state.config.trimEachSide * 2 + 2;
    if (values.length < needed) return state.halfRangeTicks;
    values.sort((a, b) => a - b);
    const remaining = values.slice(state.config.trimEachSide, values.length - state.config.trimEachSide);
    const low = remaining[0];
    const high = remaining[remaining.length - 1];
    let total = Math.trunc(((high - low) * BPS) / price);
    if (total === 0) return state.halfRangeTicks;
    total = Math.trunc((total * state.config.rangeMultiplierBps) / BPS);
    total = Math.ceil(total / state.config.rangeStepTicks) * state.config.rangeStepTicks;
    state.halfRangeTicks = clamp(
        Math.trunc(total / 2),
        state.config.minHalfRangeTicks,
        state.config.maxHalfRangeTicks,
    );
    return state.halfRangeTicks;
}

function legacyRange(state, observation, tickSpacing) {
    const half = updateLegacyRange(state, observation);
    return alignedRange(observation.spotTick, half, half, tickSpacing);
}

module.exports = {
    ACTION,
    BPS,
    DEFAULT_EXIT_CONFIRMATION_DEPTH_BPS,
    MAX_UINT256,
    Q128,
    REASON,
    SAMPLE_LIQUIDITY,
    alignedCandidateRange,
    alignedRange,
    analyticalRange,
    buildDecision,
    checkpointEngine,
    combineStrategyForecasts,
    dnCapitalAllocationForEquity,
    dnCandidateCapitalAllocation,
    dnCandidateTargetShort,
    dnCandidatePenalty,
    dnHedgeAlignedRange,
    dnProjectedHedgeState,
    evaluateCandidate,
    evaluateStrategyScenarios,
    exitConfirmationDepth,
    exitConfirmed,
    getSqrtRatioAtTick,
    hedgeControl,
    hedgeOnlyStatus,
    hedgeOnlyRangeStable,
    legacyRange,
    liquidityForValue1,
    makeEngineState,
    makeLegacyState,
    nextRangeExitSignalSince,
    positionValue1,
    quote0To1,
    rangeSkewWithinBounds,
    strategyAmountsAtTick,
    strategySkewFactors,
    transitionCost,
    updateLegacyRange,
    updateTrendExpertWeights,
    updateUnsignedExpertWeights,
};

#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {
    ACTION,
    MAX_UINT256,
    Q128,
    positionValue1,
    quote0To1,
    strategyAmountsAtTick,
} = require('./model');
const {
    DATA_ROOT,
    atomicWriteJson,
    parseArgs,
    readVerifiedDataset,
    resolveDatasetPoolEconomics,
    requireString,
    sha256,
} = require('./io');

const BPS = 10_000n;
const Q96 = 1n << 96n;

function readVerifiedReplay(filePath, dataset) {
    const resolved = path.resolve(filePath);
    const payload = JSON.parse(fs.readFileSync(resolved, 'utf8'));
    if (payload.schema !== 'liquidhub.range-strategy-decision-replay.v1') {
        throw new Error('Unsupported replay schema');
    }
    const { integrity, ...unsigned } = payload;
    if (!integrity || integrity.payloadSha256 !== sha256(unsigned)) throw new Error('Replay checksum mismatch');
    if (payload.dataset.observationsSha256 !== dataset.integrity.observationsSha256) {
        throw new Error('Replay and dataset observation hashes differ');
    }
    return { payload, resolved };
}

function parseNonNegativeInteger(value, label, fallback = 0) {
    if (value === undefined) return fallback;
    if (!/^\d+$/.test(String(value)) || BigInt(value) > BigInt(Number.MAX_SAFE_INTEGER)) {
        throw new Error(`${label} must be a non-negative safe integer`);
    }
    return Number(value);
}

function usdValue(position, tick, observation, config) {
    const amounts = strategyAmountsAtTick(position.lower, position.upper, tick, position.liquidity);
    return amountsUsdValue(amounts, observation, config);
}

function amountsUsdValue(amounts, observation, config) {
    return (amounts.amount0 * BigInt(observation.price0)) / (10n ** BigInt(config.token0Decimals))
        + (amounts.amount1 * BigInt(observation.price1)) / (10n ** BigInt(config.token1Decimals));
}

function feeAmountsForConfirmedInterval(position, previous, current, modelDilution = false) {
    const delta0 = (BigInt(current.feeGrowthGlobal0X128) - BigInt(previous.feeGrowthGlobal0X128)) & MAX_UINT256;
    const delta1 = (BigInt(current.feeGrowthGlobal1X128) - BigInt(previous.feeGrowthGlobal1X128)) & MAX_UINT256;
    const amounts = {
        amount0: (delta0 * position.liquidity) / Q128,
        amount1: (delta1 * position.liquidity) / Q128,
    };
    if (!modelDilution || position.liquidity <= 0n) return amounts;
    const previousLiquidity = BigInt(previous.activeLiquidity || 0);
    const currentLiquidity = BigInt(current.activeLiquidity || 0);
    const externalLiquidity = previousLiquidity > 0n && currentLiquidity > 0n
        ? (previousLiquidity < currentLiquidity ? previousLiquidity : currentLiquidity)
        : previousLiquidity > 0n ? previousLiquidity : currentLiquidity;
    if (externalLiquidity <= 0n) return { amount0: 0n, amount1: 0n };
    return {
        amount0: (amounts.amount0 * externalLiquidity) / (externalLiquidity + position.liquidity),
        amount1: (amounts.amount1 * externalLiquidity) / (externalLiquidity + position.liquidity),
    };
}

function feeValueForConfirmedInterval(position, previous, current, config) {
    return amountsUsdValue(
        feeAmountsForConfirmedInterval(position, previous, current),
        current,
        config,
    );
}

function intervalLvrUsd(position, previous, current, config) {
    const startingAmounts = strategyAmountsAtTick(
        position.lower,
        position.upper,
        previous.spotTick,
        position.liquidity,
    );
    const heldValue1AtEnd = startingAmounts.amount1
        + quote0To1(current.spotTick, startingAmounts.amount0);
    const lpValue1AtEnd = positionValue1(position, current.spotTick);
    if (heldValue1AtEnd <= lpValue1AtEnd) return 0n;
    return ((heldValue1AtEnd - lpValue1AtEnd) * BigInt(current.price1))
        / (10n ** BigInt(config.token1Decimals));
}

function addAmounts(left, right) {
    return {
        amount0: left.amount0 + right.amount0,
        amount1: left.amount1 + right.amount1,
    };
}

function emptyAmounts() {
    return { amount0: 0n, amount1: 0n };
}

function liquidityForUsd(range, tick, usdAmount, observation, config) {
    if (usdAmount <= 0n) return 0n;
    const sampleLiquidity = 1_000_000_000_000n;
    const sampleAmounts = strategyAmountsAtTick(range.lower, range.upper, tick, sampleLiquidity);
    const sampleUsd = amountsUsdValue(sampleAmounts, observation, config);
    if (sampleUsd <= 0n) throw new Error('Cannot size target range from a zero-value sample');
    return (usdAmount * sampleLiquidity) / sampleUsd;
}

function requiredSwapNotionalUsd(assets, targetRange, tick, observation, config, executionCostBps) {
    const value0 = (assets.amount0 * BigInt(observation.price0))
        / (10n ** BigInt(config.token0Decimals));
    const value1 = (assets.amount1 * BigInt(observation.price1))
        / (10n ** BigInt(config.token1Decimals));
    const total = value0 + value1;
    if (total <= 0n) return { inputUsd: 0n, tokenIn: null, turnoverBps: 0 };

    const targetAmounts = strategyAmountsAtTick(targetRange.lower, targetRange.upper, tick, 1_000_000_000_000n);
    const targetValue0 = (targetAmounts.amount0 * BigInt(observation.price0))
        / (10n ** BigInt(config.token0Decimals));
    const targetValue1 = (targetAmounts.amount1 * BigInt(observation.price1))
        / (10n ** BigInt(config.token1Decimals));
    const targetTotal = targetValue0 + targetValue1;
    if (targetTotal <= 0n) throw new Error('Cannot derive target composition from a zero-value range');

    const cost = BigInt(executionCostBps);
    const bps = 10_000n;
    const value0Excess = value0 * targetTotal - total * targetValue0;
    const value1Excess = value1 * targetTotal - total * targetValue1;
    let numerator;
    let denominator;
    let tokenIn;
    if (value0Excess > 0n) {
        numerator = value0Excess * bps;
        denominator = targetTotal * bps - targetValue0 * cost;
        tokenIn = 0;
    } else if (value1Excess > 0n) {
        numerator = value1Excess * bps;
        denominator = targetTotal * bps - targetValue1 * cost;
        tokenIn = 1;
    } else {
        return { inputUsd: 0n, tokenIn: null, turnoverBps: 0 };
    }
    if (denominator <= 0n) throw new Error('Execution cost leaves no admissible target composition');
    const inputUsd = numerator / denominator;
    return {
        inputUsd,
        tokenIn,
        turnoverBps: positiveBps(inputUsd, total),
    };
}

function estimateSingleTickImpactBps(inputUsd, tokenIn, observation, config, poolFeeBps) {
    if (inputUsd <= 0n) return 0;
    const liquidity = BigInt(observation.activeLiquidity || 0);
    const sqrtPriceX96 = BigInt(observation.sqrtPriceX96 || 0);
    if (liquidity <= 0n || sqrtPriceX96 <= 0n) return 10_000;
    const tokenDecimals = tokenIn === 0 ? config.token0Decimals : config.token1Decimals;
    const tokenPrice = BigInt(tokenIn === 0 ? observation.price0 : observation.price1);
    if (tokenPrice <= 0n) return 10_000;
    const amountIn = (inputUsd * (10n ** BigInt(tokenDecimals))) / tokenPrice;
    const amountAfterFee = (amountIn * (BPS - BigInt(poolFeeBps))) / BPS;
    if (amountAfterFee <= 0n) return 0;
    let nextSqrtPriceX96;
    let impactNumerator;
    let impactDenominator;
    if (tokenIn === 0) {
        const liquidityQ96 = liquidity * Q96;
        nextSqrtPriceX96 = (liquidityQ96 * sqrtPriceX96)
            / (liquidityQ96 + amountAfterFee * sqrtPriceX96);
        impactNumerator = sqrtPriceX96 - nextSqrtPriceX96;
        impactDenominator = sqrtPriceX96;
    } else {
        nextSqrtPriceX96 = sqrtPriceX96 + (amountAfterFee * Q96) / liquidity;
        impactNumerator = nextSqrtPriceX96 - sqrtPriceX96;
        impactDenominator = nextSqrtPriceX96;
    }
    if (impactNumerator <= 0n || impactDenominator <= 0n) return 0;
    return Number((impactNumerator * BPS + impactDenominator - 1n) / impactDenominator);
}

function resolveEconomicAssumptions(dataset, overrides = {}) {
    const pool = resolveDatasetPoolEconomics(dataset);
    const integer = (value, label, fallback) => {
        const resolved = value === undefined ? fallback : value;
        if (!Number.isInteger(resolved) || resolved < 0 || resolved > 100_000) {
            throw new Error(`${label} must be a non-negative integer`);
        }
        return resolved;
    };
    return {
        poolFeePips: pool.poolFeePips,
        poolFeeBps: integer(overrides.poolFeeBps, 'poolFeeBps', pool.poolFeeBps),
        maxSlippageBps: integer(overrides.maxSlippageBps, 'maxSlippageBps', pool.maxSlippageBps),
        impactMultiplierBps: integer(overrides.impactMultiplierBps, 'impactMultiplierBps', 10_000),
        additionalAdverseExecutionBps: integer(
            overrides.additionalAdverseExecutionBps,
            'additionalAdverseExecutionBps',
            0,
        ),
        modelLiquidityDilution: overrides.modelLiquidityDilution !== false,
    };
}

function modeledSwapExecution(assets, targetRange, tick, observation, config, assumptions) {
    let effectiveCostBps = assumptions.poolFeeBps + assumptions.additionalAdverseExecutionBps;
    let swap;
    let costs;
    for (let iteration = 0; iteration < 12; iteration += 1) {
        swap = requiredSwapNotionalUsd(
            assets,
            targetRange,
            tick,
            observation,
            config,
            effectiveCostBps,
        );
        if (swap.inputUsd <= 0n) {
            costs = {
                impactBps: 0,
                feeCostUsd: 0n,
                impactCostUsd: 0n,
                adverseCostUsd: 0n,
                totalCostUsd: 0n,
                effectiveCostBps: 0,
            };
            break;
        }
        const rawImpactBps = estimateSingleTickImpactBps(
            swap.inputUsd,
            swap.tokenIn,
            observation,
            config,
            assumptions.poolFeeBps,
        );
        const impactBps = Math.trunc(
            (rawImpactBps * assumptions.impactMultiplierBps + 9_999) / 10_000,
        );
        const feeCostUsd = (swap.inputUsd * BigInt(assumptions.poolFeeBps)) / BPS;
        const afterFeeUsd = swap.inputUsd - feeCostUsd;
        const impactCostUsd = (afterFeeUsd * BigInt(impactBps)) / BPS;
        const adverseCostUsd = (
            afterFeeUsd * BigInt(assumptions.additionalAdverseExecutionBps)
        ) / BPS;
        const totalCostUsd = feeCostUsd + impactCostUsd + adverseCostUsd;
        const nextEffectiveCostBps = swap.inputUsd > 0n
            ? Number((totalCostUsd * BPS + swap.inputUsd - 1n) / swap.inputUsd)
            : 0;
        costs = {
            impactBps,
            feeCostUsd,
            impactCostUsd,
            adverseCostUsd,
            totalCostUsd,
            effectiveCostBps: nextEffectiveCostBps,
        };
        if (Math.abs(nextEffectiveCostBps - effectiveCostBps) <= 1) break;
        effectiveCostBps = nextEffectiveCostBps;
    }
    if (!swap || !costs) throw new Error('Swap execution model did not converge');
    return {
        ...swap,
        ...costs,
        exceedsSlippageGuard: costs.effectiveCostBps > assumptions.maxSlippageBps,
    };
}

function signedBps(numerator, denominator) {
    if (denominator <= 0n) return 0;
    return Number((numerator * 10_000n) / denominator);
}

function positiveBps(numerator, denominator) {
    if (numerator <= 0n || denominator <= 0n) return 0;
    return Number((numerator * 10_000n) / denominator);
}

function readPosition(decision) {
    if (!/^\d+$/.test(String(decision.appliedLiquidity || ''))) {
        throw new Error('Replay is missing appliedLiquidity; regenerate it with the current tooling');
    }
    return {
        lower: decision.appliedLower,
        upper: decision.appliedUpper,
        liquidity: BigInt(decision.appliedLiquidity),
    };
}

function rangeActionFrequency(decisions) {
    const timestamps = decisions.filter((decision) => (
        decision.action === ACTION.RANGE_REBALANCE || decision.action === ACTION.RANGE_AND_HEDGE
    )).map((decision) => decision.timestamp);
    const firstTimestamp = decisions[0]?.timestamp;
    const lastTimestamp = decisions.at(-1)?.timestamp;
    const durationSeconds = Number.isInteger(firstTimestamp) && Number.isInteger(lastTimestamp)
        ? Math.max(lastTimestamp - firstTimestamp, 0)
        : 0;
    let maximumInRolling24h = 0;
    let windowStart = 0;
    let minimumGapSeconds = null;
    for (let index = 0; index < timestamps.length; index += 1) {
        while (timestamps[index] - timestamps[windowStart] >= 86_400) windowStart += 1;
        maximumInRolling24h = Math.max(maximumInRolling24h, index - windowStart + 1);
        if (index > 0) {
            const gap = timestamps[index] - timestamps[index - 1];
            minimumGapSeconds = minimumGapSeconds === null ? gap : Math.min(minimumGapSeconds, gap);
        }
    }
    return {
        averageRangeActionsPerDayBps: durationSeconds > 0
            ? Math.trunc((timestamps.length * 86_400 * 10_000) / durationSeconds)
            : 0,
        maximumRangeActionsInRolling24h: maximumInRolling24h,
        minimumRangeActionGapSeconds: minimumGapSeconds,
    };
}

function isRangeConfirmedForWholeInterval(position, interval, previous, current) {
    if (!interval) return false;
    if (!(previous.spotTick > position.lower && previous.spotTick < position.upper)) return false;
    if (!(current.spotTick > position.lower && current.spotTick < position.upper)) return false;
    if ((interval.swaps || 0) === 0) return true;
    return Number.isInteger(interval.minSwapTick) && Number.isInteger(interval.maxSwapTick)
        && interval.minSwapTick > position.lower && interval.maxSwapTick < position.upper;
}

function gasCostUsd8(observation, gasUnits, config) {
    if (!gasUnits || !observation.baseFeePerGas) return 0n;
    const nativeCostWei = BigInt(observation.baseFeePerGas) * BigInt(gasUnits);
    // The current Arbitrum pools use WETH as token0/native-price reference. This is marked as an L2-only estimate.
    return (nativeCostWei * BigInt(observation.price0)) / (10n ** BigInt(config.token0Decimals));
}

function analyzeVariant(name, decisions, dataset, checkpointGas, rebalanceGas, economicOverrides = {}) {
    const { observations, eventIntervals, strategyConfig: config } = dataset;
    const economicAssumptions = resolveEconomicAssumptions(dataset, economicOverrides);
    if (!Array.isArray(decisions) || decisions.length !== observations.length) {
        throw new Error(`${name} replay length does not match observations`);
    }
    const firstPosition = readPosition(decisions[0]);
    const initialUsd = usdValue(firstPosition, observations[0].spotTick, observations[0], config);
    const initialDnNetEquity = decisions[0].dnNetEquityBaseAfter == null
        ? 0n
        : BigInt(decisions[0].dnNetEquityBaseAfter);
    const normalizationCapitalUsd = economicOverrides.normalizationCapitalUsd8 == null
        ? initialUsd + initialDnNetEquity
        : BigInt(economicOverrides.normalizationCapitalUsd8);
    if (normalizationCapitalUsd <= 0n) {
        throw new Error(`${name} normalization capital must be positive`);
    }
    const initialAmounts = strategyAmountsAtTick(
        firstPosition.lower,
        firstPosition.upper,
        observations[0].spotTick,
        firstPosition.liquidity,
    );
    let managedPosition = { ...firstPosition };
    const passivePosition = { ...firstPosition };
    let managedPendingFees = emptyAmounts();
    let passivePendingFees = emptyAmounts();
    let confirmedFeeUsd = 0n;
    let passiveConfirmedFeeUsd = 0n;
    let realizedLvrUsd = 0n;
    let passiveRealizedLvrUsd = 0n;
    let compoundedFeeUsd = 0n;
    let transitionCostUsd = 0n;
    let dexFeeCostUsd = 0n;
    let priceImpactCostUsd = 0n;
    let adverseExecutionCostUsd = 0n;
    let swapNotionalUsd = 0n;
    let swapTurnoverBpsTotal = 0;
    let autoCompoundCycles = 0;
    let cumulativeDecisionTransitionPenaltyBps = 0;
    let checkpointGasUsd = gasCostUsd8(observations[0], checkpointGas, config);
    let rebalanceGasUsd = 0n;
    let confirmedIntervals = 0;
    let ambiguousIntervals = 0;
    let activeSwapIntervals = 0;
    let peakEquity = initialUsd;
    let maxDrawdownBps = 0;
    let maximumModeledImpactBps = 0;
    let maximumModeledExecutionLossBps = 0;
    let slippageGuardBreaches = 0;

    for (let index = 1; index < observations.length; index += 1) {
        const previous = observations[index - 1];
        const current = observations[index];
        const interval = eventIntervals[index - 1];
        const intervalPosition = managedPosition;
        realizedLvrUsd += intervalLvrUsd(intervalPosition, previous, current, config);
        passiveRealizedLvrUsd += intervalLvrUsd(passivePosition, previous, current, config);
        if ((interval?.swaps || 0) > 0) activeSwapIntervals += 1;
        if (isRangeConfirmedForWholeInterval(intervalPosition, interval, previous, current)) {
            confirmedIntervals += 1;
            const fees = feeAmountsForConfirmedInterval(
                intervalPosition,
                previous,
                current,
                economicAssumptions.modelLiquidityDilution,
            );
            managedPendingFees = addAmounts(managedPendingFees, fees);
            confirmedFeeUsd += amountsUsdValue(fees, current, config);
        } else {
            ambiguousIntervals += 1;
        }

        if (isRangeConfirmedForWholeInterval(passivePosition, interval, previous, current)) {
            const fees = feeAmountsForConfirmedInterval(
                passivePosition,
                previous,
                current,
                economicAssumptions.modelLiquidityDilution,
            );
            passivePendingFees = addAmounts(passivePendingFees, fees);
            passiveConfirmedFeeUsd += amountsUsdValue(fees, current, config);
        }

        const action = decisions[index].action;
        if (action === ACTION.RANGE_REBALANCE || action === ACTION.RANGE_AND_HEDGE) {
            const decisionPenalty = Number.isInteger(decisions[index].transitionCostBps)
                ? Math.max(decisions[index].transitionCostBps, 0)
                : config.transitionCostBps;
            cumulativeDecisionTransitionPenaltyBps += decisionPenalty;
            const positionAmounts = strategyAmountsAtTick(
                managedPosition.lower,
                managedPosition.upper,
                current.spotTick,
                managedPosition.liquidity,
            );
            const dnCapitalDetail = decisions[index].dnExecutionDetail;
            const capitalReallocated = config.profile === 'DELTA_NEUTRAL'
                && decisions[index].dnExecutionFeasible === true
                && dnCapitalDetail?.reason === 'RANGE_CAPITAL_REALLOCATED'
                && dnCapitalDetail.availableAmount0 != null
                && dnCapitalDetail.availableAmount1 != null;
            const availableAssets = addAmounts(
                capitalReallocated
                    ? {
                        amount0: BigInt(dnCapitalDetail.availableAmount0),
                        amount1: BigInt(dnCapitalDetail.availableAmount1),
                    }
                    : positionAmounts,
                managedPendingFees,
            );
            const preExecutionUsd = amountsUsdValue(availableAssets, current, config);
            const targetRange = {
                lower: decisions[index].appliedLower,
                upper: decisions[index].appliedUpper,
            };
            const swap = modeledSwapExecution(
                availableAssets,
                targetRange,
                current.spotTick,
                current,
                config,
                economicAssumptions,
            );
            const executionCostUsd = swap.totalCostUsd;
            if (executionCostUsd >= preExecutionUsd) throw new Error('Rebalance execution consumes the portfolio');
            const pendingFeeUsd = amountsUsdValue(managedPendingFees, current, config);
            if (pendingFeeUsd > 0n) {
                compoundedFeeUsd += pendingFeeUsd;
                autoCompoundCycles += 1;
            }
            transitionCostUsd += executionCostUsd;
            dexFeeCostUsd += swap.feeCostUsd;
            priceImpactCostUsd += swap.impactCostUsd;
            adverseExecutionCostUsd += swap.adverseCostUsd;
            swapNotionalUsd += swap.inputUsd;
            swapTurnoverBpsTotal += swap.turnoverBps;
            maximumModeledImpactBps = Math.max(maximumModeledImpactBps, swap.impactBps);
            maximumModeledExecutionLossBps = Math.max(
                maximumModeledExecutionLossBps,
                swap.effectiveCostBps,
            );
            if (swap.exceedsSlippageGuard) slippageGuardBreaches += 1;
            managedPosition = {
                ...targetRange,
                liquidity: liquidityForUsd(
                    targetRange,
                    current.spotTick,
                    preExecutionUsd - executionCostUsd,
                    current,
                    config,
                ),
            };
            managedPendingFees = emptyAmounts();
            rebalanceGasUsd += gasCostUsd8(current, rebalanceGas, config);
        }
        checkpointGasUsd += gasCostUsd8(current, checkpointGas, config);

        const equity = usdValue(managedPosition, current.spotTick, current, config)
            + amountsUsdValue(managedPendingFees, current, config);
        if (equity > peakEquity) peakEquity = equity;
        else if (peakEquity > 0n) {
            maxDrawdownBps = Math.max(maxDrawdownBps, positiveBps(peakEquity - equity, peakEquity));
        }
    }

    const finalObservation = observations.at(-1);
    const finalLpUsd = usdValue(managedPosition, finalObservation.spotTick, finalObservation, config);
    const finalPendingFeeUsd = amountsUsdValue(managedPendingFees, finalObservation, config);
    const finalManagedUsd = finalLpUsd + finalPendingFeeUsd;
    const finalPassiveLpUsd = usdValue(
        passivePosition,
        finalObservation.spotTick,
        finalObservation,
        config,
    );
    const finalPassivePendingFeeUsd = amountsUsdValue(passivePendingFees, finalObservation, config);
    const finalPassiveUsd = finalPassiveLpUsd + finalPassivePendingFeeUsd;
    const holdUsd = (initialAmounts.amount0 * BigInt(finalObservation.price0)) / (10n ** BigInt(config.token0Decimals))
        + (initialAmounts.amount1 * BigInt(finalObservation.price1)) / (10n ** BigInt(config.token1Decimals));
    const netBeforeOperationalGas = finalManagedUsd;
    const estimatedOperationalGasUsd = checkpointGasUsd + rebalanceGasUsd;
    const netAfterEstimatedOperationalGas = netBeforeOperationalGas - estimatedOperationalGasUsd;
    const rebalances = decisions.filter((decision) => (
        decision.action === ACTION.RANGE_REBALANCE || decision.action === ACTION.RANGE_AND_HEDGE
    )).length;
    const frequency = rangeActionFrequency(decisions);
    const appliedRangeWidths = decisions.map((decision) => (
        decision.appliedUpper - decision.appliedLower
    )).filter((width) => Number.isInteger(width) && width > 0);
    const averageAppliedRangeWidthTicks = appliedRangeWidths.length > 0
        ? Math.trunc(
            appliedRangeWidths.reduce((sum, width) => sum + width, 0)
                / appliedRangeWidths.length,
        )
        : 0;

    return {
        observations: observations.length,
        intervalCount: Math.max(observations.length - 1, 0),
        confirmedInRangeIntervals: confirmedIntervals,
        ambiguousOrBoundaryCrossingIntervals: ambiguousIntervals,
        activeSwapIntervals,
        confirmedIntervalCoverageBps: observations.length > 1
            ? Math.trunc((confirmedIntervals * 10_000) / (observations.length - 1))
            : 0,
        rebalances,
        ...frequency,
        averageAppliedRangeWidthTicks,
        minimumAppliedRangeWidthTicks: appliedRangeWidths.length > 0
            ? Math.min(...appliedRangeWidths)
            : 0,
        maximumAppliedRangeWidthTicks: appliedRangeWidths.length > 0
            ? Math.max(...appliedRangeWidths)
            : 0,
        initialPortfolioUsd8: initialUsd.toString(),
        normalizationCapitalUsd8: normalizationCapitalUsd.toString(),
        finalLpPortfolioUsd8: finalLpUsd.toString(),
        finalUncollectedFeesUsd8: finalPendingFeeUsd.toString(),
        finalManagedPortfolioUsd8: finalManagedUsd.toString(),
        initialHoldAtEndUsd8: holdUsd.toString(),
        confirmedShadowFeesUsd8: confirmedFeeUsd.toString(),
        passiveConfirmedShadowFeesUsd8: passiveConfirmedFeeUsd.toString(),
        realizedLvrUsd8: realizedLvrUsd.toString(),
        passiveRealizedLvrUsd8: passiveRealizedLvrUsd.toString(),
        compoundedShadowFeesUsd8: compoundedFeeUsd.toString(),
        autoCompoundCycles,
        swapNotionalUsd8: swapNotionalUsd.toString(),
        averageSwapTurnoverBps: rebalances > 0 ? Math.trunc(swapTurnoverBpsTotal / rebalances) : 0,
        poolFeePips: economicAssumptions.poolFeePips,
        poolFeeBpsOnSwappedNotional: economicAssumptions.poolFeeBps,
        impactMultiplierBps: economicAssumptions.impactMultiplierBps,
        additionalAdverseExecutionBps: economicAssumptions.additionalAdverseExecutionBps,
        modeledDexFeeCostUsd8: dexFeeCostUsd.toString(),
        modeledPriceImpactCostUsd8: priceImpactCostUsd.toString(),
        modeledAdverseExecutionCostUsd8: adverseExecutionCostUsd.toString(),
        maximumModeledImpactBps,
        maximumModeledExecutionLossBps,
        slippageGuardBreaches,
        modeledTransitionCostUsd8: transitionCostUsd.toString(),
        cumulativeDecisionTransitionPenaltyBps,
        estimatedOperationalGasUsd8: estimatedOperationalGasUsd.toString(),
        netBeforeOperationalGasUsd8: netBeforeOperationalGas.toString(),
        netAfterEstimatedOperationalGasUsd8: netAfterEstimatedOperationalGas.toString(),
        grossLpReturnBps: signedBps(finalLpUsd - initialUsd, initialUsd),
        confirmedFeeReturnBps: positiveBps(confirmedFeeUsd, normalizationCapitalUsd),
        passiveConfirmedFeeReturnBps: positiveBps(passiveConfirmedFeeUsd, normalizationCapitalUsd),
        modeledTransitionCostBpsOnInitialCapital: positiveBps(transitionCostUsd, normalizationCapitalUsd),
        feeFrictionSurplusBps: signedBps(
            confirmedFeeUsd - transitionCostUsd,
            normalizationCapitalUsd,
        ),
        rangeEfficiencyReturnBps: signedBps(
            confirmedFeeUsd - transitionCostUsd,
            normalizationCapitalUsd,
        ),
        lvrCostBps: positiveBps(realizedLvrUsd, normalizationCapitalUsd),
        passiveLvrCostBps: positiveBps(passiveRealizedLvrUsd, normalizationCapitalUsd),
        lvrAdjustedRangeEfficiencyBps: signedBps(
            confirmedFeeUsd - transitionCostUsd - realizedLvrUsd,
            normalizationCapitalUsd,
        ),
        passiveLvrAdjustedRangeEfficiencyBps: signedBps(
            passiveConfirmedFeeUsd - passiveRealizedLvrUsd,
            normalizationCapitalUsd,
        ),
        netReturnBeforeOperationalGasBps: signedBps(netBeforeOperationalGas - initialUsd, initialUsd),
        netReturnAfterEstimatedOperationalGasBps: signedBps(
            netAfterEstimatedOperationalGas - initialUsd,
            initialUsd,
        ),
        holdReturnBps: signedBps(holdUsd - initialUsd, initialUsd),
        passiveLpReturnBps: signedBps(finalPassiveLpUsd - initialUsd, initialUsd),
        passiveNetReturnBps: signedBps(finalPassiveUsd - initialUsd, initialUsd),
        managementAlphaBps: signedBps(finalManagedUsd - finalPassiveUsd, initialUsd),
        managedVsHoldBps: signedBps(finalManagedUsd - holdUsd, initialUsd),
        maxObservedShadowDrawdownBps: maxDrawdownBps,
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const { payload: dataset, resolved: datasetPath } = readVerifiedDataset(requireString(args, 'dataset'));
    const { payload: replay, resolved: replayPath } = readVerifiedReplay(requireString(args, 'replay'), dataset);
    if (!Array.isArray(dataset.eventIntervals) || dataset.eventIntervals.length !== dataset.observations.length - 1) {
        throw new Error('Economic analysis requires complete interval event summaries');
    }
    const checkpointGas = parseNonNegativeInteger(args['checkpoint-gas'], '--checkpoint-gas');
    const rebalanceGas = parseNonNegativeInteger(args['rebalance-gas'], '--rebalance-gas');
    const economicAssumptions = resolveEconomicAssumptions(dataset, {
        impactMultiplierBps: parseNonNegativeInteger(
            args['impact-multiplier-bps'],
            '--impact-multiplier-bps',
            10_000,
        ),
        additionalAdverseExecutionBps: parseNonNegativeInteger(
            args['additional-adverse-execution-bps'],
            '--additional-adverse-execution-bps',
            0,
        ),
    });
    const variants = Object.fromEntries(Object.entries(replay.decisions).map(([name, decisions]) => [
        name,
        analyzeVariant(name, decisions, dataset, checkpointGas, rebalanceGas, economicAssumptions),
    ]));
    const hybrid = variants.hybrid;
    if (!hybrid) throw new Error('Replay does not contain the hybrid variant');
    const comparisons = Object.fromEntries(Object.entries(variants)
        .filter(([name]) => name !== 'hybrid')
        .map(([name, metrics]) => [name, {
            netReturnDeltaBps: hybrid.netReturnBeforeOperationalGasBps - metrics.netReturnBeforeOperationalGasBps,
            drawdownDeltaBps: hybrid.maxObservedShadowDrawdownBps - metrics.maxObservedShadowDrawdownBps,
            rebalanceDelta: hybrid.rebalances - metrics.rebalances,
            confirmedFeeReturnDeltaBps: hybrid.confirmedFeeReturnBps - metrics.confirmedFeeReturnBps,
        }]));

    const report = {
        schema: 'liquidhub.range-strategy-historical-economics.v2',
        generatedAt: new Date().toISOString(),
        dataset: {
            path: datasetPath,
            observationsSha256: dataset.integrity.observationsSha256,
            eventIntervalsSha256: dataset.integrity.eventIntervalsSha256,
            fromTimestamp: dataset.source.fromTimestamp,
            toTimestamp: dataset.source.toTimestamp,
            profile: dataset.strategyConfig.profile,
        },
        replay: {
            path: replayPath,
            payloadSha256: replay.integrity.payloadSha256,
            role: replay.dataset.role,
        },
        methodology: {
            noLookAhead: true,
            objective: 'direction-neutral range-management alpha versus the same initial LP range left passive',
            counterfactualPoolImpact: 'single-tick Uniswap V3 impact estimated from the actual composition turnover and historical active liquidity, with an explicit multiplier for sensitivity',
            feeMethod: 'feeGrowthGlobal delta only when every observed swap tick and both interval endpoints stay strictly inside the hypothetical range; ambiguous intervals receive zero fees',
            transitionCostMethod: 'the on-chain pool fee plus modeled price impact are applied only to the USD notional actually converted to reach the next range composition; max slippage is a guard, never an assumed cost',
            feeCommissionMethod: 'Liquid Hub commission is excluded by design, as are keeper bounties and gas, from range-efficiency selection',
            liquidityDilutionMethod: 'historical fee growth is diluted by the hypothetical Liquid Hub active liquidity so larger modeled positions do not receive impossible linear fee growth',
            autoCompoundMethod: 'all confirmed pending LP fees are added to managed capital at each range rebalance; final pending fees remain claimable',
            lvrMethod: 'direction-neutral interval LVR compares each LP interval with holding that exact interval-start token composition; it captures adverse selection without scoring ETH direction',
            passiveBenchmarkMethod: 'same starting range, liquidity and market path; no rebalance, no execution friction, gross confirmed LP fees included',
            operationalGasMethod: checkpointGas || rebalanceGas
                ? 'L2 block baseFee times supplied measured gas; excludes Arbitrum L1 data fee and is reported separately'
                : 'not included until fork-measured gas is supplied',
            exactEconomicEvidence: false,
            limitation: 'This is a direction-neutral shadow analysis. Fee coverage is conservative; exact multi-tick impact and Aave transactions still require transaction-level archive-fork quotes.',
        },
        economicAssumptions,
        gasInputs: { checkpointGas, rebalanceGas },
        variants,
        hybridComparisons: comparisons,
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, `${dataset.source.poolName}-historical-economics-${Date.now()}.json`);
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`Historical economic analysis written: ${written}\n`);
    process.stdout.write('Method: gross LP fees minus actual composition turnover cost, compared with the same LP left passive.\n');
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Historical economic analysis failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    analyzeVariant,
    amountsUsdValue,
    feeAmountsForConfirmedInterval,
    feeValueForConfirmedInterval,
    intervalLvrUsd,
    isRangeConfirmedForWholeInterval,
    liquidityForUsd,
    modeledSwapExecution,
    rangeActionFrequency,
    readVerifiedReplay,
    requiredSwapNotionalUsd,
    resolveEconomicAssumptions,
    estimateSingleTickImpactBps,
};

#!/usr/bin/env node
'use strict';

const path = require('node:path');
const {
    ACTION,
    alignedRange,
    checkpointEngine,
    legacyRange,
    liquidityForValue1,
    makeEngineState,
    makeLegacyState,
    positionValue1,
    SAMPLE_LIQUIDITY,
} = require('./model');
const {
    DATA_ROOT,
    atomicWriteJson,
    parseArgs,
    readVerifiedDataset,
    requireString,
    sha256,
} = require('./io');

function readJson(filePath) {
    return JSON.parse(require('node:fs').readFileSync(path.resolve(filePath), 'utf8'));
}

function buildDnContext(
    observation,
    source,
    token0Decimals = source?.token0Decimals,
    token1Decimals = source?.token1Decimals,
) {
    if (!source) return null;
    const required = [
        'collateralBase', 'debtBase', 'healthFactorBps', 'availableBorrowsBase', 'effectiveShortToken0',
        'hedgeTargetBps', 'adjustThresholdBps', 'hfRepairTriggerBps', 'liquidationThresholdBps',
        'reserveHfTargetBps', 'swapSlippageBps', 'criticalHedgeBps',
        'cooldownSeconds', 'lastAdjustmentAt',
    ];
    for (const key of required) {
        if (source[key] === undefined) throw new Error(`DN context is missing ${key}`);
    }
    if (!Number.isInteger(token0Decimals) || token0Decimals < 0 || token0Decimals > 255) {
        throw new Error('DN context is missing a valid token0Decimals value');
    }
    if (!Number.isInteger(token1Decimals) || token1Decimals < 0 || token1Decimals > 255) {
        throw new Error('DN context is missing a valid token1Decimals value');
    }
    for (const key of ['price0', 'price1']) {
        try {
            if (BigInt(observation[key]) <= 0n) throw new Error('non-positive');
        } catch {
            throw new Error(`DN context is missing a valid ${key} value`);
        }
    }
    return {
        ...source,
        configured: true,
        price0: observation.price0,
        price1: observation.price1,
        token0Decimals,
        token1Decimals,
        variableBorrowRateRay: observation.aaveVariableBorrowRateRay || source.variableBorrowRateRay,
    };
}

function makePosition(range, tick, value1 = null) {
    const liquidity = value1 === null
        ? SAMPLE_LIQUIDITY
        : liquidityForValue1(range.lower, range.upper, tick, value1);
    return { lower: range.lower, upper: range.upper, liquidity };
}

function makeVariant(name, kind, state = null) {
    return {
        name,
        kind,
        state,
        position: null,
        observations: 0,
        inRangeObservations: 0,
        outOfRangeObservations: 0,
        rebalances: 0,
        hedgeOnlyActions: 0,
        hfRepairs: 0,
        reasons: {},
        decisions: [],
    };
}

function recordReason(variant, reason) {
    variant.reasons[reason] = (variant.reasons[reason] || 0) + 1;
}

function applyRange(variant, range, observation, initialValue1) {
    const value = variant.position
        ? positionValue1(variant.position, observation.spotTick)
        : initialValue1;
    variant.position = makePosition(range, observation.spotTick, value);
}

function classifyRegimes(observations, eventIntervals) {
    const coverage = {
        bull: false,
        bear: false,
        range: false,
        highVolatility: false,
        lowVolatility: false,
        highFees: false,
        lowFees: false,
        shock: false,
    };
    const swapCounts = eventIntervals.map((item) => item.swaps || 0).sort((a, b) => a - b);
    const medianSwaps = swapCounts.length ? swapCounts[Math.floor(swapCounts.length / 2)] : 0;
    let windowStart = 0;
    for (let i = 1; i < observations.length; i += 1) {
        const current = observations[i];
        const delta = current.spotTick - observations[i - 1].spotTick;
        const absolute = Math.abs(delta);
        if (absolute >= 250) coverage.highVolatility = true;
        if (absolute <= 20) coverage.lowVolatility = true;
        if (absolute >= 600) coverage.shock = true;
        while (current.timestamp - observations[windowStart].timestamp > 86_400) windowStart += 1;
        const dailyMove = current.spotTick - observations[windowStart].spotTick;
        if (dailyMove >= 300) coverage.bull = true;
        else if (dailyMove <= -300) coverage.bear = true;
        else if (Math.abs(dailyMove) <= 100) coverage.range = true;
        const swaps = eventIntervals[i - 1]?.swaps || 0;
        if (swaps > medianSwaps) coverage.highFees = true;
        if (swaps <= medianSwaps) coverage.lowFees = true;
    }
    return { coverage, medianIntervalSwapCount: medianSwaps };
}

function summarizeWalkForward(variants, observations, folds = 5) {
    const size = Math.max(1, Math.floor(observations.length / folds));
    return Array.from({ length: folds }, (_, index) => {
        const from = index * size;
        const to = index === folds - 1 ? observations.length : Math.min(observations.length, (index + 1) * size);
        return {
            index,
            fromTimestamp: observations[from]?.timestamp || null,
            toTimestamp: observations[to - 1]?.timestamp || null,
            variants: Object.fromEntries(variants.map((variant) => {
                const decisions = variant.decisions.slice(from, to);
                return [variant.name, {
                    observations: decisions.length,
                    inRange: decisions.filter((item) => item.inRange).length,
                    rangeRebalances: decisions.filter((item) => (
                        item.action === ACTION.RANGE_REBALANCE || item.action === ACTION.RANGE_AND_HEDGE
                    )).length,
                    noActions: decisions.filter((item) => item.action === ACTION.NO_ACTION).length,
                }];
            })),
        };
    }).filter((fold) => fold.fromTimestamp !== null);
}

function summarizeVariant(variant) {
    return {
        observations: variant.observations,
        inRangeObservations: variant.inRangeObservations,
        outOfRangeObservations: variant.outOfRangeObservations,
        timeInRangeBps: variant.observations
            ? Math.trunc((variant.inRangeObservations * 10_000) / variant.observations)
            : 0,
        rebalances: variant.rebalances,
        hedgeOnlyActions: variant.hedgeOnlyActions,
        hfRepairs: variant.hfRepairs,
        reasons: variant.reasons,
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const datasetPath = requireString(args, 'dataset');
    const { payload: dataset, resolved } = readVerifiedDataset(datasetPath);
    if (dataset.observations.length < 3) throw new Error('Dataset is too short for replay');
    const config = dataset.strategyConfig;
    const dnSource = config.profile === 'DELTA_NEUTRAL'
        ? readJson(requireString(args, 'dn-context'))
        : null;
    if (dnSource && dnSource.schema !== 'liquidhub.range-strategy-dn-context.v1') {
        throw new Error('Unsupported DN context schema');
    }

    const variants = [
        makeVariant('legacy-high-low', 'legacy', makeLegacyState(
            typeof args['legacy-config'] === 'string' ? readJson(args['legacy-config']) : {},
        )),
        makeVariant('fixed-narrow', 'fixed-narrow'),
        makeVariant('fixed-wide', 'fixed-wide'),
        makeVariant('analytical-only', 'engine', makeEngineState(config, 'ANALYTIC_ONLY')),
        makeVariant('hybrid', 'engine', makeEngineState(config, 'HYBRID')),
    ];
    let initialValue1 = null;
    for (let index = 0; index < dataset.observations.length; index += 1) {
        const sourceObservation = dataset.observations[index];
        const observation = {
            ...sourceObservation,
            dn: buildDnContext(
                sourceObservation,
                dnSource,
                config.token0Decimals,
                config.token1Decimals,
            ),
        };
        if (index === 0) {
            const reference = alignedRange(
                observation.spotTick,
                config.fallbackRangeDownTicks,
                config.fallbackRangeUpTicks,
                config.tickSpacing,
            );
            initialValue1 = positionValue1(makePosition(reference, observation.spotTick), observation.spotTick);
        }
        for (const variant of variants) {
            const previousRange = variant.position
                ? { lower: variant.position.lower, upper: variant.position.upper }
                : null;
            const inRangeBeforeDecision = variant.position
                ? observation.spotTick > variant.position.lower && observation.spotTick < variant.position.upper
                : true;
            let action = ACTION.NO_ACTION;
            let reason = 'FIXED_RANGE';
            let target = variant.position;
            let detail = {};
            if (variant.kind === 'legacy') {
                target = legacyRange(variant.state, observation, config.tickSpacing);
                const inRange = Boolean(
                    variant.position
                    && observation.spotTick > variant.position.lower
                    && observation.spotTick < variant.position.upper
                );
                if (!variant.position) reason = 'INITIAL_MINT_REQUIRED';
                else if (!inRange) {
                    action = config.profile === 'DELTA_NEUTRAL' ? ACTION.RANGE_AND_HEDGE : ACTION.RANGE_REBALANCE;
                    reason = 'LEGACY_OUT_OF_RANGE';
                } else reason = 'LEGACY_IN_RANGE';
            } else if (variant.kind === 'fixed-narrow') {
                target = alignedRange(
                    observation.spotTick,
                    config.minHalfRangeTicks,
                    config.minHalfRangeTicks,
                    config.tickSpacing,
                );
            } else if (variant.kind === 'fixed-wide') {
                target = alignedRange(
                    observation.spotTick,
                    config.maxHalfRangeTicks,
                    config.maxHalfRangeTicks,
                    config.tickSpacing,
                );
            } else {
                const checkpoint = checkpointEngine(variant.state, observation, variant.position);
                action = checkpoint.decision.action;
                reason = checkpoint.decision.reason;
                target = {
                    lower: checkpoint.decision.targetTickLower,
                    upper: checkpoint.decision.targetTickUpper,
                };
                detail = {
                    edgeBps: checkpoint.decision.edgeBps,
                    thresholdBps: checkpoint.decision.thresholdBps,
                    targetScoreBps: checkpoint.decision.targetScoreBps,
                    expectedFeesBps: checkpoint.decision.expectedFeesBps || 0,
                    riskPenaltyBps: checkpoint.decision.riskPenaltyBps || 0,
                    uncertaintyBps: checkpoint.market.uncertaintyBps,
                    learningInfluenceBps: checkpoint.decision.learningInfluenceBps,
                    weights: checkpoint.weights,
                };
            }
            if (!variant.position) {
                if (!target || target.lower >= target.upper) throw new Error(`${variant.name} produced no initial range`);
                applyRange(variant, target, observation, initialValue1);
            } else if (action === ACTION.RANGE_REBALANCE || action === ACTION.RANGE_AND_HEDGE) {
                applyRange(variant, target, observation, initialValue1);
                variant.rebalances += 1;
                if (variant.state?.lastRebalanceTime !== undefined) variant.state.lastRebalanceTime = observation.timestamp;
            } else if (action === ACTION.HEDGE_ONLY) variant.hedgeOnlyActions += 1;
            else if (action === ACTION.HF_REPAIR) variant.hfRepairs += 1;

            variant.observations += 1;
            if (inRangeBeforeDecision) variant.inRangeObservations += 1;
            else variant.outOfRangeObservations += 1;
            recordReason(variant, reason);
            variant.decisions.push({
                timestamp: observation.timestamp,
                blockNumber: observation.blockNumber,
                spotTick: observation.spotTick,
                currentLower: previousRange?.lower ?? variant.position.lower,
                currentUpper: previousRange?.upper ?? variant.position.upper,
                targetLower: target?.lower ?? variant.position.lower,
                targetUpper: target?.upper ?? variant.position.upper,
                appliedLower: variant.position.lower,
                appliedUpper: variant.position.upper,
                appliedLiquidity: variant.position.liquidity.toString(),
                inRange: inRangeBeforeDecision,
                action,
                reason,
                ...detail,
            });
        }
    }
    const regimes = classifyRegimes(dataset.observations, dataset.eventIntervals || []);
    const report = {
        schema: 'liquidhub.range-strategy-decision-replay.v1',
        generatedAt: new Date().toISOString(),
        dataset: {
            path: resolved,
            observationsSha256: dataset.integrity.observationsSha256,
            observationCount: dataset.observations.length,
            chainId: dataset.source.chainId,
            poolAddress: dataset.source.poolAddress,
            fromTimestamp: dataset.source.fromTimestamp,
            toTimestamp: dataset.source.toTimestamp,
            role: typeof args.role === 'string' ? args.role : 'calibration',
        },
        model: {
            noLookAhead: true,
            fixedPointMirrorVector: 'RANGE_STRATEGY_MIRROR_VECTOR_V1',
            hybridLearningActive: config.learningInfluenceBps > 0,
            economicMetrics: {
                available: false,
                reason: 'Counterfactual Uniswap tick initialization and crossing state require an exact fork or swap simulator; global fee growth is not reported as position PnL.',
            },
            dnContext: dnSource ? { source: dnSource.source || 'provided', exact: dnSource.exact === true } : null,
        },
        regimes,
        summaries: Object.fromEntries(variants.map((variant) => [variant.name, summarizeVariant(variant)])),
        walkForward: summarizeWalkForward(variants, dataset.observations),
        decisions: Object.fromEntries(variants.map((variant) => [variant.name, variant.decisions])),
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, `${dataset.source.poolName || 'pool'}-decision-replay-${Date.now()}.json`);
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`Decision replay written: ${written}\n`);
    process.stdout.write('Exact fork/simulator evidence is still needed to complete the public-opening evidence file.\n');
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Range strategy replay failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    buildDnContext,
    classifyRegimes,
    summarizeVariant,
    summarizeWalkForward,
};

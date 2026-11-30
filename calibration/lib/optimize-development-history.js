#!/usr/bin/env node
'use strict';

const path = require('node:path');
const os = require('node:os');
const {
    Worker,
    isMainThread,
    parentPort,
    workerData,
} = require('node:worker_threads');
const { analyzeVariant } = require('./analyze-historical-economics');
const {
    publicConfig,
    referenceInitialPositionValue1,
    simulateHybrid,
} = require('./calibrate-history');
const { fixedRangeDecisions } = require('./validate-calibration');
const {
    DATA_ROOT,
    atomicWriteJson,
    loadPoolEnvironment,
    parseArgs,
    parseStrategyConfig,
    readVerifiedDataset,
    resolveDatasetPoolEconomics,
    sha256,
} = require('./io');
const {
    DEFAULT_LIQUIDITY_SHARE_BPS,
    FIXED_RANGE_BENCHMARKS,
    WIDE_FIXED_RANGE_BENCHMARKS,
    benchmarksForProfile,
} = require('./optimization-constants');

const DEVELOPMENT_FREQUENCY_DIAGNOSTICS = Object.freeze({
    maximumAverageRangeActionsPerDayBps: 10_000,
    maximumRangeActionsInRolling24h: 2,
});

function completePublicConfig(config) {
    return {
        ...publicConfig(config),
        ...(config.profile === 'STABLE' ? { profile: 'STABLE' } : {}),
        tailRiskBps: config.tailRiskBps,
        learningInfluenceBps: config.learningInfluenceBps,
        maxCenterMoveBps: config.maxCenterMoveBps,
        maxWidthChangeBps: config.maxWidthChangeBps,
    };
}

function candidateKey(config) {
    return sha256(completePublicConfig(config));
}

function aggregateMetrics(periodMetrics, currentPeriodMetrics, benchmarkContext) {
    const alphas = periodMetrics.map((metrics) => metrics.managementAlphaBps);
    const currentAlphas = currentPeriodMetrics.map((metrics) => metrics.managementAlphaBps);
    const feeFrictionSurpluses = periodMetrics.map((metrics) => metrics.feeFrictionSurplusBps);
    const lvrAdjustedSurpluses = periodMetrics.map(
        (metrics) => metrics.lvrAdjustedRangeEfficiencyBps,
    );
    const currentFeeFrictionSurpluses = currentPeriodMetrics.map(
        (metrics) => metrics.feeFrictionSurplusBps,
    );
    const currentLvrAdjustedSurpluses = currentPeriodMetrics.map(
        (metrics) => metrics.lvrAdjustedRangeEfficiencyBps,
    );
    const wideFixedAlphas = feeFrictionSurpluses.map(
        (value, index) => value - benchmarkContext.bestWideFeeByPeriod[index].feeFrictionSurplusBps,
    );
    const bestFixedAlphas = feeFrictionSurpluses.map(
        (value, index) => value - benchmarkContext.bestAnyFeeByPeriod[index].feeFrictionSurplusBps,
    );
    const wideFixedLvrAlphas = lvrAdjustedSurpluses.map(
        (value, index) => (
            value - benchmarkContext.bestWideLvrByPeriod[index].lvrAdjustedRangeEfficiencyBps
        ),
    );
    const bestFixedLvrAlphas = lvrAdjustedSurpluses.map(
        (value, index) => (
            value - benchmarkContext.bestAnyLvrByPeriod[index].lvrAdjustedRangeEfficiencyBps
        ),
    );
    const rebalances = periodMetrics.map((metrics) => metrics.rebalances);
    const improvesCurrentInEveryPeriod = feeFrictionSurpluses.every(
        (value, index) => value > currentFeeFrictionSurpluses[index],
    );
    const outperformsWideFixedInEveryPeriod = wideFixedAlphas.every((value) => value > 0);
    const outperformsWideFixedAfterLvrInEveryPeriod = wideFixedLvrAlphas.every(
        (value) => value > 0,
    );
    const positiveFeeFrictionSurplusInEveryPeriod = feeFrictionSurpluses.every((value) => value > 0);
    const rangeActivityObserved = rebalances.some((value) => value > 0);
    const rangeChurnWithinDailyAverage = periodMetrics.every((metrics) => (
        metrics.averageRangeActionsPerDayBps
            <= DEVELOPMENT_FREQUENCY_DIAGNOSTICS.maximumAverageRangeActionsPerDayBps
    ));
    const rangeBurstsWithinSanityLimit = periodMetrics.every((metrics) => (
        metrics.maximumRangeActionsInRolling24h
            <= DEVELOPMENT_FREQUENCY_DIAGNOSTICS.maximumRangeActionsInRolling24h
    ));
    const respectsExecutionGuardInEveryPeriod = periodMetrics.every(
        (metrics) => metrics.slippageGuardBreaches === 0,
    );
    const improvesCurrentAfterLvrInEveryPeriod = lvrAdjustedSurpluses.every(
        (value, index) => value > currentLvrAdjustedSurpluses[index],
    );
    const qualifiesRangeEfficiency = outperformsWideFixedInEveryPeriod
        && positiveFeeFrictionSurplusInEveryPeriod
        && respectsExecutionGuardInEveryPeriod;
    return {
        worstPeriodFeeEfficiencyAlphaVsWideBps: Math.min(...wideFixedAlphas),
        meanPeriodFeeEfficiencyAlphaVsWideBps: Math.trunc(
            wideFixedAlphas.reduce((sum, value) => sum + value, 0) / wideFixedAlphas.length,
        ),
        worstPeriodFeeEfficiencyAlphaVsBestFixedBps: Math.min(...bestFixedAlphas),
        worstPeriodLvrAdjustedAlphaVsWideBps: Math.min(...wideFixedLvrAlphas),
        meanPeriodLvrAdjustedAlphaVsWideBps: Math.trunc(
            wideFixedLvrAlphas.reduce((sum, value) => sum + value, 0)
                / wideFixedLvrAlphas.length,
        ),
        worstPeriodLvrAdjustedAlphaVsBestFixedBps: Math.min(...bestFixedLvrAlphas),
        worstPeriodManagementAlphaBps: Math.min(...alphas),
        meanPeriodManagementAlphaBps: Math.trunc(
            alphas.reduce((sum, value) => sum + value, 0) / alphas.length,
        ),
        minimumFeeFrictionSurplusBps: Math.min(...feeFrictionSurpluses),
        totalRebalances: rebalances.reduce((sum, value) => sum + value, 0),
        minimumPeriodRebalances: Math.min(...rebalances),
        maximumPeriodRebalances: Math.max(...rebalances),
        maximumAverageRangeActionsPerDayBps: Math.max(
            ...periodMetrics.map((metrics) => metrics.averageRangeActionsPerDayBps),
        ),
        maximumRangeActionsInRolling24h: Math.max(
            ...periodMetrics.map((metrics) => metrics.maximumRangeActionsInRolling24h),
        ),
        minimumConfirmedCoverageBps: Math.min(...periodMetrics.map((metrics) => metrics.confirmedIntervalCoverageBps)),
        improvesCurrentInEveryPeriod,
        improvesCurrentAfterLvrInEveryPeriod,
        outperformsWideFixedInEveryPeriod,
        outperformsWideFixedAfterLvrInEveryPeriod,
        positiveFeeFrictionSurplusInEveryPeriod,
        rangeActivityObserved,
        rangeChurnWithinDailyAverage,
        rangeBurstsWithinSanityLimit,
        respectsExecutionGuardInEveryPeriod,
        qualifiesRangeEfficiency,
        qualifiesManagedConfiguration:
            qualifiesRangeEfficiency && outperformsWideFixedAfterLvrInEveryPeriod,
        feeEfficiencyAlphaVsWideByPeriodBps: wideFixedAlphas,
        feeEfficiencyAlphaVsBestFixedByPeriodBps: bestFixedAlphas,
        lvrAdjustedAlphaVsWideByPeriodBps: wideFixedLvrAlphas,
        lvrAdjustedAlphaVsBestFixedByPeriodBps: bestFixedLvrAlphas,
        managementAlphaDeltaVsCurrentByPeriodBps: alphas.map(
            (value, index) => value - currentAlphas[index],
        ),
    };
}

function rankDevelopment(left, right) {
    return Number(right.robustness.qualifiesRangeEfficiency)
            - Number(left.robustness.qualifiesRangeEfficiency)
        || Number(right.robustness.improvesCurrentInEveryPeriod)
            - Number(left.robustness.improvesCurrentInEveryPeriod)
        || right.robustness.worstPeriodFeeEfficiencyAlphaVsWideBps
            - left.robustness.worstPeriodFeeEfficiencyAlphaVsWideBps
        || right.robustness.meanPeriodFeeEfficiencyAlphaVsWideBps
            - left.robustness.meanPeriodFeeEfficiencyAlphaVsWideBps
        || right.robustness.worstPeriodFeeEfficiencyAlphaVsBestFixedBps
            - left.robustness.worstPeriodFeeEfficiencyAlphaVsBestFixedBps
        || right.robustness.minimumFeeFrictionSurplusBps
            - left.robustness.minimumFeeFrictionSurplusBps
        || left.robustness.totalRebalances - right.robustness.totalRebalances
        || right.robustness.minimumConfirmedCoverageBps - left.robustness.minimumConfirmedCoverageBps;
}

function rankFeeEfficiency(left, right) {
    return Number(right.robustness.qualifiesRangeEfficiency)
            - Number(left.robustness.qualifiesRangeEfficiency)
        || Number(right.robustness.improvesCurrentInEveryPeriod)
            - Number(left.robustness.improvesCurrentInEveryPeriod)
        || right.robustness.worstPeriodFeeEfficiencyAlphaVsWideBps
            - left.robustness.worstPeriodFeeEfficiencyAlphaVsWideBps
        || right.robustness.meanPeriodFeeEfficiencyAlphaVsWideBps
            - left.robustness.meanPeriodFeeEfficiencyAlphaVsWideBps
        || left.robustness.totalRebalances - right.robustness.totalRebalances
        || right.robustness.minimumConfirmedCoverageBps - left.robustness.minimumConfirmedCoverageBps;
}

function structuralCandidates(base) {
    const stable = base.profile === 'STABLE';
    const minimums = stable ? [5, 10, 20, 30, 50] : [100, 150, 200, 300, 500, 800, 1000, 1500];
    const fallbacks = stable ? [10, 20, 30, 50, 75, 100, 200] : [200, 300, 400, 500, 600, 800, 1000, 1200, 1500, 1800, 2000, 2400, 3000, 3500, 4000, 4500];
    const maximums = stable ? [30, 50, 75, 100, 200, 300] : [300, 400, 500, 600, 800, 1000, 1200, 1500, 1800, 2400, 3000, 3500, 4000, 4500, 5000];
    const minimumAllowed = base.tickSpacing * 5;
    const candidates = [];
    for (const minHalfRangeTicks of minimums) {
        if (minHalfRangeTicks < minimumAllowed) continue;
        for (const fallback of fallbacks) {
            for (const maxHalfRangeTicks of maximums) {
                if (minHalfRangeTicks >= maxHalfRangeTicks) continue;
                if (fallback < minHalfRangeTicks || fallback > maxHalfRangeTicks) continue;
                candidates.push({
                    ...base,
                    minHalfRangeTicks,
                    fallbackRangeUpTicks: fallback,
                    fallbackRangeDownTicks: fallback,
                    maxHalfRangeTicks,
                });
            }
        }
    }
    return candidates;
}

function triggerCandidates(seeds) {
    const stable = seeds[0]?.profile === 'STABLE';
    const skews = stable ? [2000, 3000, 4000] : [1000, 2000, 2500, 3000, 3500, 4000, 5000];
    const persistenceWindows = stable ? [1800, 3600, 7200, 14_400] : [3600, 7200, 14_400, 28_800, 43_200, 86_400, 172_800];
    return seeds.flatMap((seed) => skews.flatMap((maxSkewBps) => (
        persistenceWindows.map((maxOutOfRangeSeconds) => ({
            ...seed,
            maxSkewBps,
            maxOutOfRangeSeconds,
        }))
    )));
}

function hysteresisCandidates(seeds) {
    const stable = seeds[0]?.profile === 'STABLE';
    const edges = stable ? [200, 300, 400, 500] : [75, 150, 300, 500, 750, 1000, 1500, 2000];
    const cooldowns = stable ? [7200, 14_400, 21_600, 28_800] : [1800, 3600, 7200, 14_400, 28_800, 43_200, 86_400];
    return seeds.flatMap((seed) => edges.flatMap((minEdgeBps) => (
        cooldowns.map((rebalanceCooldownSeconds) => ({
            ...seed,
            minEdgeBps,
            rebalanceCooldownSeconds,
        }))
    )));
}

function movementGuardCandidates(seeds) {
    const stable = seeds[0]?.profile === 'STABLE';
    const centerMoves = stable ? [1250, 2500, 5000] : [1250, 2500, 5000, 7500, 10_000];
    const widthChanges = stable ? [2500, 5000] : [2500, 5000, 7500, 10_000];
    return seeds.flatMap((seed) => centerMoves.flatMap((maxCenterMoveBps) => (
        widthChanges.map((maxWidthChangeBps) => ({
            ...seed,
            maxCenterMoveBps,
            maxWidthChangeBps,
        }))
    )));
}

function tailRiskCandidates(seeds) {
    return seeds.flatMap((seed) => (seed.profile === 'STABLE' ? [2000, 3000, 4000] : [100, 500, 1000, 1500, 2000, 2500, 3000, 4000, 5000])
        .map((tailRiskBps) => ({ ...seed, tailRiskBps })));
}

function learningCandidates(seeds) {
    return seeds.flatMap((seed) => (seed.profile === 'STABLE' ? [1000, 1500, 2000, 2500] : [100, 250, 500, 750, 1000, 1500, 2000, 2500])
        .filter((learningInfluenceBps) => learningInfluenceBps <= seed.maxLearningInfluenceBps)
        .map((learningInfluenceBps) => ({ ...seed, learningInfluenceBps })));
}

function fineTriggerCandidates(seeds) {
    const stable = seeds[0]?.profile === 'STABLE';
    const persistenceWindows = stable ? [900, 1800, 3600, 7200] : [900, 1800, 2700, 3600, 5400];
    const edges = stable ? [200, 250, 300, 350, 400, 450, 500] : [75, 150, 200, 300, 500, 750, 1000];
    const cooldowns = stable ? [7200, 14_400, 21_600, 28_800] : [3600, 7200, 14_400, 28_800, 43_200];
    return seeds.flatMap((seed) => persistenceWindows.flatMap((maxOutOfRangeSeconds) => (
        edges.flatMap((minEdgeBps) => cooldowns.map((rebalanceCooldownSeconds) => ({
            ...seed,
            maxOutOfRangeSeconds,
            minEdgeBps,
            rebalanceCooldownSeconds,
        })))
    )));
}

function finalJointCandidates(seeds) {
    const stable = seeds[0]?.profile === 'STABLE';
    const movementPairs = stable ? [[1250, 5000], [2500, 5000]] : [
        [2500, 5000],
        [5000, 5000],
        [7500, 7500],
        [10_000, 10_000],
    ];
    return seeds.flatMap((seed) => (stable ? [2000, 3000, 4000] : [1000, 1500, 2000, 2500, 3000, 4000, 5000])
        .flatMap((tailRiskBps) => (stable ? [1000, 1500, 2000, 2500] : [100, 250, 500, 750, 1000])
            .filter((learningInfluenceBps) => learningInfluenceBps <= seed.maxLearningInfluenceBps)
            .flatMap((learningInfluenceBps) => movementPairs.map(([
                maxCenterMoveBps,
                maxWidthChangeBps,
            ]) => ({
                ...seed,
                tailRiskBps,
                learningInfluenceBps,
                maxCenterMoveBps,
                maxWidthChangeBps,
            })))));
}

function transitionBufferCandidates(seeds) {
    return seeds.flatMap((seed) => (seed.profile === 'STABLE' ? [1, 3, 5, 10, 20, 30] : [5, 10, 20, 30, 50, 75, 100]).map(
        (transitionCostBps) => ({ ...seed, transitionCostBps }),
    ));
}

function selectDiverseConfigs(results, count, signature) {
    const selected = [];
    const seen = new Set();
    for (const result of [...results].sort(rankDevelopment)) {
        const key = signature(result.config);
        if (seen.has(key)) continue;
        seen.add(key);
        selected.push(result.config);
        if (selected.length >= count) break;
    }
    return selected;
}

function sameDevelopmentPerformance(left, right) {
    const keys = [
        'worstPeriodFeeEfficiencyAlphaVsWideBps',
        'meanPeriodFeeEfficiencyAlphaVsWideBps',
        'worstPeriodFeeEfficiencyAlphaVsBestFixedBps',
        'minimumFeeFrictionSurplusBps',
        'totalRebalances',
        'maximumAverageRangeActionsPerDayBps',
        'maximumRangeActionsInRolling24h',
        'minimumConfirmedCoverageBps',
    ];
    return keys.every((key) => left.robustness[key] === right.robustness[key]);
}

function lowerMedian(values) {
    const sorted = [...new Set(values)].sort((left, right) => left - right);
    return sorted[Math.floor((sorted.length - 1) / 2)];
}

function choosePlateauPrimary(ranked) {
    if (!ranked.length) throw new Error('No development candidate was evaluated');
    const best = ranked[0];
    const plateau = ranked.filter((candidate) => sameDevelopmentPerformance(candidate, best));
    if (plateau.length === 1) return best;
    const fields = [
        'minHalfRangeTicks',
        'fallbackRangeUpTicks',
        'maxHalfRangeTicks',
        'maxSkewBps',
        'maxOutOfRangeSeconds',
        'minEdgeBps',
        'rebalanceCooldownSeconds',
        'transitionCostBps',
    ];
    const targets = Object.fromEntries(fields.map((field) => [
        field,
        lowerMedian(plateau.map((candidate) => candidate.config[field] ?? 0)),
    ]));
    return [...plateau].sort((left, right) => {
        const distance = (candidate) => fields.reduce((sum, field) => {
            const scale = Math.max(targets[field], 1);
            return sum + Math.abs((candidate.config[field] ?? 0) - targets[field]) / scale;
        }, 0);
        return distance(left) - distance(right) || left.id.localeCompare(right.id);
    })[0];
}

function assertCompatibleDevelopmentDatasets(...datasets) {
    if (datasets.length < 2) {
        throw new Error('Development optimization requires at least two datasets');
    }
    for (const dataset of datasets) {
        if (!['EXPOSED', 'STABLE'].includes(dataset.strategyConfig.profile)
            || dataset.strategyConfig.profile !== datasets[0].strategyConfig.profile) {
            throw new Error('Development optimization requires one consistent Exposed or STABLE profile');
        }
    }
    for (let leftIndex = 0; leftIndex < datasets.length; leftIndex += 1) {
        const left = datasets[leftIndex];
        for (let rightIndex = leftIndex + 1; rightIndex < datasets.length; rightIndex += 1) {
            const right = datasets[rightIndex];
            if (left.integrity.observationsSha256 === right.integrity.observationsSha256) {
                throw new Error('Development datasets must be distinct');
            }
            if (
                left.source.poolAddress !== right.source.poolAddress
                || left.source.chainId !== right.source.chainId
            ) {
                throw new Error('Development datasets must use the same pool and chain');
            }
            const overlap = left.source.fromTimestamp < right.source.toTimestamp
                && right.source.fromTimestamp < left.source.toTimestamp;
            if (overlap) throw new Error('Development periods must not overlap');
            if (sha256(left.strategyConfig) !== sha256(right.strategyConfig)) {
                throw new Error('Development datasets must share the same baseline strategy configuration');
            }
        }
    }
}

function readDevelopmentDatasetInputs(args) {
    const explicit = typeof args.developments === 'string'
        ? args.developments.split(',').map((value) => value.trim()).filter(Boolean)
        : [];
    const legacy = Object.keys(args)
        .filter((key) => /^development-[a-z]$/.test(key) && typeof args[key] === 'string')
        .sort()
        .map((key) => args[key]);
    const paths = explicit.length ? explicit : legacy;
    if (paths.length < 2) {
        throw new Error('Provide at least two datasets with --developments or --development-a/--development-b');
    }
    return paths.map(readVerifiedDataset);
}

function evaluateConfig(config, datasets, liquidityShareBps, capitalReferenceConfig = config) {
    return datasets.map((dataset) => {
        const initialPositionValue1 = referenceInitialPositionValue1(
            capitalReferenceConfig,
            dataset.observations[0],
            liquidityShareBps,
        );
        return analyzeVariant(
            'hybrid',
            simulateHybrid(config, dataset.observations, null, { initialPositionValue1 }),
            { ...dataset, strategyConfig: config },
            0,
            0,
        );
    });
}

class EvaluationPool {
    constructor(datasetPaths, size, liquidityShareBps, capitalReferenceConfig) {
        this.queue = [];
        this.workers = [];
        this.closed = false;
        this.nextTaskId = 1;
        for (let index = 0; index < size; index += 1) {
            const worker = new Worker(__filename, {
                workerData: { datasetPaths, liquidityShareBps, capitalReferenceConfig },
            });
            const slot = { worker, task: null };
            worker.on('message', (message) => {
                const task = slot.task;
                slot.task = null;
                if (!task || task.id !== message.taskId) return;
                if (message.error) task.reject(new Error(message.error));
                else task.resolve(message.periodMetrics);
                this.dispatch();
            });
            worker.on('error', (error) => {
                if (slot.task) {
                    slot.task.reject(error);
                    slot.task = null;
                }
                while (this.queue.length) this.queue.shift().reject(error);
            });
            this.workers.push(slot);
        }
    }

    run(config) {
        if (this.closed) return Promise.reject(new Error('Evaluation pool is closed'));
        return new Promise((resolve, reject) => {
            this.queue.push({ id: this.nextTaskId, config, resolve, reject });
            this.nextTaskId += 1;
            this.dispatch();
        });
    }

    dispatch() {
        for (const slot of this.workers) {
            if (slot.task || !this.queue.length) continue;
            slot.task = this.queue.shift();
            slot.worker.postMessage({ taskId: slot.task.id, config: slot.task.config });
        }
    }

    async close() {
        this.closed = true;
        await Promise.all(this.workers.map(({ worker }) => worker.terminate()));
    }
}

async function evaluateCandidates(candidates, currentPeriodMetrics, benchmarkContext, cache, pool, stage) {
    const keys = candidates.map(candidateKey);
    const missing = new Map();
    candidates.forEach((config, index) => {
        if (!cache.has(keys[index]) && !missing.has(keys[index])) missing.set(keys[index], config);
    });
    let evaluated = 0;
    await Promise.all([...missing.entries()].map(async ([key, config]) => {
        const periodMetrics = await pool.run(config);
        const result = {
            id: key.slice(0, 16),
            config: completePublicConfig(config),
            periodMetrics,
            robustness: aggregateMetrics(periodMetrics, currentPeriodMetrics, benchmarkContext),
        };
        cache.set(key, result);
        evaluated += 1;
        if (evaluated % 25 === 0) {
            process.stdout.write(`${stage}: evaluated ${evaluated} new configurations\n`);
        }
    }));
    const results = keys.map((key) => cache.get(key));
    process.stdout.write(`${stage}: ${results.length} candidates, ${evaluated} newly evaluated\n`);
    return results.sort(rankDevelopment);
}

function fixedBenchmarks(datasets, liquidityShareBps, capitalReferenceConfig) {
    return benchmarksForProfile(capitalReferenceConfig.profile).fixed.map((halfWidth) => ({
        halfWidth,
        periodMetrics: datasets.map((dataset) => {
            const initialPositionValue1 = referenceInitialPositionValue1(
                capitalReferenceConfig,
                dataset.observations[0],
                liquidityShareBps,
            );
            return analyzeVariant(
                `fixed-${halfWidth}`,
                fixedRangeDecisions(
                    { ...dataset, strategyConfig: capitalReferenceConfig },
                    halfWidth,
                    initialPositionValue1,
                ),
                { ...dataset, strategyConfig: capitalReferenceConfig },
                0,
                0,
            );
        }),
    }));
}

function benchmarkContext(fixedRangeBenchmarks, profile = 'EXPOSED') {
    const periodCount = fixedRangeBenchmarks[0].periodMetrics.length;
    const best = (eligible, periodIndex, metric) => [...eligible].sort((left, right) => (
        right.periodMetrics[periodIndex][metric]
            - left.periodMetrics[periodIndex][metric]
        || left.halfWidth - right.halfWidth
    ))[0].periodMetrics[periodIndex];
    const wideWidths = benchmarksForProfile(profile).wide;
    const wide = fixedRangeBenchmarks.filter((item) => (
        wideWidths.includes(item.halfWidth)
    ));
    if (wide.length !== wideWidths.length) {
        throw new Error('Wide fixed-range benchmark set is incomplete');
    }
    return {
        bestWideFeeByPeriod: Array.from(
            { length: periodCount },
            (_, index) => best(wide, index, 'feeFrictionSurplusBps'),
        ),
        bestWideLvrByPeriod: Array.from(
            { length: periodCount },
            (_, index) => best(wide, index, 'lvrAdjustedRangeEfficiencyBps'),
        ),
        bestAnyFeeByPeriod: Array.from(
            { length: periodCount },
            (_, index) => best(fixedRangeBenchmarks, index, 'feeFrictionSurplusBps'),
        ),
        bestAnyLvrByPeriod: Array.from(
            { length: periodCount },
            (_, index) => best(fixedRangeBenchmarks, index, 'lvrAdjustedRangeEfficiencyBps'),
        ),
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const developmentReads = readDevelopmentDatasetInputs(args);
    const datasets = developmentReads.map((read) => read.payload);
    assertCompatibleDevelopmentDatasets(...datasets);

    const liquidityShareBps = args['liquidity-share-bps'] === undefined
        ? DEFAULT_LIQUIDITY_SHARE_BPS
        : Number(args['liquidity-share-bps']);
    if (!Number.isInteger(liquidityShareBps) || liquidityShareBps < 1 || liquidityShareBps > 5000) {
        throw new Error('--liquidity-share-bps must be an integer between 1 and 5000');
    }
    const poolEconomics = datasets.map(resolveDatasetPoolEconomics);
    if (poolEconomics.some((economics) => economics.poolFeeBps !== poolEconomics[0].poolFeeBps)) {
        throw new Error('Development datasets resolve to different pool fee tiers');
    }

    const startedAt = Date.now();
    const configured = parseStrategyConfig(
        loadPoolEnvironment(datasets[0].source.poolName).env,
    );
    if (!['EXPOSED', 'STABLE'].includes(configured.profile)
        || configured.profile !== datasets[0].strategyConfig.profile) throw new Error('Pool environment profile mismatch');
    const base = {
        ...configured,
        tickSpacing: datasets[0].strategyConfig.tickSpacing,
    };
    const currentPeriodMetrics = evaluateConfig(base, datasets, liquidityShareBps, base);
    const fixedRangeDevelopmentBenchmarks = fixedBenchmarks(datasets, liquidityShareBps, base);
    const developmentBenchmarkContext = benchmarkContext(fixedRangeDevelopmentBenchmarks, base.profile);
    const requestedWorkers = args.workers === undefined
        ? Math.min(6, Math.max(os.availableParallelism() - 1, 1))
        : Number(args.workers);
    if (!Number.isInteger(requestedWorkers) || requestedWorkers < 1 || requestedWorkers > 12) {
        throw new Error('--workers must be an integer between 1 and 12');
    }
    const pool = new EvaluationPool(
        developmentReads.map((read) => read.resolved),
        requestedWorkers,
        liquidityShareBps,
        base,
    );
    const seedsFor = count => base.profile === 'STABLE' ? Math.min(count, count <= 6 ? 2 : 4) : count;
    const cache = new Map();
    let current;
    let structures;
    let structureSeeds;
    let triggers;
    let triggerSeeds;
    let hysteresis;
    let movementGuards;
    let tailRisks;
    let learning;
    let fineTriggers;
    let finalJoint;
    let executionBuffers;
    let ranked;
    let primary;
    let highestFeeCandidate;
    try {
        current = (await evaluateCandidates(
            [base], currentPeriodMetrics, developmentBenchmarkContext, cache, pool, 'current',
        ))[0];
        structures = await evaluateCandidates(
            structuralCandidates(base), currentPeriodMetrics, developmentBenchmarkContext, cache, pool,
            'wide-range-structure',
        );
        structureSeeds = selectDiverseConfigs(structures, seedsFor(16), (config) => (
            `${config.minHalfRangeTicks}:${config.fallbackRangeUpTicks}:${config.maxHalfRangeTicks}`
        )).map((config) => ({ ...base, ...config }));
        triggers = await evaluateCandidates(
            triggerCandidates(structureSeeds), currentPeriodMetrics, developmentBenchmarkContext, cache, pool,
            'skew-persistence',
        );
        triggerSeeds = selectDiverseConfigs(triggers, seedsFor(16), (config) => (
            `${config.minHalfRangeTicks}:${config.fallbackRangeUpTicks}:${config.maxHalfRangeTicks}:`
            + `${config.maxSkewBps}:${config.maxOutOfRangeSeconds}`
        )).map((config) => ({ ...base, ...config }));
        hysteresis = await evaluateCandidates(
            hysteresisCandidates(triggerSeeds), currentPeriodMetrics, developmentBenchmarkContext, cache, pool,
            'edge-cooldown',
        );
        const movementSeeds = selectDiverseConfigs(hysteresis, seedsFor(12), (config) => (
            `${config.fallbackRangeUpTicks}:${config.maxHalfRangeTicks}:${config.maxSkewBps}:`
            + `${config.maxOutOfRangeSeconds}:${config.minEdgeBps}:${config.rebalanceCooldownSeconds}`
        )).map((config) => ({ ...base, ...config }));
        movementGuards = await evaluateCandidates(
            movementGuardCandidates(movementSeeds), currentPeriodMetrics, developmentBenchmarkContext, cache, pool,
            'movement-guards',
        );
        const tailRiskSeeds = selectDiverseConfigs(movementGuards, seedsFor(12), (config) => (
            `${config.fallbackRangeUpTicks}:${config.maxHalfRangeTicks}:${config.maxSkewBps}:`
            + `${config.maxCenterMoveBps}:${config.maxWidthChangeBps}`
        )).map((config) => ({ ...base, ...config }));
        tailRisks = await evaluateCandidates(
            tailRiskCandidates(tailRiskSeeds), currentPeriodMetrics, developmentBenchmarkContext, cache, pool,
            'tail-risk',
        );
        const learningSeeds = selectDiverseConfigs(tailRisks, seedsFor(12), (config) => (
            `${config.fallbackRangeUpTicks}:${config.maxHalfRangeTicks}:${config.maxSkewBps}:`
            + `${config.tailRiskBps}:${config.maxCenterMoveBps}:${config.maxWidthChangeBps}`
        )).map((config) => ({ ...base, ...config }));
        learning = await evaluateCandidates(
            learningCandidates(learningSeeds), currentPeriodMetrics, developmentBenchmarkContext, cache, pool,
            'online-learning',
        );
        const fineTriggerSeeds = selectDiverseConfigs(learning, seedsFor(6), (config) => (
            `${config.fallbackRangeUpTicks}:${config.maxHalfRangeTicks}:${config.maxSkewBps}:`
            + `${config.tailRiskBps}:${config.learningInfluenceBps}:`
            + `${config.maxCenterMoveBps}:${config.maxWidthChangeBps}`
        )).map((config) => ({ ...base, ...config }));
        fineTriggers = await evaluateCandidates(
            fineTriggerCandidates(fineTriggerSeeds), currentPeriodMetrics, developmentBenchmarkContext, cache, pool,
            'fine-triggers',
        );
        const finalJointSeeds = selectDiverseConfigs(fineTriggers, seedsFor(4), (config) => (
            `${config.fallbackRangeUpTicks}:${config.maxHalfRangeTicks}:${config.maxSkewBps}:`
            + `${config.maxOutOfRangeSeconds}:${config.minEdgeBps}:${config.rebalanceCooldownSeconds}`
        )).map((config) => ({ ...base, ...config }));
        finalJoint = await evaluateCandidates(
            finalJointCandidates(finalJointSeeds), currentPeriodMetrics, developmentBenchmarkContext, cache, pool,
            'final-joint-sensitivity',
        );
        const executionBufferSeeds = selectDiverseConfigs(finalJoint, seedsFor(12), (config) => (
            `${config.fallbackRangeUpTicks}:${config.maxHalfRangeTicks}:${config.maxSkewBps}:`
            + `${config.maxOutOfRangeSeconds}:${config.minEdgeBps}:${config.rebalanceCooldownSeconds}:`
            + `${config.tailRiskBps}:${config.learningInfluenceBps}:${config.transitionCostBps}`
        )).map((config) => ({ ...base, ...config }));
        executionBuffers = await evaluateCandidates(
            transitionBufferCandidates(executionBufferSeeds),
            currentPeriodMetrics,
            developmentBenchmarkContext,
            cache,
            pool,
            'execution-buffer',
        );
        ranked = [...cache.values()].sort(rankDevelopment);
        primary = choosePlateauPrimary(ranked);
        highestFeeCandidate = [...cache.values()].sort(rankFeeEfficiency)[0];
    } finally {
        await pool.close();
    }

    const report = {
        schema: 'liquidhub.range-strategy-development-optimization.v1',
        frozenAt: new Date().toISOString(),
        developmentDatasets: developmentReads.map((read) => ({
            path: read.resolved,
            poolAddress: read.payload.source.poolAddress,
            chainId: read.payload.source.chainId,
            observationsSha256: read.payload.integrity.observationsSha256,
            fromTimestamp: read.payload.source.fromTimestamp,
            toTimestamp: read.payload.source.toTimestamp,
            observations: read.payload.observations.length,
            initialPositionValue1: referenceInitialPositionValue1(
                base,
                read.payload.observations[0],
                liquidityShareBps,
            ).toString(),
        })),
        methodology: {
            role: 'multi-period-development-before-independent-holdout',
            holdoutDatasetRead: false,
            noLookAhead: true,
            fixedInitialCapitalPerPeriod: true,
            initialCapitalReferenceConfig: {
                ...base,
                ...completePublicConfig(base),
            },
            initialLiquidityShareBps: liquidityShareBps,
            profile: base.profile,
            benchmarkHalfWidths: benchmarksForProfile(base.profile),
            executionCost: {
                poolFeeBps: poolEconomics[0].poolFeeBps,
                priceImpact: 'dynamic from actual composition turnover and historical active liquidity',
                liquidHubCommissionIncluded: false,
                gasIncluded: false,
                keeperBountiesIncluded: false,
            },
            evaluatedConfigurations: cache.size,
            parallelWorkers: requestedWorkers,
            elapsedMs: Date.now() - startedAt,
            ranking: 'cross the fee-minus-DEX-friction pivot versus wide fixed ranges first, then maximize worst-period and mean confirmed LP fees minus actual pool fee and modeled execution impact; LVR remains a separate non-ranking diagnostic',
            managedRangeFrequencyDiagnostics: DEVELOPMENT_FREQUENCY_DIAGNOSTICS,
            behaviorGateScope: 'development selection only; it never forces a runtime rebalance',
            fixedSafetyParameters: [
                'maxLearningInfluenceBps',
                'dnMinStressHfBps',
            ],
            exactEconomicEvidence: false,
            economicLimitation: 'gross LP fees, actual composition turnover and auto-compound are modeled; exact multi-tick execution remains a fork sensitivity and the independent holdout remains required',
            qualifyingCandidateFound: primary.robustness.qualifiesRangeEfficiency,
            lvrDiagnosticPassed: primary.robustness.qualifiesManagedConfiguration,
            stages: {
                wideRangeStructures: structures.length,
                structureSeeds: structureSeeds.length,
                skewPersistence: triggers.length,
                triggerSeeds: triggerSeeds.length,
                edgeCooldown: hysteresis.length,
                movementGuards: movementGuards.length,
                tailRisk: tailRisks.length,
                onlineLearning: learning.length,
                fineTriggers: fineTriggers.length,
                finalJointSensitivity: finalJoint.length,
                executionBuffers: executionBuffers.length,
            },
        },
        current,
        fixedRangeDevelopmentBenchmarks,
        primaryCandidateId: primary.id,
        primaryCandidate: primary,
        highestFeeCandidate,
        topCandidates: ranked.slice(0, 100),
        stageLeaders: {
            wideRangeStructures: structures.slice(0, 20),
            skewPersistence: triggers.slice(0, 20),
            edgeCooldown: hysteresis.slice(0, 20),
            movementGuards: movementGuards.slice(0, 20),
            tailRisk: tailRisks.slice(0, 20),
            onlineLearning: learning.slice(0, 20),
            fineTriggers: fineTriggers.slice(0, 20),
            finalJointSensitivity: finalJoint.slice(0, 20),
            executionBuffers: executionBuffers.slice(0, 20),
        },
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, `${base.profile.toLowerCase()}-development-optimization-frozen.json`);
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`Development optimization frozen: ${written}\n`);
    process.stdout.write(`Primary candidate: ${primary.id}\n`);
    process.stdout.write(`Highest-fee diagnostic candidate: ${highestFeeCandidate.id}\n`);
    process.stdout.write(`Fee-efficiency candidate found: ${primary.robustness.qualifiesRangeEfficiency}\n`);
    process.stdout.write(`LVR diagnostic passed: ${primary.robustness.qualifiesManagedConfiguration}\n`);
    process.stdout.write(`Frozen SHA-256: ${report.integrity.payloadSha256}\n`);
}

function runEvaluationWorker() {
    const datasets = workerData.datasetPaths.map((datasetPath) => readVerifiedDataset(datasetPath).payload);
    parentPort.on('message', ({ taskId, config }) => {
        try {
            parentPort.postMessage({
                taskId,
                periodMetrics: evaluateConfig(
                    config,
                    datasets,
                    workerData.liquidityShareBps,
                    workerData.capitalReferenceConfig,
                ),
            });
        } catch (error) {
            parentPort.postMessage({ taskId, error: error instanceof Error ? error.message : String(error) });
        }
    });
}

if (!isMainThread) {
    runEvaluationWorker();
} else if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Development optimization failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    DEVELOPMENT_FREQUENCY_DIAGNOSTICS,
    FIXED_RANGE_BENCHMARKS,
    aggregateMetrics,
    assertCompatibleDevelopmentDatasets,
    benchmarkContext,
    choosePlateauPrimary,
    finalJointCandidates,
    fineTriggerCandidates,
    hysteresisCandidates,
    learningCandidates,
    movementGuardCandidates,
    rankFeeEfficiency,
    rankDevelopment,
    structuralCandidates,
    tailRiskCandidates,
    transitionBufferCandidates,
    triggerCandidates,
};

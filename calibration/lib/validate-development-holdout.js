#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { analyzeVariant } = require('./analyze-historical-economics');
const { referenceInitialPositionValue1, simulateHybrid } = require('./calibrate-history');
const { fixedRangeDecisions } = require('./validate-calibration');
const {
    FIXED_RANGE_BENCHMARKS,
    WIDE_FIXED_RANGE_BENCHMARKS,
    benchmarksForProfile,
} = require('./optimization-constants');
const {
    DATA_ROOT,
    atomicWriteJson,
    parseArgs,
    readVerifiedDataset,
    resolveDatasetPoolEconomics,
    requireString,
    sha256,
} = require('./io');

const HOLDOUT_ACCEPTANCE = Object.freeze({
    minimumConfirmedCoverageBps: 9000,
});
const HOLDOUT_FREQUENCY_DIAGNOSTICS = Object.freeze({
    maximumAverageRangeActionsPerDayBps: 10_000,
    maximumRangeActionsInRolling24h: 2,
});
function readVerifiedDevelopmentOptimization(filePath) {
    const resolved = path.resolve(filePath);
    const payload = JSON.parse(fs.readFileSync(resolved, 'utf8'));
    if (payload.schema !== 'liquidhub.range-strategy-development-optimization.v1') {
        throw new Error('Unsupported development optimization schema');
    }
    const { integrity, ...unsigned } = payload;
    if (!integrity || integrity.payloadSha256 !== sha256(unsigned)) {
        throw new Error('Development optimization checksum mismatch');
    }
    if (payload.methodology.holdoutDatasetRead !== false) {
        throw new Error('Development candidate was not frozen before holdout validation');
    }
    if (!payload.primaryCandidate || payload.primaryCandidate.id !== payload.primaryCandidateId) {
        throw new Error('Frozen primary candidate is missing or inconsistent');
    }
    if (payload.primaryCandidate.robustness?.qualifiesRangeEfficiency !== true) {
        throw new Error('Frozen primary candidate does not cross the fee-efficiency pivot');
    }
    return { payload, resolved };
}

function assertUntouchedHoldout(optimization, holdout) {
    const profile = optimization.methodology?.initialCapitalReferenceConfig?.profile || 'EXPOSED';
    if (!['EXPOSED', 'STABLE'].includes(profile) || holdout.strategyConfig.profile !== profile) {
        throw new Error('Expected a matching Exposed or STABLE holdout dataset');
    }
    if (optimization.developmentDatasets.some((dataset) => (
        dataset.observationsSha256 === holdout.integrity.observationsSha256
    ))) throw new Error('Holdout dataset was already used for development');
    for (const dataset of optimization.developmentDatasets) {
        if (dataset.poolAddress && (String(dataset.poolAddress).toLowerCase() !== String(holdout.source.poolAddress).toLowerCase()
            || String(dataset.chainId) !== String(holdout.source.chainId))) throw new Error('Holdout market mismatch');
        const overlap = dataset.fromTimestamp < holdout.source.toTimestamp
            && holdout.source.fromTimestamp < dataset.toTimestamp;
        if (overlap) throw new Error('Holdout period overlaps a development period');
    }
}

function selectFrozenFixedRangeBenchmark(optimization) {
    const wideWidths = benchmarksForProfile(optimization.methodology?.initialCapitalReferenceConfig?.profile || 'EXPOSED').wide;
    const benchmarks = optimization.fixedRangeDevelopmentBenchmarks;
    if (!Array.isArray(benchmarks) || benchmarks.length === 0) {
        throw new Error('Development optimization has no fixed-range benchmarks');
    }
    return [...benchmarks].filter((benchmark) => (
        wideWidths.includes(benchmark.halfWidth)
    )).map((benchmark) => {
        const nets = benchmark.periodMetrics.map((metrics) => metrics.feeFrictionSurplusBps);
        return {
            ...benchmark,
            developmentRobustness: {
                worstPeriodRangeEfficiencyBps: Math.min(...nets),
                meanPeriodRangeEfficiencyBps: Math.trunc(
                    nets.reduce((sum, value) => sum + value, 0) / nets.length,
                ),
                worstObservedDrawdownBps: Math.max(...benchmark.periodMetrics.map(
                    (metrics) => metrics.maxObservedShadowDrawdownBps,
                )),
                minimumConfirmedCoverageBps: Math.min(...benchmark.periodMetrics.map(
                    (metrics) => metrics.confirmedIntervalCoverageBps,
                )),
            },
        };
    }).sort((left, right) => (
        right.developmentRobustness.worstPeriodRangeEfficiencyBps
            - left.developmentRobustness.worstPeriodRangeEfficiencyBps
        || right.developmentRobustness.meanPeriodRangeEfficiencyBps
            - left.developmentRobustness.meanPeriodRangeEfficiencyBps
        || left.developmentRobustness.worstObservedDrawdownBps
            - right.developmentRobustness.worstObservedDrawdownBps
        || right.developmentRobustness.minimumConfirmedCoverageBps
            - left.developmentRobustness.minimumConfirmedCoverageBps
        || left.halfWidth - right.halfWidth
    ))[0];
}

function holdoutAcceptance(candidate, current, bestWideFixedFee, bestWideFixedLvr) {
    const requiredChecks = {
        improvesCurrentRangeEfficiency:
            candidate.feeFrictionSurplusBps > current.feeFrictionSurplusBps,
        outperformsBestWideFixedRange:
            candidate.feeFrictionSurplusBps > bestWideFixedFee.feeFrictionSurplusBps,
        positiveFeeFrictionSurplus: candidate.feeFrictionSurplusBps > 0,
        respectsConfiguredSlippageGuard: candidate.slippageGuardBreaches === 0,
    };
    return {
        ...requiredChecks,
        rangeChurnWithinDailyAverage:
            candidate.averageRangeActionsPerDayBps
                <= HOLDOUT_FREQUENCY_DIAGNOSTICS.maximumAverageRangeActionsPerDayBps,
        rangeBurstsWithinSanityLimit:
            candidate.maximumRangeActionsInRolling24h
                <= HOLDOUT_FREQUENCY_DIAGNOSTICS.maximumRangeActionsInRolling24h,
        rangeActivityObserved: candidate.rebalances > 0,
        retainsConfirmedCoverage:
            candidate.confirmedIntervalCoverageBps >= HOLDOUT_ACCEPTANCE.minimumConfirmedCoverageBps,
        outperformsBestWideFixedAfterLvr:
            candidate.lvrAdjustedRangeEfficiencyBps
                > bestWideFixedLvr.lvrAdjustedRangeEfficiencyBps,
        passed: Object.values(requiredChecks).every(Boolean),
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const optimizationRead = readVerifiedDevelopmentOptimization(requireString(args, 'optimization'));
    const holdoutRead = readVerifiedDataset(requireString(args, 'holdout'));
    const { payload: optimization } = optimizationRead;
    const { payload: holdout } = holdoutRead;
    assertUntouchedHoldout(optimization, holdout);

    const poolEconomics = resolveDatasetPoolEconomics(holdout);
    const capitalReferenceConfig = optimization.methodology.initialCapitalReferenceConfig;
    if (!capitalReferenceConfig || (
        capitalReferenceConfig.profile !== undefined
        && capitalReferenceConfig.profile !== holdout.strategyConfig.profile
    )) {
        throw new Error('Frozen optimization is missing its matching capital reference configuration');
    }
    const currentConfig = {
        ...holdout.strategyConfig,
        profile: holdout.strategyConfig.profile,
        ...capitalReferenceConfig,
        tickSpacing: holdout.strategyConfig.tickSpacing,
    };
    const selectedConfig = { ...currentConfig, ...optimization.primaryCandidate.config };
    const liquidityShareBps = optimization.methodology.initialLiquidityShareBps;
    if (!Number.isInteger(liquidityShareBps) || liquidityShareBps <= 0) {
        throw new Error('Frozen optimization is missing its initial liquidity share');
    }
    const initialPositionValue1 = referenceInitialPositionValue1(
        currentConfig,
        holdout.observations[0],
        liquidityShareBps,
    );
    const currentMetrics = analyzeVariant(
        'current',
        simulateHybrid(currentConfig, holdout.observations, null, { initialPositionValue1 }),
        holdout,
        0,
        0,
    );
    const selectedMetrics = analyzeVariant(
        optimization.primaryCandidateId,
        simulateHybrid(selectedConfig, holdout.observations, null, { initialPositionValue1 }),
        { ...holdout, strategyConfig: selectedConfig },
        0,
        0,
    );
    const benchmarkWidths = benchmarksForProfile(currentConfig.profile);
    const fixedRangeBenchmarks = benchmarkWidths.fixed.map((halfWidth) => ({
        halfWidth,
        metrics: analyzeVariant(
            `fixed-${halfWidth}`,
            fixedRangeDecisions(holdout, halfWidth, initialPositionValue1),
            holdout,
            0,
            0,
        ),
    }));
    const bestHoldoutFixed = [...fixedRangeBenchmarks].sort((left, right) => (
        right.metrics.feeFrictionSurplusBps - left.metrics.feeFrictionSurplusBps
        || left.metrics.maxObservedShadowDrawdownBps - right.metrics.maxObservedShadowDrawdownBps
    ))[0];
    const bestHoldoutWideFixed = [...fixedRangeBenchmarks].filter((benchmark) => (
        benchmarkWidths.wide.includes(benchmark.halfWidth)
    )).sort((left, right) => (
        right.metrics.feeFrictionSurplusBps - left.metrics.feeFrictionSurplusBps
        || left.halfWidth - right.halfWidth
    ))[0];
    const bestHoldoutWideFixedAfterLvr = [...fixedRangeBenchmarks].filter((benchmark) => (
        benchmarkWidths.wide.includes(benchmark.halfWidth)
    )).sort((left, right) => (
        right.metrics.lvrAdjustedRangeEfficiencyBps
            - left.metrics.lvrAdjustedRangeEfficiencyBps
        || left.halfWidth - right.halfWidth
    ))[0];
    const frozenDevelopmentFixed = selectFrozenFixedRangeBenchmark(optimization);
    const frozenFixedHoldout = fixedRangeBenchmarks.find(
        (benchmark) => benchmark.halfWidth === frozenDevelopmentFixed.halfWidth,
    );
    if (!frozenFixedHoldout) throw new Error('Frozen fixed-range benchmark is missing from holdout evaluation');
    const acceptance = holdoutAcceptance(
        selectedMetrics,
        currentMetrics,
        bestHoldoutWideFixed.metrics,
        bestHoldoutWideFixedAfterLvr.metrics,
    );

    const report = {
        schema: 'liquidhub.range-strategy-untouched-holdout-validation.v1',
        generatedAt: new Date().toISOString(),
        methodology: {
            candidateFrozenBeforeHoldout: true,
            holdoutUsedForRetuning: false,
            candidateReplacementAllowed: false,
            fixedRangeBenchmarkChosenFromDevelopmentOnly: true,
            fixedRangeBenchmarkChosenUsingHoldout: false,
            fixedInitialCapitalPerPeriod: true,
            selectionObjective: 'confirmed LP fees minus the real pool fee and modeled execution impact versus a predeclared wide fixed-range family; LVR is reported separately and does not rank candidates',
            liquidHubCommissionIncluded: false,
            gasIncluded: false,
            keeperBountiesIncluded: false,
            exactEconomicEvidence: false,
            acceptanceThresholds: HOLDOUT_ACCEPTANCE,
            frequencyDiagnostics: HOLDOUT_FREQUENCY_DIAGNOSTICS,
        },
        optimization: {
            path: optimizationRead.resolved,
            payloadSha256: optimization.integrity.payloadSha256,
            primaryCandidateId: optimization.primaryCandidateId,
        },
        holdout: {
            path: holdoutRead.resolved,
            observationsSha256: holdout.integrity.observationsSha256,
            poolAddress: holdout.source.poolAddress,
            chainId: holdout.source.chainId,
            fromTimestamp: holdout.source.fromTimestamp,
            toTimestamp: holdout.source.toTimestamp,
            observations: holdout.observations.length,
            initialPositionValue1: initialPositionValue1.toString(),
            initialLiquidityShareBps: liquidityShareBps,
        },
        current: { config: currentConfig, metrics: currentMetrics },
        selected: {
            id: optimization.primaryCandidateId,
            // A received configuration must be directly constructor/fork
            // compatible, not just an optimization's partial grid overrides.
            config: selectedConfig,
            developmentMetrics: optimization.primaryCandidate.periodMetrics,
            developmentRobustness: optimization.primaryCandidate.robustness,
            holdoutMetrics: selectedMetrics,
        },
        fixedRangeHoldoutBenchmarks: fixedRangeBenchmarks,
        frozenFixedRangeBenchmark: {
            halfWidth: frozenDevelopmentFixed.halfWidth,
            developmentMetrics: frozenDevelopmentFixed.periodMetrics,
            developmentRobustness: frozenDevelopmentFixed.developmentRobustness,
            holdoutMetrics: frozenFixedHoldout.metrics,
        },
        bestHoldoutFixedRangeForContextOnly: bestHoldoutFixed,
        bestHoldoutWideFixedRangeByFeeEfficiency: bestHoldoutWideFixed,
        bestHoldoutWideFixedRangeAfterLvr: bestHoldoutWideFixedAfterLvr,
        acceptance,
        configurationApproved: acceptance.passed,
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, `${currentConfig.profile.toLowerCase()}-untouched-holdout-validation.json`);
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`Untouched holdout validation written: ${written}\n`);
    process.stdout.write(`Configuration approved: ${report.configurationApproved}\n`);
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Untouched holdout validation failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    HOLDOUT_ACCEPTANCE,
    HOLDOUT_FREQUENCY_DIAGNOSTICS,
    assertUntouchedHoldout,
    holdoutAcceptance,
    readVerifiedDevelopmentOptimization,
    selectFrozenFixedRangeBenchmark,
};

#!/usr/bin/env node
'use strict';

const path = require('node:path');
const { analyzeVariant } = require('./analyze-historical-economics');
const { referenceInitialPositionValue1, simulateHybrid } = require('./calibrate-history');
const { readVerifiedDevelopmentOptimization } = require('./validate-development-holdout');
const {
    DATA_ROOT,
    atomicWriteJson,
    parseArgs,
    readVerifiedDataset,
    requireString,
    sha256,
} = require('./io');

function parseIntegerList(value, label, minimum, maximum) {
    const values = String(value).split(',').map((item) => Number(item.trim()));
    if (values.length === 0 || values.some((item) => (
        !Number.isInteger(item) || item < minimum || item > maximum
    ))) throw new Error(`${label} must be a comma-separated integer list between ${minimum} and ${maximum}`);
    return [...new Set(values)];
}

function assertCompatibleDatasets(datasets, optimization) {
    if (!datasets.length) throw new Error('At least one sensitivity dataset is required');
    const first = datasets[0];
    if (optimization && first.strategyConfig.profile !== optimization.methodology?.initialCapitalReferenceConfig?.profile) {
        throw new Error('Sensitivity profile differs from the frozen optimization');
    }
    const hashes = new Set();
    for (const dataset of datasets) {
        if (!['EXPOSED', 'STABLE'].includes(dataset.strategyConfig.profile)
            || dataset.strategyConfig.profile !== first.strategyConfig.profile) {
            throw new Error('Execution sensitivity requires a matching Exposed or STABLE profile');
        }
        if (
            dataset.source.chainId !== first.source.chainId
            || dataset.source.poolAddress !== first.source.poolAddress
        ) throw new Error('Execution sensitivity datasets must use the same chain and pool');
        const hash = dataset.integrity.observationsSha256;
        if (hashes.has(hash)) throw new Error('Execution sensitivity datasets must be distinct');
        hashes.add(hash);
    }
}

function scenarioSummary(periods) {
    const surpluses = periods.map((period) => period.metrics.feeFrictionSurplusBps);
    return {
        positiveNetExecutionEfficiencyInEveryPeriod: surpluses.every((value) => value > 0),
        respectsSlippageGuardInEveryPeriod: periods.every(
            (period) => period.metrics.slippageGuardBreaches === 0,
        ),
        worstPeriodFeeFrictionSurplusBps: Math.min(...surpluses),
        meanPeriodFeeFrictionSurplusBps: Math.trunc(
            surpluses.reduce((sum, value) => sum + value, 0) / surpluses.length,
        ),
        maximumModeledImpactBps: Math.max(
            ...periods.map((period) => period.metrics.maximumModeledImpactBps),
        ),
        maximumModeledExecutionLossBps: Math.max(
            ...periods.map((period) => period.metrics.maximumModeledExecutionLossBps),
        ),
        totalSlippageGuardBreaches: periods.reduce(
            (sum, period) => sum + period.metrics.slippageGuardBreaches,
            0,
        ),
        totalRebalances: periods.reduce((sum, period) => sum + period.metrics.rebalances, 0),
        minimumConfirmedCoverageBps: Math.min(
            ...periods.map((period) => period.metrics.confirmedIntervalCoverageBps),
        ),
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const optimizationRead = readVerifiedDevelopmentOptimization(
        requireString(args, 'optimization'),
    );
    const datasetPaths = requireString(args, 'datasets').split(',').map((item) => item.trim());
    if (datasetPaths.length === 0 || datasetPaths.some((item) => item.length === 0)) {
        throw new Error('--datasets must contain at least one dataset path');
    }
    const datasetReads = datasetPaths.map((item) => readVerifiedDataset(item));
    const datasets = datasetReads.map((item) => item.payload);
    assertCompatibleDatasets(datasets, optimizationRead.payload);

    const liquiditySharesBps = parseIntegerList(
        args['liquidity-shares-bps'] ?? '10,100,500',
        '--liquidity-shares-bps',
        1,
        5000,
    );
    const impactMultipliersBps = parseIntegerList(
        args['impact-multipliers-bps'] ?? '10000,20000,30000',
        '--impact-multipliers-bps',
        1,
        100_000,
    );
    const adverseExecutionBps = parseIntegerList(
        args['adverse-execution-bps'] ?? '0,5,10',
        '--adverse-execution-bps',
        0,
        10_000,
    );

    const optimization = optimizationRead.payload;
    const scenarios = [];
    for (const liquidityShareBps of liquiditySharesBps) {
        for (const impactMultiplierBps of impactMultipliersBps) {
            for (const additionalAdverseExecutionBps of adverseExecutionBps) {
                const periods = datasets.map((dataset, index) => {
                    const referenceConfig = {
                        ...dataset.strategyConfig,
                        ...optimization.methodology.initialCapitalReferenceConfig,
                        profile: dataset.strategyConfig.profile,
                        tickSpacing: dataset.strategyConfig.tickSpacing,
                    };
                    const candidateConfig = {
                        ...referenceConfig,
                        ...optimization.primaryCandidate.config,
                    };
                    const initialPositionValue1 = referenceInitialPositionValue1(
                        referenceConfig,
                        dataset.observations[0],
                        liquidityShareBps,
                    );
                    const metrics = analyzeVariant(
                        optimization.primaryCandidateId,
                        simulateHybrid(
                            candidateConfig,
                            dataset.observations,
                            null,
                            { initialPositionValue1 },
                        ),
                        { ...dataset, strategyConfig: candidateConfig },
                        0,
                        0,
                        { impactMultiplierBps, additionalAdverseExecutionBps },
                    );
                    return {
                        dataset: datasetReads[index].resolved,
                        observationsSha256: dataset.integrity.observationsSha256,
                        fromTimestamp: dataset.source.fromTimestamp,
                        toTimestamp: dataset.source.toTimestamp,
                        initialPositionValue1: initialPositionValue1.toString(),
                        metrics: {
                            confirmedFeeReturnBps: metrics.confirmedFeeReturnBps,
                            modeledTransitionCostBpsOnInitialCapital:
                                metrics.modeledTransitionCostBpsOnInitialCapital,
                            feeFrictionSurplusBps: metrics.feeFrictionSurplusBps,
                            rebalances: metrics.rebalances,
                            averageAppliedRangeWidthTicks:
                                metrics.averageAppliedRangeWidthTicks,
                            minimumAppliedRangeWidthTicks:
                                metrics.minimumAppliedRangeWidthTicks,
                            maximumAppliedRangeWidthTicks:
                                metrics.maximumAppliedRangeWidthTicks,
                            maximumModeledImpactBps: metrics.maximumModeledImpactBps,
                            maximumModeledExecutionLossBps:
                                metrics.maximumModeledExecutionLossBps,
                            slippageGuardBreaches: metrics.slippageGuardBreaches,
                            confirmedIntervalCoverageBps: metrics.confirmedIntervalCoverageBps,
                        },
                    };
                });
                scenarios.push({
                    liquidityShareBps,
                    impactMultiplierBps,
                    additionalAdverseExecutionBps,
                    periods,
                    summary: scenarioSummary(periods),
                });
            }
        }
    }

    const report = {
        schema: 'liquidhub.range-strategy-execution-sensitivity.v1',
        generatedAt: new Date().toISOString(),
        methodology: {
            candidateFrozen: true,
            candidateRetuned: false,
            objective: 'stress the frozen candidate against position size, modeled price impact and adverse execution without changing its decisions or parameters',
            liquidHubCommissionIncluded: false,
            gasIncluded: false,
            keeperBountiesIncluded: false,
            coverageIsDiagnosticOnly: true,
        },
        optimization: {
            path: optimizationRead.resolved,
            payloadSha256: optimization.integrity.payloadSha256,
            primaryCandidateId: optimization.primaryCandidateId,
            config: optimization.primaryCandidate.config,
        },
        datasets: datasetReads.map((item) => ({
            path: item.resolved,
            observationsSha256: item.payload.integrity.observationsSha256,
            fromTimestamp: item.payload.source.fromTimestamp,
            toTimestamp: item.payload.source.toTimestamp,
        })),
        scenarios,
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, `${datasets[0].strategyConfig.profile.toLowerCase()}-execution-sensitivity.json`);
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`Execution sensitivity written: ${written}\n`);
    process.stdout.write(`Scenarios: ${scenarios.length}\n`);
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Execution sensitivity failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    assertCompatibleDatasets,
    parseIntegerList,
    scenarioSummary,
};

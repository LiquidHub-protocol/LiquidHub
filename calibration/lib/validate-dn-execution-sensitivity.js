#!/usr/bin/env node
'use strict';

const path = require('node:path');
const {
    DN_DEVELOPMENT_GATES,
    completeStrategyConfig,
    evaluateCandidate,
} = require('./optimize-dn-development');
const { parseIntegerList } = require('./validate-execution-sensitivity');
const { readVerifiedDnOptimization } = require('./validate-dn-holdout');
const { readDnContext } = require('./validate-dn-projection');
const {
    DATA_ROOT,
    atomicWriteJson,
    parseArgs,
    readVerifiedDataset,
    resolveDatasetPoolEconomics,
    requireString,
    sha256,
} = require('./io');

function assertCompatibleDnSensitivityDatasets(datasets) {
    const first = datasets[0];
    const hashes = new Set();
    for (const dataset of datasets) {
        if (dataset.strategyConfig.profile !== 'DELTA_NEUTRAL') {
            throw new Error('DN execution sensitivity accepts only Delta Neutral datasets');
        }
        if (
            dataset.source.chainId !== first.source.chainId
            || dataset.source.poolAddress !== first.source.poolAddress
        ) throw new Error('DN execution sensitivity datasets must use the same chain and pool');
        const hash = dataset.integrity.observationsSha256;
        if (hashes.has(hash)) throw new Error('DN execution sensitivity datasets must be distinct');
        hashes.add(hash);
    }
}

function dnScenarioSummary(periods, hfRepairTriggerBps) {
    const efficiencies = periods.map((period) => period.dnEconomics.allInFeeEfficiencyBps);
    const summaries = periods.map((period) => period.summary);
    return {
        positiveAllInFeeEfficiencyInEveryPeriod: efficiencies.every((value) => value > 0),
        noModeledExecutionFailure: summaries.every(
            (summary) => summary.executionFailureCount === 0,
        ),
        respectsRangeSlippageGuardInEveryPeriod: periods.every(
            (period) => period.metrics.slippageGuardBreaches === 0,
        ),
        healthFactorRemainsAboveRepairTrigger: summaries.every((summary) => (
            summary.minimumHealthFactorBps == null
            || summary.minimumHealthFactorBps >= hfRepairTriggerBps
        )),
        criticalDriftResolvedWithinBudget: summaries.every((summary) => (
            summary.maximumCriticalDriftStreak
                <= DN_DEVELOPMENT_GATES.maximumCriticalDriftStreak
        )),
        instantaneousHedgeExposureWithinEmergencyBudget: summaries.every((summary) => (
            summary.maximumHedgeExposureBps
                <= DN_DEVELOPMENT_GATES.maximumInstantaneousHedgeExposureBps
        )),
        sustainedHedgeExposureWithinBudget: summaries.every((summary) => (
            summary.maximumSustainedHedgeExposureBps
                <= DN_DEVELOPMENT_GATES.maximumSustainedHedgeExposureBps
        )),
        worstAllInFeeEfficiencyBps: Math.min(...efficiencies),
        meanAllInFeeEfficiencyBps: Math.trunc(
            efficiencies.reduce((sum, value) => sum + value, 0) / efficiencies.length,
        ),
        maximumModeledRangeImpactBps: Math.max(
            ...periods.map((period) => period.metrics.maximumModeledImpactBps),
        ),
        maximumModeledRangeExecutionLossBps: Math.max(
            ...periods.map((period) => period.metrics.maximumModeledExecutionLossBps),
        ),
        totalRangeSlippageGuardBreaches: periods.reduce(
            (sum, period) => sum + period.metrics.slippageGuardBreaches,
            0,
        ),
        maximumCriticalDriftStreak: Math.max(
            ...summaries.map((summary) => summary.maximumCriticalDriftStreak),
        ),
        maximumHedgeExposureBps: Math.max(
            ...summaries.map((summary) => summary.maximumHedgeExposureBps),
        ),
        maximumSustainedHedgeExposureBps: Math.max(
            ...summaries.map((summary) => summary.maximumSustainedHedgeExposureBps),
        ),
        minimumHealthFactorBps: Math.min(
            ...summaries.map((summary) => summary.minimumHealthFactorBps ?? Number.MAX_SAFE_INTEGER),
        ),
        executionFailureCount: summaries.reduce(
            (sum, summary) => sum + summary.executionFailureCount,
            0,
        ),
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const optimizationRead = readVerifiedDnOptimization(requireString(args, 'optimization'));
    const contextRead = readDnContext(requireString(args, 'dn-context'));
    const datasetPaths = requireString(args, 'datasets').split(',').map((item) => item.trim());
    if (datasetPaths.length === 0 || datasetPaths.some((item) => item.length === 0)) {
        throw new Error('--datasets must contain at least one dataset path');
    }
    const datasetReads = datasetPaths.map((item) => readVerifiedDataset(item));
    const datasets = datasetReads.map((item) => item.payload);
    assertCompatibleDnSensitivityDatasets(datasets);
    const poolEconomics = datasets.map(resolveDatasetPoolEconomics);
    if (poolEconomics.some((item) => item.poolFeeBps !== poolEconomics[0].poolFeeBps)) {
        throw new Error('DN execution sensitivity datasets use different pool fees');
    }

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
    const capitalReferenceConfig = completeStrategyConfig({
        ...datasets[0].strategyConfig,
        ...optimization.methodology.initialCapitalReferenceConfig,
        tickSpacing: datasets[0].strategyConfig.tickSpacing,
    });
    const candidate = {
        strategyConfig: {
            ...capitalReferenceConfig,
            ...optimization.primaryCandidate.strategyConfig,
        },
        hedgeConfig: optimization.primaryCandidate.hedgeConfig,
    };
    const modeledDnContext = {
        ...contextRead.payload,
        ...optimization.methodology.initialDnOperationalConfig,
        swapExecutionFeeBps: poolEconomics[0].poolFeeBps,
    };
    const scenarios = [];
    for (const liquidityShareBps of liquiditySharesBps) {
        for (const impactMultiplierBps of impactMultipliersBps) {
            for (const additionalAdverseExecutionBps of adverseExecutionBps) {
                const periods = evaluateCandidate(
                    candidate,
                    datasets,
                    modeledDnContext,
                    liquidityShareBps,
                    capitalReferenceConfig,
                    { impactMultiplierBps, additionalAdverseExecutionBps },
                );
                scenarios.push({
                    liquidityShareBps,
                    impactMultiplierBps,
                    additionalAdverseExecutionBps,
                    periods: periods.map((period, index) => ({
                        dataset: datasetReads[index].resolved,
                        observationsSha256: datasets[index].integrity.observationsSha256,
                        fromTimestamp: datasets[index].source.fromTimestamp,
                        toTimestamp: datasets[index].source.toTimestamp,
                        metrics: {
                            allInFeeEfficiencyBps: period.dnEconomics.allInFeeEfficiencyBps,
                            confirmedLpFeesBase: period.dnEconomics.confirmedLpFeesBase,
                            rangeExecutionCostBase: period.dnEconomics.rangeExecutionCostBase,
                            cumulativeBorrowInterestBase:
                                period.dnEconomics.cumulativeBorrowInterestBase,
                            cumulativeHedgeSwapCostBase:
                                period.dnEconomics.cumulativeHedgeSwapCostBase,
                            cumulativeFlashLoanPremiumBase:
                                period.dnEconomics.cumulativeFlashLoanPremiumBase,
                            rangeFeeFrictionSurplusBps:
                                period.metrics.feeFrictionSurplusBps,
                            rangeRebalances: period.metrics.rebalances,
                            averageAppliedRangeWidthTicks:
                                period.metrics.averageAppliedRangeWidthTicks,
                            minimumAppliedRangeWidthTicks:
                                period.metrics.minimumAppliedRangeWidthTicks,
                            maximumAppliedRangeWidthTicks:
                                period.metrics.maximumAppliedRangeWidthTicks,
                            maximumModeledRangeImpactBps:
                                period.metrics.maximumModeledImpactBps,
                            rangeSlippageGuardBreaches:
                                period.metrics.slippageGuardBreaches,
                            executionFailureCount: period.summary.executionFailureCount,
                            minimumHealthFactorBps: period.summary.minimumHealthFactorBps,
                            maximumCriticalDriftStreak:
                                period.summary.maximumCriticalDriftStreak,
                            maximumHedgeExposureBps: period.summary.maximumHedgeExposureBps,
                            maximumSustainedHedgeExposureBps:
                                period.summary.maximumSustainedHedgeExposureBps,
                        },
                    })),
                    summary: dnScenarioSummary(
                        periods,
                        modeledDnContext.hfRepairTriggerBps,
                    ),
                });
            }
        }
    }

    const report = {
        schema: 'liquidhub.range-strategy-dn-execution-sensitivity.v1',
        generatedAt: new Date().toISOString(),
        methodology: {
            candidateFrozen: true,
            candidateRetuned: false,
            objective: 'stress the frozen DN candidate against position size, range and hedge impact, and adverse execution while retaining Aave safety gates',
            includedCosts: [
                'range DEX fee and impact',
                'Aave borrow interest',
                'hedge DEX fee and impact',
                'flash-loan premium',
            ],
            liquidHubCommissionIncluded: false,
            gasIncluded: false,
            keeperBountiesIncluded: false,
            coverageIsDiagnosticOnly: true,
            aaveContextExact: contextRead.payload.exact === true,
        },
        optimization: {
            path: optimizationRead.resolved,
            payloadSha256: optimization.integrity.payloadSha256,
            primaryCandidateId: optimization.primaryCandidateId,
            strategyConfig: optimization.primaryCandidate.strategyConfig,
            hedgeConfig: optimization.primaryCandidate.hedgeConfig,
        },
        dnContext: {
            path: contextRead.resolved,
            payloadSha256: sha256(contextRead.payload),
            source: contextRead.payload.source,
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
        : path.join(DATA_ROOT, 'dn-execution-sensitivity.json');
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`DN execution sensitivity written: ${written}\n`);
    process.stdout.write(`Scenarios: ${scenarios.length}\n`);
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`DN execution sensitivity failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    assertCompatibleDnSensitivityDatasets,
    dnScenarioSummary,
};

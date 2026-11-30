#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const { isDeepStrictEqual } = require('node:util');
const path = require('node:path');
const { ACTION } = require('./model');
const { analyzeVariant } = require('./analyze-historical-economics');
const { simulateHybrid } = require('./calibrate-history');
const { readVerifiedDevelopmentOptimization } = require('./validate-development-holdout');
const {
    DATA_ROOT,
    atomicWriteJson,
    parseArgs,
    readVerifiedDataset,
    requireString,
    sha256,
} = require('./io');

function readDnContext(filePath) {
    const resolved = path.resolve(filePath);
    const payload = JSON.parse(fs.readFileSync(resolved, 'utf8'));
    if (payload.schema !== 'liquidhub.range-strategy-dn-context.v1') {
        throw new Error('Unsupported DN context schema');
    }
    if (payload.exact === true) throw new Error('Predeployment DN projection must not claim an exact live position context');
    return { payload, resolved };
}

function summarizeActions(decisions) {
    const summary = Object.fromEntries(Object.values(ACTION).map((action) => [action, 0]));
    const proposed = Object.fromEntries(Object.values(ACTION).map((action) => [action, 0]));
    const reasons = {};
    const executionFailures = {};
    let minimumHealthFactorBps = Number.MAX_SAFE_INTEGER;
    let maximumHedgeDriftBps = 0;
    let maximumHedgeExposureBps = 0;
    let maximumSustainedHedgeExposureBps = 0;
    let maximumLpHedgeExposureBps = 0;
    let maximumSustainedLpHedgeExposureBps = 0;
    let maximumUnresolvedCriticalDriftBps = 0;
    let criticalDriftStreak = 0;
    let maximumCriticalDriftStreak = 0;
    for (const decision of decisions) {
        summary[decision.action] = (summary[decision.action] || 0) + 1;
        proposed[decision.proposedAction || decision.action] = (
            proposed[decision.proposedAction || decision.action] || 0
        ) + 1;
        reasons[decision.reason] = (reasons[decision.reason] || 0) + 1;
        if (decision.dnExecutionFeasible === false) {
            const key = decision.dnExecutionReason || 'UNKNOWN';
            executionFailures[key] = (executionFailures[key] || 0) + 1;
        }
        if (Number.isInteger(decision.dnHealthFactorBpsAfter)) {
            minimumHealthFactorBps = Math.min(minimumHealthFactorBps, decision.dnHealthFactorBpsAfter);
        }
        if (Number.isInteger(decision.dnHedgeDriftBpsAfter)) {
            maximumHedgeDriftBps = Math.max(maximumHedgeDriftBps, decision.dnHedgeDriftBpsAfter);
            if (Number.isInteger(decision.dnHedgeExposureBpsAfter)) {
                const totalEquityExposureBps = Number.isInteger(
                    decision.dnTotalEquityHedgeExposureBpsAfter,
                )
                    ? decision.dnTotalEquityHedgeExposureBpsAfter
                    : decision.dnHedgeExposureBpsAfter;
                maximumHedgeExposureBps = Math.max(
                    maximumHedgeExposureBps,
                    totalEquityExposureBps,
                );
                maximumLpHedgeExposureBps = Math.max(
                    maximumLpHedgeExposureBps,
                    decision.dnHedgeExposureBpsAfter,
                );
            }
            const unresolved = decision.dnHedgeDriftBpsAfter > decision.dnCriticalHedgeBps
                && decision.dnHedgeExposureBpsAfter >= (decision.dnMinHedgeDeltaBps || 0)
                && decision.action !== ACTION.HF_REPAIR;
            if (unresolved) {
                criticalDriftStreak += 1;
                maximumUnresolvedCriticalDriftBps = Math.max(
                    maximumUnresolvedCriticalDriftBps,
                    decision.dnHedgeDriftBpsAfter,
                );
                if (criticalDriftStreak >= 2) {
                    const totalEquityExposureBps = Number.isInteger(
                        decision.dnTotalEquityHedgeExposureBpsAfter,
                    )
                        ? decision.dnTotalEquityHedgeExposureBpsAfter
                        : decision.dnHedgeExposureBpsAfter;
                    maximumSustainedHedgeExposureBps = Math.max(
                        maximumSustainedHedgeExposureBps,
                        totalEquityExposureBps,
                    );
                    maximumSustainedLpHedgeExposureBps = Math.max(
                        maximumSustainedLpHedgeExposureBps,
                        decision.dnHedgeExposureBpsAfter,
                    );
                }
            } else criticalDriftStreak = 0;
            maximumCriticalDriftStreak = Math.max(maximumCriticalDriftStreak, criticalDriftStreak);
        }
    }
    return {
        actions: summary,
        proposedActions: proposed,
        reasons,
        executionFailures,
        executionFailureCount: Object.values(executionFailures).reduce((sum, count) => sum + count, 0),
        minimumHealthFactorBps:
            minimumHealthFactorBps === Number.MAX_SAFE_INTEGER ? null : minimumHealthFactorBps,
        maximumHedgeDriftBps,
        maximumHedgeExposureBps,
        maximumSustainedHedgeExposureBps,
        maximumLpHedgeExposureBps,
        maximumSustainedLpHedgeExposureBps,
        maximumUnresolvedCriticalDriftBps,
        maximumCriticalDriftStreak,
    };
}

function assertCompatibleDnDatasets(datasets) {
    if (datasets.length < 2) throw new Error('At least two DN datasets are required');
    const first = datasets[0];
    if (first.strategyConfig.profile !== 'DELTA_NEUTRAL') throw new Error('Expected Delta Neutral datasets');
    const fingerprints = new Set();
    for (const dataset of datasets) {
        if (dataset.strategyConfig.profile !== 'DELTA_NEUTRAL') throw new Error('Expected Delta Neutral datasets');
        if (dataset.source.poolAddress !== first.source.poolAddress || dataset.source.chainId !== first.source.chainId) {
            throw new Error('DN datasets must use the same pool and chain');
        }
        const fingerprint = dataset.integrity.observationsSha256;
        if (!fingerprint || fingerprints.has(fingerprint)) {
            throw new Error('DN datasets must be distinct');
        }
        if (!isDeepStrictEqual(dataset.strategyConfig, first.strategyConfig)) {
            throw new Error('DN datasets must share the same baseline strategy configuration');
        }
        const { fromTimestamp, toTimestamp } = dataset.source;
        if (!Number.isSafeInteger(fromTimestamp) || !Number.isSafeInteger(toTimestamp) || fromTimestamp >= toTimestamp) {
            throw new Error('Invalid DN dataset period');
        }
        for (const previous of datasets.slice(0, datasets.indexOf(dataset))) {
            if (fromTimestamp < previous.source.toTimestamp && previous.source.fromTimestamp < toTimestamp) {
                throw new Error('DN projection periods must not overlap');
            }
        }
        fingerprints.add(fingerprint);
    }
}

function projectionChecks(current, selected, selectedConfig) {
    const selectedRangeActions = selected.reduce((sum, period) => (
        sum + period.summary.actions[ACTION.RANGE_AND_HEDGE]
    ), 0);
    const currentRangeActions = current.reduce((sum, period) => (
        sum + period.summary.actions[ACTION.RANGE_AND_HEDGE]
    ), 0);
    const selectedRepairs = selected.reduce((sum, period) => sum + period.summary.actions[ACTION.HF_REPAIR], 0);
    const currentRepairs = current.reduce((sum, period) => sum + period.summary.actions[ACTION.HF_REPAIR], 0);
    const checks = {
        improvesManagementAlphaInEveryPeriod: selected.every((period, index) => (
            period.metrics.managementAlphaBps > current[index].metrics.managementAlphaBps
        )),
        positiveManagementAlphaInEveryPeriod: selected.every(
            (period) => period.metrics.managementAlphaBps > 0,
        ),
        positiveFeeFrictionSurplusInEveryPeriod: selected.every(
            (period) => period.metrics.feeFrictionSurplusBps > 0,
        ),
        reducesRangeAndHedgeActions: selectedRangeActions < currentRangeActions,
        rangeAndHedgeActivityInEveryPeriod: selected.every(
            (period) => period.summary.actions[ACTION.RANGE_AND_HEDGE] > 0,
        ),
        hedgeMaintenanceActivityInEveryPeriod: selected.every((period) => (
            period.summary.actions[ACTION.HEDGE_ONLY] + period.summary.actions[ACTION.RANGE_AND_HEDGE] > 0
        )),
        noModeledExecutionFailure: selected.every(
            (period) => (period.summary.executionFailureCount || 0) === 0,
        ),
        repairsDoNotIncrease: selectedRepairs <= currentRepairs,
        healthFactorStaysAboveLiquidation: selected.every((period) => (
            period.summary.minimumHealthFactorBps == null
            || period.summary.minimumHealthFactorBps >= 10_000
        )),
        adaptiveComponentsRemainEnabled:
            selectedConfig.learningInfluenceBps > 0 && selectedConfig.maxSkewBps > 0,
    };
    return {
        ...checks,
        passed: Object.values(checks).every(Boolean),
        selectedRangeAndHedgeActions: selectedRangeActions,
        currentRangeAndHedgeActions: currentRangeActions,
        selectedHfRepairs: selectedRepairs,
        currentHfRepairs: currentRepairs,
    };
}

function evaluatePeriod(dataset, config, dnContext, name) {
    const decisions = simulateHybrid(config, dataset.observations, dnContext, { dynamicDnContext: true });
    return {
        name,
        metrics: analyzeVariant(name, decisions, { ...dataset, strategyConfig: config }, 0, 0),
        summary: summarizeActions(decisions),
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const optimizationRead = readVerifiedDevelopmentOptimization(requireString(args, 'optimization'));
    const contextRead = readDnContext(requireString(args, 'dn-context'));
    const datasetReads = [
        readVerifiedDataset(requireString(args, 'development-a')),
        readVerifiedDataset(requireString(args, 'development-b')),
    ];
    if (typeof args.holdout === 'string') datasetReads.push(readVerifiedDataset(args.holdout));
    const datasets = datasetReads.map((item) => item.payload);
    assertCompatibleDnDatasets(datasets);

    const currentConfig = datasets[0].strategyConfig;
    const selectedConfig = {
        ...currentConfig,
        ...optimizationRead.payload.primaryCandidate.config,
        profile: 'DELTA_NEUTRAL',
        dnMinStressHfBps: currentConfig.dnMinStressHfBps,
    };
    const current = datasets.map((dataset, index) => evaluatePeriod(
        dataset,
        currentConfig,
        contextRead.payload,
        `current-${index + 1}`,
    ));
    const selected = datasets.map((dataset, index) => evaluatePeriod(
        dataset,
        selectedConfig,
        contextRead.payload,
        `selected-${index + 1}`,
    ));
    const checks = projectionChecks(current, selected, selectedConfig);

    const report = {
        schema: 'liquidhub.range-strategy-dn-predeployment-projection.v1',
        generatedAt: new Date().toISOString(),
        methodology: {
            exactEconomicEvidence: false,
            rangeLegOnly: true,
            dynamicSyntheticHedgeContext: true,
            contextSource: contextRead.payload.source,
            limitation: 'The pool is not deployed, so debt, collateral, hedge turnover, borrow cost and health-factor paths are synthetic. This projection validates range-parameter behavior and Aave safety gating, not exact DN PnL.',
            requiresLiveObservationAfterDeployment: true,
        },
        optimization: {
            path: optimizationRead.resolved,
            payloadSha256: optimizationRead.payload.integrity.payloadSha256,
            primaryCandidateId: optimizationRead.payload.primaryCandidateId,
        },
        dnContext: {
            path: contextRead.resolved,
            exact: contextRead.payload.exact === true,
            source: contextRead.payload.source,
        },
        datasets: datasetReads.map((item) => ({
            path: item.resolved,
            observationsSha256: item.payload.integrity.observationsSha256,
            fromTimestamp: item.payload.source.fromTimestamp,
            toTimestamp: item.payload.source.toTimestamp,
        })),
        currentConfig,
        selectedConfig,
        current,
        selected,
        checks,
        rangeParameterProjectionPassed: checks.passed,
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, 'dn-predeployment-range-parameter-projection.json');
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`DN predeployment projection written: ${written}\n`);
    process.stdout.write(`Range parameter projection passed: ${report.rangeParameterProjectionPassed}\n`);
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`DN projection failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    assertCompatibleDnDatasets,
    projectionChecks,
    readDnContext,
    summarizeActions,
};

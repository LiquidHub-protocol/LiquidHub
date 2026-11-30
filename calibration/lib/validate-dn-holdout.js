#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {
    aggregateDnMetrics,
    candidateKey,
    completeHedgeConfig,
    completeStrategyConfig,
    evaluateCandidate,
    fixedRangeDevelopmentBenchmarks,
    makeBenchmarkContext,
} = require('./optimize-dn-development');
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
const { assertStrategyConfigDeployable } = require('./strategy-config-validation');

function readVerifiedDnOptimization(filePath) {
    const resolved = path.resolve(filePath);
    const payload = JSON.parse(fs.readFileSync(resolved, 'utf8'));
    if (payload.schema !== 'liquidhub.range-strategy-dn-development-optimization.v1') {
        throw new Error('Unsupported DN development optimization schema');
    }
    const { integrity, ...unsigned } = payload;
    if (!integrity || integrity.payloadSha256 !== sha256(unsigned)) {
        throw new Error('DN development optimization checksum mismatch');
    }
    if (payload.methodology?.holdoutDatasetRead !== false) {
        throw new Error('DN candidate was not frozen independently from the holdout');
    }
    if (!payload.primaryCandidate?.robustness?.qualifiesFeeAndSafety) {
        throw new Error('Frozen DN candidate did not cross the fee pivot and all Aave safety gates');
    }
    assertStrategyConfigDeployable(
        payload.primaryCandidate.strategyConfig,
        'Frozen DN primary candidate',
    );
    const expectedId = candidateKey(payload.primaryCandidate).slice(0, 16);
    if (expectedId !== payload.primaryCandidateId || expectedId !== payload.primaryCandidate.id) {
        throw new Error('Frozen DN candidate identity mismatch');
    }
    return { payload, resolved };
}

function assertObservationCompatibility(development, holdout) {
    for (const field of ['poolAddress', 'token0', 'token1']) {
        if (
            String(development.source[field]).toLowerCase()
            !== String(holdout.source[field]).toLowerCase()
        ) throw new Error(`DN holdout uses another ${field}`);
    }
    if (String(development.source.chainId) !== String(holdout.source.chainId)) {
        throw new Error('DN holdout uses another chain');
    }
    for (const field of [
        'epochSeconds',
        'tacticalHorizonSeconds',
        'strategicHorizonSeconds',
        'token0Decimals',
        'token1Decimals',
        'tickSpacing',
    ]) {
        if (development.strategyConfig[field] !== holdout.strategyConfig[field]) {
            throw new Error(`DN holdout observation configuration differs for ${field}`);
        }
    }
}

function assertUntouchedHoldout(optimization, holdout) {
    if (holdout.strategyConfig.profile !== 'DELTA_NEUTRAL') {
        throw new Error('DN holdout must use the Delta Neutral profile');
    }
    for (const development of optimization.developmentDatasets) {
        if (development.observationsSha256 === holdout.integrity.observationsSha256) {
            throw new Error('DN holdout duplicates a development dataset');
        }
        const overlap = development.fromTimestamp < holdout.source.toTimestamp
            && holdout.source.fromTimestamp < development.toTimestamp;
        if (overlap) throw new Error('DN holdout overlaps a development period');
    }
    const developmentPath = optimization.developmentDatasets[0]?.path;
    if (!developmentPath) throw new Error('DN optimization is missing development provenance');
    const development = readVerifiedDataset(developmentPath).payload;
    // Strategy knobs are replay inputs, not market observations. The frozen development
    // baseline is applied below; only fields that shape the collected series must match.
    assertObservationCompatibility(development, holdout);
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const optimizationRead = readVerifiedDnOptimization(requireString(args, 'optimization'));
    const holdoutRead = readVerifiedDataset(requireString(args, 'holdout'));
    const contextRead = readDnContext(requireString(args, 'dn-context'));
    assertUntouchedHoldout(optimizationRead.payload, holdoutRead.payload);

    const capitalReferenceConfig = optimizationRead.payload.methodology
        ?.initialCapitalReferenceConfig;
    if (!capitalReferenceConfig || capitalReferenceConfig.profile !== 'DELTA_NEUTRAL') {
        throw new Error('Frozen DN optimization is missing its capital reference configuration');
    }
    const poolEconomics = resolveDatasetPoolEconomics(holdoutRead.payload);
    const liquidityShareBps = optimizationRead.payload.methodology.initialLiquidityShareBps;
    if (!Number.isInteger(liquidityShareBps) || liquidityShareBps <= 0) {
        throw new Error('Frozen DN optimization is missing its initial liquidity share');
    }
    const baselineStrategy = completeStrategyConfig({
        ...capitalReferenceConfig,
        tickSpacing: holdoutRead.payload.strategyConfig.tickSpacing,
    });
    const operationalContext = optimizationRead.payload.methodology
        ?.initialDnOperationalConfig;
    const hedgeReferenceConfig = optimizationRead.payload.methodology
        ?.initialHedgeReferenceConfig;
    if (!operationalContext || !hedgeReferenceConfig) {
        throw new Error('Frozen DN optimization is missing its operational hedge baseline');
    }
    const baselineHedge = completeHedgeConfig(
        contextRead.payload,
        hedgeReferenceConfig,
    );
    const selectedStrategy = completeStrategyConfig({
        ...baselineStrategy,
        ...optimizationRead.payload.primaryCandidate.strategyConfig,
        profile: 'DELTA_NEUTRAL',
    });
    const selectedHedge = completeHedgeConfig(
        contextRead.payload,
        optimizationRead.payload.primaryCandidate.hedgeConfig,
    );
    const modeledDnContext = {
        ...contextRead.payload,
        ...operationalContext,
        swapExecutionFeeBps: poolEconomics.poolFeeBps,
    };
    const currentPeriods = evaluateCandidate({
        strategyConfig: baselineStrategy,
        hedgeConfig: baselineHedge,
    }, [holdoutRead.payload], modeledDnContext, liquidityShareBps, baselineStrategy);
    const selectedPeriods = evaluateCandidate({
        strategyConfig: selectedStrategy,
        hedgeConfig: selectedHedge,
    }, [holdoutRead.payload], modeledDnContext, liquidityShareBps, baselineStrategy);
    const fixedRangeBenchmarks = fixedRangeDevelopmentBenchmarks(
        [holdoutRead.payload],
        liquidityShareBps,
        baselineStrategy,
        modeledDnContext,
    );
    const holdoutBenchmarkContext = makeBenchmarkContext(fixedRangeBenchmarks);
    const robustness = aggregateDnMetrics(
        selectedPeriods,
        currentPeriods,
        selectedStrategy,
        selectedHedge,
        modeledDnContext.hfRepairTriggerBps,
        holdoutBenchmarkContext,
    );

    const report = {
        schema: 'liquidhub.range-strategy-dn-untouched-holdout-validation.v1',
        validatedAt: new Date().toISOString(),
        methodology: {
            candidateFrozenBeforeHoldout: true,
            noRetuningOnHoldout: true,
            exactEconomicEvidence: false,
            dynamicSyntheticHedgeContext: true,
            fixedInitialCapitalPerPeriod: true,
            selectionObjective: 'confirmed LP fees minus range execution, Aave borrow interest, hedge execution and flash-loan premiums, with independent Aave safety and liveness gates; LVR is reported separately',
            limitation: 'The historical range data are untouched, while the predeployment Aave state remains synthetic. Mainnet observation is still required before public opening, without creating a deployment or runtime lock.',
        },
        optimization: {
            path: optimizationRead.resolved,
            payloadSha256: optimizationRead.payload.integrity.payloadSha256,
            primaryCandidateId: optimizationRead.payload.primaryCandidateId,
        },
        holdout: {
            path: holdoutRead.resolved,
            chainId: holdoutRead.payload.source.chainId,
            poolAddress: holdoutRead.payload.source.poolAddress,
            fromTimestamp: holdoutRead.payload.source.fromTimestamp,
            toTimestamp: holdoutRead.payload.source.toTimestamp,
            observationsSha256: holdoutRead.payload.integrity.observationsSha256,
            observations: holdoutRead.payload.observations.length,
            initialLiquidityShareBps: liquidityShareBps,
        },
        dnContext: {
            path: contextRead.resolved,
            source: contextRead.payload.source,
            exact: contextRead.payload.exact === true,
            payloadSha256: sha256(contextRead.payload),
        },
        current: {
            strategyConfig: baselineStrategy,
            hedgeConfig: baselineHedge,
            periods: currentPeriods,
        },
        selected: {
            strategyConfig: selectedStrategy,
            hedgeConfig: selectedHedge,
            periods: selectedPeriods,
            robustness,
        },
        fixedRangeHoldoutBenchmarks: fixedRangeBenchmarks,
        checks: robustness,
        holdoutAccepted: robustness.qualifiesFeeAndSafety,
        advisoryOnly: true,
        deploymentBlocked: false,
        runtimeBlocked: false,
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, 'dn-untouched-holdout-validation.json');
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`DN untouched holdout validation written: ${written}\n`);
    process.stdout.write(`Holdout accepted: ${report.holdoutAccepted}\n`);
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`DN holdout validation failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    assertObservationCompatibility,
    assertUntouchedHoldout,
    readVerifiedDnOptimization,
};

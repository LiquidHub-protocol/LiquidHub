#!/usr/bin/env node
'use strict';

const os = require('node:os');
const path = require('node:path');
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
const {
    ACTION,
    alignedRange,
    dnCapitalAllocationForEquity,
} = require('./model');
const { buildDnContext } = require('./replay-history');
const { fixedRangeDecisions } = require('./validate-calibration');
const { readDnContext, summarizeActions } = require('./validate-dn-projection');
const {
    DATA_ROOT,
    atomicWriteJson,
    loadPoolEnvironment,
    parseArgs,
    parseStrategyConfig,
    readVerifiedDataset,
    resolveDatasetPoolEconomics,
    requireString,
    sha256,
} = require('./io');
const {
    DEFAULT_LIQUIDITY_SHARE_BPS,
    FIXED_RANGE_BENCHMARKS,
    WIDE_FIXED_RANGE_BENCHMARKS,
} = require('./optimization-constants');
const {
    assertStrategyConfigDeployable,
    isStrategyConfigDeployable,
} = require('./strategy-config-validation');

const DN_DEVELOPMENT_GATES = Object.freeze({
    maximumCriticalDriftStreak: 16,
    maximumInstantaneousHedgeExposureBps: 5000,
    maximumSustainedHedgeExposureBps: 2500,
});
const DN_FREQUENCY_DIAGNOSTICS = Object.freeze({
    maximumAverageRangeActionsPerDayBps: 10_000,
    maximumRangeActionsInRolling24h: 2,
    referenceHedgeActionsPerPeriod: 400,
});
const DN_COVERAGE_DIAGNOSTIC_BPS = 9500;

const HEDGE_FIELDS = Object.freeze([
    'adjustThresholdBps',
    'criticalHedgeBps',
    'cooldownSeconds',
    'operationalHfBufferBps',
]);

function completeStrategyConfig(config) {
    return {
        ...config,
        ...publicConfig(config),
        profile: 'DELTA_NEUTRAL',
        tailRiskBps: config.tailRiskBps,
        learningInfluenceBps: config.learningInfluenceBps,
        maxLearningInfluenceBps: config.maxLearningInfluenceBps,
        maxCenterMoveBps: config.maxCenterMoveBps,
        maxWidthChangeBps: config.maxWidthChangeBps,
        dnMinStressHfBps: config.dnMinStressHfBps,
    };
}

function completeHedgeConfig(context, overrides = {}) {
    const merged = { ...context, ...overrides };
    return Object.fromEntries(HEDGE_FIELDS.map((field) => [field, merged[field]]));
}

function isHedgeConfigDeployable(config, maximumOperationalHfBufferBps = 30_000) {
    return Number.isInteger(config.adjustThresholdBps)
        && config.adjustThresholdBps >= 100
        && config.adjustThresholdBps <= 2000
        && Number.isInteger(config.criticalHedgeBps)
        && config.criticalHedgeBps >= 250
        && config.criticalHedgeBps <= 3000
        && config.criticalHedgeBps >= config.adjustThresholdBps + 250
        && Number.isInteger(config.cooldownSeconds)
        && config.cooldownSeconds >= 0
        && config.cooldownSeconds <= 86_400
        && Number.isInteger(config.operationalHfBufferBps)
        && config.operationalHfBufferBps >= 0
        && config.operationalHfBufferBps <= maximumOperationalHfBufferBps;
}

function parseDnOperationalEnvironment(env) {
    const integer = (key, minimum, maximum) => {
        const value = Number(env[key]);
        if (!Number.isInteger(value) || value < minimum || value > maximum) {
            throw new Error(`${key} must be an integer between ${minimum} and ${maximum}`);
        }
        return value;
    };
    const config = {
        hedgeTargetBps: integer('HEDGE_TARGET_BPS', 1, 10_000),
        adjustThresholdBps: integer('HEDGE_ADJUST_BPS', 100, 2000),
        criticalHedgeBps: integer('HEDGE_CRITICAL_BPS', 250, 3000),
        hfRepairTriggerBps: integer('HF_REPAIR_TRIGGER_BPS', 1, 30_000),
        reserveHfTargetBps: integer('HF_REPAIR_TARGET_BPS', 1, 30_000),
        operationalHfBufferBps: integer('HEDGE_OPERATIONAL_HF_BUFFER_BPS', 0, 30_000),
        liquidationThresholdBps: integer('LIQ_THRESHOLD_BPS', 1, 10_000),
        swapSlippageBps: integer('SWAP_SLIPPAGE_BPS', 1, 10_000),
        cooldownSeconds: integer('HEDGE_ADJUST_COOLDOWN', 0, 86_400),
    };
    if (config.criticalHedgeBps < config.adjustThresholdBps + 250) {
        throw new Error('HEDGE_CRITICAL_BPS must be at least 250 bps above HEDGE_ADJUST_BPS');
    }
    if (config.hfRepairTriggerBps >= config.reserveHfTargetBps) {
        throw new Error('HF_REPAIR_TRIGGER_BPS must stay below HF_REPAIR_TARGET_BPS');
    }
    if (config.reserveHfTargetBps + config.operationalHfBufferBps > 30_000) {
        throw new Error('HF target plus operational buffer must not exceed 30000 bps');
    }
    return config;
}

function candidateKey(candidate) {
    return sha256({
        strategyConfig: completeStrategyConfig(candidate.strategyConfig),
        hedgeConfig: candidate.hedgeConfig,
    });
}

function signedBps(numerator, denominator) {
    if (denominator <= 0n) return 0;
    return Number((numerator * 10_000n) / denominator);
}

function dnEconomics(metrics, decisions) {
    const initialHedgeEquityBase = BigInt(decisions[0].dnNetEquityBaseAfter);
    const finalHedgeEquityBase = BigInt(decisions.at(-1).dnNetEquityBaseAfter);
    const initialLpBase = BigInt(metrics.initialPortfolioUsd8);
    const finalRangeLegBase = BigInt(metrics.netBeforeOperationalGasUsd8);
    const initialTotalBase = initialLpBase + initialHedgeEquityBase;
    const finalTotalBase = finalRangeLegBase + finalHedgeEquityBase;
    const finalDecision = decisions.at(-1);
    const confirmedLpFeesBase = BigInt(metrics.confirmedShadowFeesUsd8);
    const rangeExecutionCostBase = BigInt(metrics.modeledTransitionCostUsd8);
    const borrowInterestBase = BigInt(finalDecision.dnCumulativeBorrowInterestBase || '0');
    const hedgeSwapCostBase = BigInt(finalDecision.dnCumulativeHedgeSwapCostBase || '0');
    const flashLoanPremiumBase = BigInt(finalDecision.dnCumulativeFlashLoanPremiumBase || '0');
    const includedExecutionCostsBase = rangeExecutionCostBase + borrowInterestBase
        + hedgeSwapCostBase + flashLoanPremiumBase;
    const allInFeeEfficiencyBase = confirmedLpFeesBase - includedExecutionCostsBase;
    return {
        initialHedgeEquityBase: initialHedgeEquityBase.toString(),
        finalHedgeEquityBase: finalHedgeEquityBase.toString(),
        hedgeEquityChangeBase: (finalHedgeEquityBase - initialHedgeEquityBase).toString(),
        syntheticInitialTotalBase: initialTotalBase.toString(),
        syntheticFinalTotalBase: finalTotalBase.toString(),
        syntheticNetReturnBps: signedBps(finalTotalBase - initialTotalBase, initialTotalBase),
        confirmedLpFeesBase: confirmedLpFeesBase.toString(),
        rangeExecutionCostBase: rangeExecutionCostBase.toString(),
        cumulativeBorrowInterestBase: borrowInterestBase.toString(),
        cumulativeHedgeSwapCostBase: hedgeSwapCostBase.toString(),
        cumulativeFlashLoanPremiumBase: flashLoanPremiumBase.toString(),
        includedExecutionCostsBase: includedExecutionCostsBase.toString(),
        allInFeeEfficiencyBase: allInFeeEfficiencyBase.toString(),
        allInFeeEfficiencyBps: signedBps(allInFeeEfficiencyBase, initialTotalBase),
    };
}

function evaluatePeriod(
    dataset,
    strategyConfig,
    dnContext,
    name,
    liquidityShareBps,
    capitalReferenceConfig = dataset.strategyConfig,
    economicOverrides = {},
) {
    const normalizedInitialValue1 = referenceInitialPositionValue1(
        capitalReferenceConfig,
        dataset.observations[0],
        liquidityShareBps,
    );
    const decisions = simulateHybrid(
        strategyConfig,
        dataset.observations,
        dnContext,
        {
            dynamicDnContext: true,
            initialPositionValue1: normalizedInitialValue1,
        },
    );
    const metrics = analyzeVariant(
        name,
        decisions,
        { ...dataset, strategyConfig },
        0,
        0,
        economicOverrides,
    );
    return {
        name,
        metrics,
        summary: summarizeActions(decisions),
        dnEconomics: dnEconomics(metrics, decisions),
    };
}

function evaluateCandidate(
    candidate,
    datasets,
    dnContext,
    liquidityShareBps = DEFAULT_LIQUIDITY_SHARE_BPS,
    capitalReferenceConfig = datasets[0].strategyConfig,
    economicOverrides = {},
) {
    const strategyConfig = completeStrategyConfig(candidate.strategyConfig);
    const hedgeConfig = completeHedgeConfig(dnContext, candidate.hedgeConfig);
    const mergedContext = {
        ...dnContext,
        ...hedgeConfig,
        impactMultiplierBps: economicOverrides.impactMultiplierBps
            ?? dnContext.impactMultiplierBps
            ?? 10_000,
        additionalAdverseExecutionBps: economicOverrides.additionalAdverseExecutionBps
            ?? dnContext.additionalAdverseExecutionBps
            ?? 0,
    };
    return datasets.map((dataset, index) => evaluatePeriod(
        dataset,
        strategyConfig,
        mergedContext,
        `dn-period-${index + 1}`,
        liquidityShareBps,
        capitalReferenceConfig,
        economicOverrides,
    ));
}

function aggregateDnMetrics(
    periods,
    currentPeriods,
    strategyConfig,
    hedgeConfig,
    hfRepairTriggerBps,
    benchmarkContext,
) {
    const rangeActions = periods.map((period) => period.summary.actions[ACTION.RANGE_AND_HEDGE]);
    const hedgeActions = periods.map((period) => period.summary.actions[ACTION.HEDGE_ONLY]);
    const repairs = periods.map((period) => period.summary.actions[ACTION.HF_REPAIR]);
    const currentRepairs = currentPeriods.map((period) => period.summary.actions[ACTION.HF_REPAIR]);
    const syntheticNets = periods.map((period) => period.dnEconomics.syntheticNetReturnBps);
    const allInFeeEfficiencies = periods.map(
        (period) => period.dnEconomics.allInFeeEfficiencyBps,
    );
    const currentAllInFeeEfficiencies = currentPeriods.map(
        (period) => period.dnEconomics.allInFeeEfficiencyBps,
    );
    const alphas = periods.map((period) => period.metrics.managementAlphaBps);
    const currentAlphas = currentPeriods.map((period) => period.metrics.managementAlphaBps);
    const feeFrictionSurpluses = periods.map((period) => period.metrics.feeFrictionSurplusBps);
    const lvrAdjustedSurpluses = periods.map(
        (period) => period.metrics.lvrAdjustedRangeEfficiencyBps,
    );
    const currentFeeFrictionSurpluses = currentPeriods.map(
        (period) => period.metrics.feeFrictionSurplusBps,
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
    const gates = {
        improvesAllInFeeEfficiencyInEveryPeriod: allInFeeEfficiencies.every(
            (value, index) => value > currentAllInFeeEfficiencies[index],
        ),
        positiveAllInFeeEfficiencyInEveryPeriod: allInFeeEfficiencies.every(
            (value) => value > 0,
        ),
        improvesRangeEfficiencyInEveryPeriod: feeFrictionSurpluses.every(
            (value, index) => value > currentFeeFrictionSurpluses[index],
        ),
        outperformsWideFixedInEveryPeriod: wideFixedAlphas.every((value) => value > 0),
        outperformsWideFixedAfterLvrInEveryPeriod: wideFixedLvrAlphas.every(
            (value) => value > 0,
        ),
        positiveFeeFrictionSurplusInEveryPeriod: feeFrictionSurpluses.every((value) => value > 0),
        respectsExecutionGuardInEveryPeriod: periods.every(
            (period) => period.metrics.slippageGuardBreaches === 0,
        ),
        confirmedCoverageInEveryPeriod: periods.every((period) => (
            period.metrics.confirmedIntervalCoverageBps
                >= DN_COVERAGE_DIAGNOSTIC_BPS
        )),
        rangeActivityObserved: rangeActions.some((count) => count > 0),
        rangeChurnWithinDailyAverage: periods.every((period) => (
            period.metrics.averageRangeActionsPerDayBps
                <= DN_FREQUENCY_DIAGNOSTICS.maximumAverageRangeActionsPerDayBps
        )),
        rangeBurstsWithinSanityLimit: periods.every((period) => (
            period.metrics.maximumRangeActionsInRolling24h
                <= DN_FREQUENCY_DIAGNOSTICS.maximumRangeActionsInRolling24h
        )),
        hedgeChurnWithinDiagnosticBudget: hedgeActions.every(
            (count) => count <= DN_FREQUENCY_DIAGNOSTICS.referenceHedgeActionsPerPeriod,
        ),
        noModeledExecutionFailure: periods.every(
            (period) => period.summary.executionFailureCount === 0,
        ),
        repairsDoNotIncrease: repairs.every((count, index) => count <= currentRepairs[index]),
        healthFactorRemainsAboveRepairTrigger: periods.every((period) => (
            period.summary.minimumHealthFactorBps == null
                || period.summary.minimumHealthFactorBps >= hfRepairTriggerBps
        )),
        criticalDriftResolvedWithinBudget: periods.every((period) => (
            period.summary.maximumCriticalDriftStreak
                <= DN_DEVELOPMENT_GATES.maximumCriticalDriftStreak
        )),
        instantaneousHedgeExposureWithinEmergencyBudget: periods.every((period) => (
            period.summary.maximumHedgeExposureBps
                <= DN_DEVELOPMENT_GATES.maximumInstantaneousHedgeExposureBps
        )),
        sustainedHedgeExposureWithinBudget: periods.every((period) => (
            period.summary.maximumSustainedHedgeExposureBps
                <= DN_DEVELOPMENT_GATES.maximumSustainedHedgeExposureBps
        )),
        hedgeThresholdsWithinExposureBudget:
            hedgeConfig.adjustThresholdBps
                <= DN_DEVELOPMENT_GATES.maximumSustainedHedgeExposureBps
                && hedgeConfig.criticalHedgeBps
                    <= DN_DEVELOPMENT_GATES.maximumSustainedHedgeExposureBps,
        adaptiveComponentsEnabled:
            strategyConfig.learningInfluenceBps > 0
                && strategyConfig.maxSkewBps > 0
                && hedgeConfig.operationalHfBufferBps > 0,
    };
    const feeAndSafetyGates = Object.entries(gates)
        .filter(([name]) => ![
            'outperformsWideFixedAfterLvrInEveryPeriod',
            'confirmedCoverageInEveryPeriod',
            'rangeActivityObserved',
            'rangeChurnWithinDailyAverage',
            'rangeBurstsWithinSanityLimit',
            'hedgeChurnWithinDiagnosticBudget',
        ].includes(name))
        .map(([, passed]) => passed);
    const qualifiesFeeAndSafety = feeAndSafetyGates.every(Boolean);
    const totalOperations = periods.reduce((sum, period) => sum
        + period.summary.actions[ACTION.RANGE_AND_HEDGE]
        + period.summary.actions[ACTION.HEDGE_ONLY]
        + period.summary.actions[ACTION.HF_REPAIR], 0);
    return {
        ...gates,
        qualifiesFeeAndSafety,
        qualifies: qualifiesFeeAndSafety,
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
        worstSyntheticNetReturnBps: Math.min(...syntheticNets),
        meanSyntheticNetReturnBps: Math.trunc(
            syntheticNets.reduce((sum, value) => sum + value, 0) / syntheticNets.length,
        ),
        worstAllInFeeEfficiencyBps: Math.min(...allInFeeEfficiencies),
        meanAllInFeeEfficiencyBps: Math.trunc(
            allInFeeEfficiencies.reduce((sum, value) => sum + value, 0)
                / allInFeeEfficiencies.length,
        ),
        worstAllInFeeEfficiencyDeltaVsCurrentBps: Math.min(
            ...allInFeeEfficiencies.map(
                (value, index) => value - currentAllInFeeEfficiencies[index],
            ),
        ),
        allInFeeEfficiencyByPeriodBps: allInFeeEfficiencies,
        allInFeeEfficiencyDeltaVsCurrentByPeriodBps: allInFeeEfficiencies.map(
            (value, index) => value - currentAllInFeeEfficiencies[index],
        ),
        worstPeriodManagementAlphaBps: Math.min(...alphas),
        meanPeriodManagementAlphaBps: Math.trunc(
            alphas.reduce((sum, value) => sum + value, 0) / alphas.length,
        ),
        minimumFeeFrictionSurplusBps: Math.min(...feeFrictionSurpluses),
        minimumConfirmedCoverageBps: Math.min(
            ...periods.map((period) => period.metrics.confirmedIntervalCoverageBps),
        ),
        maximumCriticalDriftStreak: Math.max(
            ...periods.map((period) => period.summary.maximumCriticalDriftStreak),
        ),
        maximumHedgeExposureBps: Math.max(
            ...periods.map((period) => period.summary.maximumHedgeExposureBps),
        ),
        maximumSustainedHedgeExposureBps: Math.max(
            ...periods.map((period) => period.summary.maximumSustainedHedgeExposureBps),
        ),
        maximumAverageRangeActionsPerDayBps: Math.max(
            ...periods.map((period) => period.metrics.averageRangeActionsPerDayBps),
        ),
        maximumRangeActionsInRolling24h: Math.max(
            ...periods.map((period) => period.metrics.maximumRangeActionsInRolling24h),
        ),
        minimumHealthFactorBps: Math.min(
            ...periods.map((period) => period.summary.minimumHealthFactorBps ?? Number.MAX_SAFE_INTEGER),
        ),
        totalRangeActions: rangeActions.reduce((sum, count) => sum + count, 0),
        totalHedgeActions: hedgeActions.reduce((sum, count) => sum + count, 0),
        totalHfRepairs: repairs.reduce((sum, count) => sum + count, 0),
        totalOperations,
        managementAlphaDeltaVsCurrentByPeriodBps: alphas.map(
            (value, index) => value - currentAlphas[index],
        ),
        feeEfficiencyAlphaVsWideByPeriodBps: wideFixedAlphas,
        feeEfficiencyAlphaVsBestFixedByPeriodBps: bestFixedAlphas,
        lvrAdjustedAlphaVsWideByPeriodBps: wideFixedLvrAlphas,
        lvrAdjustedAlphaVsBestFixedByPeriodBps: bestFixedLvrAlphas,
    };
}

function rankDnCandidates(left, right) {
    return Number(right.robustness.qualifiesFeeAndSafety)
            - Number(left.robustness.qualifiesFeeAndSafety)
        || Number(right.robustness.noModeledExecutionFailure)
            - Number(left.robustness.noModeledExecutionFailure)
        || right.robustness.worstAllInFeeEfficiencyBps
            - left.robustness.worstAllInFeeEfficiencyBps
        || right.robustness.meanAllInFeeEfficiencyBps
            - left.robustness.meanAllInFeeEfficiencyBps
        || right.robustness.worstAllInFeeEfficiencyDeltaVsCurrentBps
            - left.robustness.worstAllInFeeEfficiencyDeltaVsCurrentBps
        || right.robustness.worstPeriodFeeEfficiencyAlphaVsWideBps
            - left.robustness.worstPeriodFeeEfficiencyAlphaVsWideBps
        || right.robustness.meanPeriodFeeEfficiencyAlphaVsWideBps
            - left.robustness.meanPeriodFeeEfficiencyAlphaVsWideBps
        || right.robustness.worstPeriodFeeEfficiencyAlphaVsBestFixedBps
            - left.robustness.worstPeriodFeeEfficiencyAlphaVsBestFixedBps
        || right.robustness.minimumFeeFrictionSurplusBps
            - left.robustness.minimumFeeFrictionSurplusBps
        || left.robustness.totalOperations - right.robustness.totalOperations
        || left.robustness.maximumHedgeExposureBps - right.robustness.maximumHedgeExposureBps
        || left.robustness.maximumCriticalDriftStreak - right.robustness.maximumCriticalDriftStreak
        || right.robustness.minimumHealthFactorBps - left.robustness.minimumHealthFactorBps;
}

function sameDnDevelopmentPerformance(left, right) {
    const keys = [
        'worstPeriodFeeEfficiencyAlphaVsWideBps',
        'meanPeriodFeeEfficiencyAlphaVsWideBps',
        'worstPeriodFeeEfficiencyAlphaVsBestFixedBps',
        'worstAllInFeeEfficiencyBps',
        'meanAllInFeeEfficiencyBps',
        'worstAllInFeeEfficiencyDeltaVsCurrentBps',
        'minimumFeeFrictionSurplusBps',
        'minimumConfirmedCoverageBps',
        'maximumCriticalDriftStreak',
        'maximumHedgeExposureBps',
        'maximumSustainedHedgeExposureBps',
        'maximumAverageRangeActionsPerDayBps',
        'maximumRangeActionsInRolling24h',
        'minimumHealthFactorBps',
        'totalRangeActions',
        'totalHedgeActions',
        'totalHfRepairs',
        'totalOperations',
    ];
    return keys.every((key) => left.robustness[key] === right.robustness[key]);
}

function lowerMedian(values) {
    const sorted = [...new Set(values)].sort((left, right) => left - right);
    return sorted[Math.floor((sorted.length - 1) / 2)];
}

function chooseDnPlateauPrimary(ranked) {
    const qualifying = ranked.filter(
        (candidate) => candidate.robustness.qualifiesFeeAndSafety,
    );
    if (!qualifying.length) throw new Error('No DN candidate crosses the fee pivot and all Aave safety gates');
    const best = qualifying[0];
    const plateau = qualifying.filter((candidate) => sameDnDevelopmentPerformance(candidate, best));
    if (plateau.length === 1) return { primary: best, plateauSize: 1 };
    const strategyFields = [
        'minHalfRangeTicks',
        'fallbackRangeUpTicks',
        'maxHalfRangeTicks',
        'maxSkewBps',
        'minEdgeBps',
        'rebalanceCooldownSeconds',
        'maxOutOfRangeSeconds',
        'tailRiskBps',
        'learningInfluenceBps',
        'maxCenterMoveBps',
        'maxWidthChangeBps',
        'dnHedgeOnlyMinEdgeBps',
        'dnMinHedgeDeltaBps',
        'transitionCostBps',
    ];
    const hedgeFields = HEDGE_FIELDS;
    const strategyTargets = Object.fromEntries(strategyFields.map((field) => [
        field,
        lowerMedian(plateau.map((candidate) => candidate.strategyConfig[field] ?? 0)),
    ]));
    const hedgeTargets = Object.fromEntries(hedgeFields.map((field) => [
        field,
        lowerMedian(plateau.map((candidate) => candidate.hedgeConfig[field])),
    ]));
    const distance = (candidate) => (
        strategyFields.reduce((sum, field) => (
            sum + Math.abs((candidate.strategyConfig[field] ?? 0) - strategyTargets[field])
                / Math.max(strategyTargets[field], 1)
        ), 0)
        + hedgeFields.reduce((sum, field) => (
            sum + Math.abs(candidate.hedgeConfig[field] - hedgeTargets[field])
                / Math.max(hedgeTargets[field], 1)
        ), 0)
    );
    const primary = [...plateau].sort((left, right) => (
        distance(left) - distance(right) || left.id.localeCompare(right.id)
    ))[0];
    return { primary, plateauSize: plateau.length };
}

function withCandidate(baseStrategy, baseHedge, strategyOverrides = {}, hedgeOverrides = {}) {
    return {
        strategyConfig: completeStrategyConfig({ ...baseStrategy, ...strategyOverrides }),
        hedgeConfig: { ...baseHedge, ...hedgeOverrides },
    };
}

function structuralCandidates(baseStrategy, baseHedge, maximumOperationalHfBufferBps = 15_000) {
    const candidates = [];
    for (const minHalfRangeTicks of [100, 150, 200, 300, 500, 800]) {
        // DN uses the same concentrated-liquidity pool as Exposed. Keep narrow structures in the
        // search surface instead of forcing the optimizer into passive-width ranges.
        for (const maxHalfRangeTicks of [300, 400, 500, 600, 800, 1000, 1500, 1800, 2400, 3000, 4000, 5000]) {
            if (minHalfRangeTicks >= maxHalfRangeTicks) continue;
            for (const fallbackRatioBps of [7500, 8000, 9000, 10_000]) {
                const fallback = Math.trunc(
                    (maxHalfRangeTicks * fallbackRatioBps) / 10_000,
                );
                if (fallback < minHalfRangeTicks || fallback > maxHalfRangeTicks) continue;
                for (const maxSkewBps of [2000, 2500, 3000, 4000, 5000]) {
                    for (const operationalHfBufferBps of [5000, 10_000, 15_000]
                        .filter((value) => value <= maximumOperationalHfBufferBps)) {
                        candidates.push(withCandidate(baseStrategy, baseHedge, {
                            minHalfRangeTicks,
                            fallbackRangeUpTicks: fallback,
                            fallbackRangeDownTicks: fallback,
                            maxHalfRangeTicks,
                            maxSkewBps,
                            minEdgeBps: 500,
                            rebalanceCooldownSeconds: 14_400,
                            maxOutOfRangeSeconds: 7200,
                            dnHedgeOnlyMinEdgeBps: 1000,
                            dnMinHedgeDeltaBps: 100,
                        }, {
                            operationalHfBufferBps,
                            adjustThresholdBps: 1000,
                            criticalHedgeBps: 1250,
                            cooldownSeconds: 7200,
                        }));
                    }
                }
            }
        }
    }
    return candidates;
}

function adaptiveRiskCandidates(seeds) {
    return seeds.flatMap((seed) => [1500, 2000, 2500, 3000, 4000, 5000].flatMap((tailRiskBps) => (
        [
            [2500, 5000],
            [5000, 5000],
            [7500, 7500],
            [10_000, 10_000],
        ].map(([maxCenterMoveBps, maxWidthChangeBps]) => withCandidate(
            seed.strategyConfig,
            seed.hedgeConfig,
            { tailRiskBps, maxCenterMoveBps, maxWidthChangeBps },
        ))
    )));
}

function learningCandidates(seeds) {
    return seeds.flatMap((seed) => [500, 1000, 1500, 2000, 2500]
        .filter((learningInfluenceBps) => (
            learningInfluenceBps <= seed.strategyConfig.maxLearningInfluenceBps
        ))
        .map((learningInfluenceBps) => withCandidate(
            seed.strategyConfig,
            seed.hedgeConfig,
            { learningInfluenceBps },
        )));
}

function rangeTriggerCandidates(seeds) {
    return seeds.flatMap((seed) => [300, 500, 750, 1000].flatMap((minEdgeBps) => (
        [3600, 7200, 14_400, 28_800].flatMap((rebalanceCooldownSeconds) => (
            [3600, 7200, 14_400].map((maxOutOfRangeSeconds) => withCandidate(
                seed.strategyConfig,
                seed.hedgeConfig,
                { minEdgeBps, rebalanceCooldownSeconds, maxOutOfRangeSeconds },
            ))
        ))
    )));
}

function livenessCandidates(seeds, maximumOperationalHfBufferBps = 15_000) {
    return seeds.flatMap((seed) => [2000, 5000, 7500, 10_000, 12_500, 15_000]
        .filter((operationalHfBufferBps) => (
            operationalHfBufferBps <= maximumOperationalHfBufferBps
        ))
        .flatMap((operationalHfBufferBps) => [500, 750, 1000, 1250].map(
            (dnHedgeOnlyMinEdgeBps) => withCandidate(
                seed.strategyConfig,
                seed.hedgeConfig,
                { dnHedgeOnlyMinEdgeBps },
                { operationalHfBufferBps },
            ),
        )));
}

function hedgeThresholdCandidates(seeds) {
    const candidates = [];
    for (const seed of seeds) {
        for (const adjustThresholdBps of [100, 250, 500, 750, 1000, 1500, 2000]) {
            for (const criticalGapBps of [250, 300, 500, 750, 1000]) {
                const criticalHedgeBps = adjustThresholdBps + criticalGapBps;
                if (
                    criticalHedgeBps
                        > DN_DEVELOPMENT_GATES.maximumSustainedHedgeExposureBps
                ) continue;
                for (const cooldownSeconds of [1200, 3600, 7200, 14_400]) {
                    candidates.push(withCandidate(
                        seed.strategyConfig,
                        seed.hedgeConfig,
                        {},
                        { adjustThresholdBps, criticalHedgeBps, cooldownSeconds },
                    ));
                }
            }
        }
    }
    return candidates;
}

function hedgeDeltaCandidates(seeds) {
    return seeds.flatMap((seed) => [25, 50, 100, 150, 250, 500].map((dnMinHedgeDeltaBps) => withCandidate(
        seed.strategyConfig,
        seed.hedgeConfig,
        { dnMinHedgeDeltaBps },
    )));
}

function boundaryRangeCandidates(seeds) {
    return seeds.flatMap((seed) => [100, 150, 300, 450].flatMap((minHalfRangeTicks) => (
        [75, 100, 200, 300].flatMap((minEdgeBps) => (
            [500, 1000, 1500, 2000, 2500].map((maxSkewBps) => withCandidate(
                seed.strategyConfig,
                seed.hedgeConfig,
                { minHalfRangeTicks, minEdgeBps, maxSkewBps },
            ))
        ))
    )));
}

function boundaryRiskCandidates(seeds) {
    return seeds.flatMap((seed) => [1500, 1750, 2000, 2500, 3000, 3500, 4000, 4500, 5000]
        .flatMap((tailRiskBps) => (
        [500, 750, 1000, 1250, 1500, 1750, 2000, 2500].map((dnHedgeOnlyMinEdgeBps) => withCandidate(
            seed.strategyConfig,
            seed.hedgeConfig,
            { tailRiskBps, dnHedgeOnlyMinEdgeBps },
        ))
        )));
}

function finalSensitivityCandidates(seeds) {
    return seeds.flatMap((seed) => [900, 1800, 2700, 3600, 5400]
        .flatMap((maxOutOfRangeSeconds) => [100, 250, 500, 750, 1000]
            .filter((learningInfluenceBps) => (
                learningInfluenceBps <= seed.strategyConfig.maxLearningInfluenceBps
            ))
            .flatMap((learningInfluenceBps) => [250, 300, 400, 500, 750]
                .map((criticalGapBps) => withCandidate(
                    seed.strategyConfig,
                    seed.hedgeConfig,
                    { maxOutOfRangeSeconds, learningInfluenceBps },
                    { criticalHedgeBps: seed.hedgeConfig.adjustThresholdBps + criticalGapBps },
                ))
                .filter((candidate) => isHedgeConfigDeployable(candidate.hedgeConfig)))));
}

function transitionBufferCandidates(seeds) {
    return seeds.flatMap((seed) => [5, 10, 20, 30, 50, 75, 100].map(
        (transitionCostBps) => withCandidate(
            seed.strategyConfig,
            seed.hedgeConfig,
            { transitionCostBps },
        ),
    ));
}

function selectDiverseCandidates(results, count, signature) {
    const selected = [];
    const seen = new Set();
    for (const result of [...results].sort(rankDnCandidates)) {
        const key = signature(result);
        if (seen.has(key)) continue;
        seen.add(key);
        selected.push({
            strategyConfig: result.strategyConfig,
            hedgeConfig: result.hedgeConfig,
        });
        if (selected.length >= count) break;
    }
    return selected;
}

function assertCompatibleDevelopmentDatasets(...datasets) {
    if (datasets.length < 2) {
        throw new Error('DN development optimization requires at least two datasets');
    }
    for (const dataset of datasets) {
        if (dataset.strategyConfig.profile !== 'DELTA_NEUTRAL') {
            throw new Error('DN development optimization requires Delta Neutral datasets');
        }
    }
    for (let leftIndex = 0; leftIndex < datasets.length; leftIndex += 1) {
        const left = datasets[leftIndex];
        for (let rightIndex = leftIndex + 1; rightIndex < datasets.length; rightIndex += 1) {
            const right = datasets[rightIndex];
            if (left.integrity.observationsSha256 === right.integrity.observationsSha256) {
                throw new Error('DN development datasets must be distinct');
            }
            if (
                left.source.poolAddress !== right.source.poolAddress
                || left.source.chainId !== right.source.chainId
            ) {
                throw new Error('DN development datasets must use the same pool and chain');
            }
            const overlap = left.source.fromTimestamp < right.source.toTimestamp
                && right.source.fromTimestamp < left.source.toTimestamp;
            if (overlap) throw new Error('DN development periods must not overlap');
            if (sha256(left.strategyConfig) !== sha256(right.strategyConfig)) {
                throw new Error('DN development datasets must share the same baseline configuration');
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

class EvaluationPool {
    constructor(
        datasetPaths,
        contextPath,
        size,
        liquidityShareBps,
        swapExecutionFeeBps,
        capitalReferenceConfig,
        operationalContextOverrides,
    ) {
        this.queue = [];
        this.workers = [];
        this.closed = false;
        this.nextTaskId = 1;
        for (let index = 0; index < size; index += 1) {
            const worker = new Worker(__filename, {
                workerData: {
                    datasetPaths,
                    contextPath,
                    liquidityShareBps,
                    swapExecutionFeeBps,
                    capitalReferenceConfig,
                    operationalContextOverrides,
                },
            });
            const slot = { worker, task: null };
            worker.on('message', (message) => {
                const task = slot.task;
                slot.task = null;
                if (!task || task.id !== message.taskId) return;
                if (message.error) task.reject(new Error(message.error));
                else task.resolve(message.periods);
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

    run(candidate) {
        if (this.closed) return Promise.reject(new Error('Evaluation pool is closed'));
        return new Promise((resolve, reject) => {
            this.queue.push({ id: this.nextTaskId, candidate, resolve, reject });
            this.nextTaskId += 1;
            this.dispatch();
        });
    }

    dispatch() {
        for (const slot of this.workers) {
            if (slot.task || !this.queue.length) continue;
            slot.task = this.queue.shift();
            slot.worker.postMessage({
                taskId: slot.task.id,
                candidate: slot.task.candidate,
            });
        }
    }

    async close() {
        this.closed = true;
        await Promise.all(this.workers.map(({ worker }) => worker.terminate()));
    }
}

async function evaluateCandidates(
    candidates,
    currentPeriods,
    hfRepairTriggerBps,
    benchmarkContext,
    cache,
    pool,
    stage,
    maximumOperationalHfBufferBps = 30_000,
) {
    const publicEnvironment = process.env.LIQUIDHUB_CALIBRATION_PROFILE
        ? require('./public-profile').readPublicProfile(process.env.LIQUIDHUB_CALIBRATION_PROFILE).env : null;
    const deployableCandidates = candidates.filter((candidate) => (
        isStrategyConfigDeployable(completeStrategyConfig(candidate.strategyConfig))
        && isHedgeConfigDeployable(candidate.hedgeConfig, maximumOperationalHfBufferBps)
        && (!publicEnvironment || require('./public-profile').admittedDnCandidate(candidate, publicEnvironment))
    ));
    const rejected = candidates.length - deployableCandidates.length;
    const missing = new Map();
    for (const candidate of deployableCandidates) {
        const key = candidateKey(candidate);
        if (!cache.has(key) && !missing.has(key)) missing.set(key, candidate);
    }
    let evaluated = 0;
    await Promise.all([...missing.entries()].map(async ([key, candidate]) => {
        const periods = await pool.run(candidate);
        const strategyConfig = completeStrategyConfig(candidate.strategyConfig);
        const hedgeConfig = { ...candidate.hedgeConfig };
        cache.set(key, {
            id: key.slice(0, 16),
            strategyConfig,
            hedgeConfig,
            periods,
            robustness: aggregateDnMetrics(
                periods,
                currentPeriods,
                strategyConfig,
                hedgeConfig,
                hfRepairTriggerBps,
                benchmarkContext,
            ),
        });
        evaluated += 1;
        if (evaluated % 25 === 0) {
            process.stdout.write(`${stage}: evaluated ${evaluated} new configurations\n`);
        }
    }));
    const results = deployableCandidates.map((candidate) => cache.get(candidateKey(candidate)));
    process.stdout.write(
        `${stage}: ${results.length} deployable candidates, ${evaluated} newly evaluated, ${rejected} rejected\n`,
    );
    return results.sort(rankDnCandidates);
}

function fixedRangeDevelopmentBenchmarks(
    datasets,
    liquidityShareBps,
    capitalReferenceConfig,
    modeledDnContext,
) {
    if (!modeledDnContext) throw new Error('Fixed DN benchmarks require the modeled Aave context');
    return FIXED_RANGE_BENCHMARKS.map((halfWidth) => ({
        halfWidth,
        periodMetrics: datasets.map((dataset) => {
            const totalCapitalValue1 = referenceInitialPositionValue1(
                capitalReferenceConfig,
                dataset.observations[0],
                liquidityShareBps,
            );
            const first = dataset.observations[0];
            const totalCapitalBase = (
                totalCapitalValue1 * BigInt(first.price1)
            ) / (10n ** BigInt(capitalReferenceConfig.token1Decimals));
            const range = alignedRange(
                first.spotTick,
                halfWidth,
                halfWidth,
                capitalReferenceConfig.tickSpacing,
            );
            const allocation = dnCapitalAllocationForEquity(
                range,
                first.spotTick,
                totalCapitalBase,
                buildDnContext(
                    first,
                    modeledDnContext,
                    capitalReferenceConfig.token0Decimals,
                    capitalReferenceConfig.token1Decimals,
                ),
            );
            if (!allocation.admissible) {
                throw new Error(`Fixed DN benchmark ${halfWidth} has no admissible capital allocation`);
            }
            const initialPositionValue1 = (
                allocation.targetLpBase * (10n ** BigInt(capitalReferenceConfig.token1Decimals))
            ) / BigInt(first.price1);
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
                { normalizationCapitalUsd8: totalCapitalBase },
            );
        }),
    }));
}

function makeBenchmarkContext(benchmarks) {
    const periodCount = benchmarks[0].periodMetrics.length;
    const best = (eligible, periodIndex, metric) => [...eligible].sort((left, right) => (
        right.periodMetrics[periodIndex][metric]
            - left.periodMetrics[periodIndex][metric]
        || left.halfWidth - right.halfWidth
    ))[0].periodMetrics[periodIndex];
    const wide = benchmarks.filter((item) => WIDE_FIXED_RANGE_BENCHMARKS.includes(item.halfWidth));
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
            (_, index) => best(benchmarks, index, 'feeFrictionSurplusBps'),
        ),
        bestAnyLvrByPeriod: Array.from(
            { length: periodCount },
            (_, index) => best(benchmarks, index, 'lvrAdjustedRangeEfficiencyBps'),
        ),
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const developmentReads = readDevelopmentDatasetInputs(args);
    const contextRead = readDnContext(requireString(args, 'dn-context'));
    const datasets = developmentReads.map((read) => read.payload);
    assertCompatibleDevelopmentDatasets(...datasets);

    const liquidityShareBps = args['liquidity-share-bps'] === undefined
        ? DEFAULT_LIQUIDITY_SHARE_BPS
        : Number(args['liquidity-share-bps']);
    if (!Number.isInteger(liquidityShareBps) || liquidityShareBps < 1 || liquidityShareBps > 5000) {
        throw new Error('--liquidity-share-bps must be an integer between 1 and 5000');
    }
    const poolEconomics = datasets.map(resolveDatasetPoolEconomics);
    if (poolEconomics.some((economics) => (
        economics.poolFeeBps !== poolEconomics[0].poolFeeBps
    ))) {
        throw new Error('DN development datasets resolve to different pool fee tiers');
    }

    const workers = args.workers === undefined
        ? Math.min(6, Math.max(os.availableParallelism() - 1, 1))
        : Number(args.workers);
    if (!Number.isInteger(workers) || workers < 1 || workers > 12) {
        throw new Error('--workers must be an integer between 1 and 12');
    }
    const startedAt = Date.now();
    const poolEnvironment = loadPoolEnvironment(datasets[0].source.poolName).env;
    const configured = parseStrategyConfig(poolEnvironment);
    if (configured.profile !== 'DELTA_NEUTRAL') {
        throw new Error('Pool environment is not Delta Neutral');
    }
    const baseStrategy = completeStrategyConfig({
        ...configured,
        tickSpacing: datasets[0].strategyConfig.tickSpacing,
        dnHedgeOnlyMinEdgeBps: configured.dnHedgeOnlyMinEdgeBps || 0,
        dnMinHedgeDeltaBps: configured.dnMinHedgeDeltaBps || 0,
    });
    assertStrategyConfigDeployable(baseStrategy, 'Current DN pool strategy configuration');
    const operationalContextOverrides = parseDnOperationalEnvironment(poolEnvironment);
    const baseHedge = completeHedgeConfig(
        contextRead.payload,
        operationalContextOverrides,
    );
    const modeledDnContext = {
        ...contextRead.payload,
        ...operationalContextOverrides,
        swapExecutionFeeBps: poolEconomics[0].poolFeeBps,
    };
    const currentCandidate = withCandidate(baseStrategy, baseHedge);
    const currentPeriods = evaluateCandidate(
        currentCandidate,
        datasets,
        modeledDnContext,
        liquidityShareBps,
        baseStrategy,
    );
    const fixedRangeBenchmarks = fixedRangeDevelopmentBenchmarks(
        datasets,
        liquidityShareBps,
        baseStrategy,
        modeledDnContext,
    );
    const developmentBenchmarkContext = makeBenchmarkContext(fixedRangeBenchmarks);
    const pool = new EvaluationPool(
        developmentReads.map((read) => read.resolved),
        contextRead.resolved,
        workers,
        liquidityShareBps,
        poolEconomics[0].poolFeeBps,
        baseStrategy,
        operationalContextOverrides,
    );
    const cache = new Map();
    let structures;
    let triggers;
    let adaptiveRisk;
    let learning;
    let liveness;
    let hedgeThresholds;
    let hedgePolicies;
    let boundaryRanges;
    let boundaryRisks;
    let finalSensitivity;
    let executionBuffers;
    let ranked;
    let primary;
    let primaryPlateauSize;
    try {
        const maximumOperationalHfBufferBps = 30_000
            - operationalContextOverrides.reserveHfTargetBps;
        const structureInputs = structuralCandidates(
            baseStrategy,
            baseHedge,
            maximumOperationalHfBufferBps,
        );
        structures = await evaluateCandidates(
            structureInputs,
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-range-structure',
            maximumOperationalHfBufferBps,
        );
        const structureSeeds = selectDiverseCandidates(structures, 8, (result) => (
            `${result.strategyConfig.minHalfRangeTicks}:`
            + `${result.strategyConfig.fallbackRangeUpTicks}:`
            + `${result.strategyConfig.maxHalfRangeTicks}:`
            + `${result.strategyConfig.maxSkewBps}:`
            + `${result.strategyConfig.maxCenterMoveBps}:`
            + `${result.strategyConfig.maxWidthChangeBps}`
        ));
        triggers = await evaluateCandidates(
            rangeTriggerCandidates(structureSeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-range-triggers',
            maximumOperationalHfBufferBps,
        );
        const triggerSeeds = selectDiverseCandidates(triggers, 8, (result) => (
            `${result.strategyConfig.minHalfRangeTicks}:`
            + `${result.strategyConfig.maxHalfRangeTicks}:`
            + `${result.strategyConfig.minEdgeBps}:`
            + `${result.strategyConfig.rebalanceCooldownSeconds}:`
            + `${result.strategyConfig.maxOutOfRangeSeconds}`
        ));
        adaptiveRisk = await evaluateCandidates(
            adaptiveRiskCandidates(triggerSeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-adaptive-risk',
            maximumOperationalHfBufferBps,
        );
        const adaptiveRiskSeeds = selectDiverseCandidates(adaptiveRisk, 8, (result) => (
            `${result.strategyConfig.maxHalfRangeTicks}:`
            + `${result.strategyConfig.maxSkewBps}:`
            + `${result.strategyConfig.tailRiskBps}:`
            + `${result.strategyConfig.maxCenterMoveBps}:`
            + `${result.strategyConfig.maxWidthChangeBps}`
        ));
        learning = await evaluateCandidates(
            learningCandidates(adaptiveRiskSeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-online-learning',
            maximumOperationalHfBufferBps,
        );
        const learningSeeds = selectDiverseCandidates(learning, 8, (result) => (
            `${result.strategyConfig.maxHalfRangeTicks}:`
            + `${result.strategyConfig.tailRiskBps}:`
            + `${result.strategyConfig.learningInfluenceBps}:`
            + `${result.strategyConfig.maxCenterMoveBps}:`
            + `${result.strategyConfig.maxWidthChangeBps}`
        ));
        liveness = await evaluateCandidates(
            livenessCandidates(learningSeeds, maximumOperationalHfBufferBps),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-aave-liveness',
            maximumOperationalHfBufferBps,
        );
        const livenessSeeds = selectDiverseCandidates(liveness, 8, (result) => (
            `${result.strategyConfig.maxHalfRangeTicks}:`
            + `${result.strategyConfig.dnHedgeOnlyMinEdgeBps}:`
            + `${result.hedgeConfig.operationalHfBufferBps}`
        ));
        hedgeThresholds = await evaluateCandidates(
            hedgeThresholdCandidates(livenessSeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-hedge-thresholds',
            maximumOperationalHfBufferBps,
        );
        const hedgeThresholdSeeds = selectDiverseCandidates(hedgeThresholds, 8, (result) => (
            `${result.hedgeConfig.adjustThresholdBps}:`
            + `${result.hedgeConfig.criticalHedgeBps}:`
            + `${result.hedgeConfig.cooldownSeconds}:`
            + `${result.strategyConfig.maxHalfRangeTicks}:`
            + `${result.strategyConfig.dnHedgeOnlyMinEdgeBps}`
        ));
        hedgePolicies = await evaluateCandidates(
            hedgeDeltaCandidates(hedgeThresholdSeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-hedge-notional-filter',
            maximumOperationalHfBufferBps,
        );
        const boundaryRangeSeeds = selectDiverseCandidates(hedgePolicies, 4, (result) => (
            `${result.strategyConfig.minHalfRangeTicks}:`
            + `${result.strategyConfig.minEdgeBps}:`
            + `${result.strategyConfig.maxSkewBps}:`
            + `${result.strategyConfig.dnMinHedgeDeltaBps}:`
            + `${result.hedgeConfig.adjustThresholdBps}`
        ));
        boundaryRanges = await evaluateCandidates(
            boundaryRangeCandidates(boundaryRangeSeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-boundary-range-refinement',
            maximumOperationalHfBufferBps,
        );
        const boundaryRiskSeeds = selectDiverseCandidates(boundaryRanges, 6, (result) => (
            `${result.strategyConfig.minHalfRangeTicks}:`
            + `${result.strategyConfig.minEdgeBps}:`
            + `${result.strategyConfig.maxSkewBps}:`
            + `${result.strategyConfig.tailRiskBps}:`
            + `${result.strategyConfig.dnHedgeOnlyMinEdgeBps}`
        ));
        boundaryRisks = await evaluateCandidates(
            boundaryRiskCandidates(boundaryRiskSeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-boundary-risk-refinement',
            maximumOperationalHfBufferBps,
        );
        const finalSensitivitySeeds = selectDiverseCandidates(boundaryRisks, 6, (result) => (
            `${result.strategyConfig.maxHalfRangeTicks}:`
            + `${result.strategyConfig.maxSkewBps}:`
            + `${result.strategyConfig.tailRiskBps}:`
            + `${result.strategyConfig.dnHedgeOnlyMinEdgeBps}:`
            + `${result.hedgeConfig.adjustThresholdBps}`
        ));
        finalSensitivity = await evaluateCandidates(
            finalSensitivityCandidates(finalSensitivitySeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-final-sensitivity',
            maximumOperationalHfBufferBps,
        );
        const executionBufferSeeds = selectDiverseCandidates(finalSensitivity, 12, (result) => (
            `${result.strategyConfig.maxHalfRangeTicks}:`
            + `${result.strategyConfig.maxSkewBps}:`
            + `${result.strategyConfig.maxOutOfRangeSeconds}:`
            + `${result.strategyConfig.minEdgeBps}:`
            + `${result.strategyConfig.transitionCostBps}:`
            + `${result.hedgeConfig.adjustThresholdBps}:`
            + `${result.hedgeConfig.criticalHedgeBps}`
        ));
        executionBuffers = await evaluateCandidates(
            transitionBufferCandidates(executionBufferSeeds),
            currentPeriods,
            operationalContextOverrides.hfRepairTriggerBps,
            developmentBenchmarkContext,
            cache,
            pool,
            'dn-execution-buffer',
            maximumOperationalHfBufferBps,
        );
        ranked = [...cache.values()].sort(rankDnCandidates);
        ({ primary, plateauSize: primaryPlateauSize } = chooseDnPlateauPrimary(ranked));
    } finally {
        await pool.close();
    }

    const currentRobustness = aggregateDnMetrics(
        currentPeriods,
        currentPeriods,
        baseStrategy,
        baseHedge,
        operationalContextOverrides.hfRepairTriggerBps,
        developmentBenchmarkContext,
    );
    const report = {
        schema: 'liquidhub.range-strategy-dn-development-optimization.v1',
        frozenAt: new Date().toISOString(),
        developmentDatasets: developmentReads.map((read) => ({
            path: read.resolved,
            observationsSha256: read.payload.integrity.observationsSha256,
            fromTimestamp: read.payload.source.fromTimestamp,
            toTimestamp: read.payload.source.toTimestamp,
            observations: read.payload.observations.length,
            initialPositionValue1: referenceInitialPositionValue1(
                baseStrategy,
                read.payload.observations[0],
                liquidityShareBps,
            ).toString(),
        })),
        dnContext: {
            path: contextRead.resolved,
            source: contextRead.payload.source,
            exact: contextRead.payload.exact === true,
            payloadSha256: sha256(contextRead.payload),
        },
        methodology: {
            developmentOnly: true,
            holdoutDatasetRead: false,
            noLookAhead: true,
            exactEconomicEvidence: false,
            dynamicSyntheticHedgeContext: true,
            fixedInitialCapitalPerPeriod: true,
            initialCapitalReferenceConfig: completeStrategyConfig(baseStrategy),
            initialHedgeReferenceConfig: baseHedge,
            initialDnOperationalConfig: operationalContextOverrides,
            initialLiquidityShareBps: liquidityShareBps,
            executionCost: {
                poolFeeBps: poolEconomics[0].poolFeeBps,
                priceImpact: 'dynamic from range and hedge turnover against historical active liquidity',
                flashLoanPremiumBps: modeledDnContext.flashLoanPremiumBps,
                liquidHubCommissionIncluded: false,
                gasIncluded: false,
                keeperBountiesIncluded: false,
            },
            evaluatedConfigurations: cache.size,
            parallelWorkers: workers,
            elapsedMs: Date.now() - startedAt,
            ranking: 'cross all Aave safety gates and the range fee-minus-DEX-friction pivot first, then maximize worst-period and mean LP fees after range execution, Aave borrow interest, hedge execution and flash-loan premiums; LVR and directional token value remain separate diagnostics',
            strictLvrDiagnosticPassed: primary.robustness.outperformsWideFixedAfterLvrInEveryPeriod,
            primaryPlateauSize,
            limitation: 'The undeployed DN Aave state is synthetic and is used for safety and liveness gates, not for directional return ranking. Live mainnet observation remains necessary.',
            gates: DN_DEVELOPMENT_GATES,
            frequencyDiagnostics: DN_FREQUENCY_DIAGNOSTICS,
            diagnostics: {
                minimumConfirmedCoverageBps: DN_COVERAGE_DIAGNOSTIC_BPS,
            },
            stages: {
                rangeStructures: structures.length,
                rangeTriggers: triggers.length,
                adaptiveRisk: adaptiveRisk.length,
                onlineLearning: learning.length,
                aaveLiveness: liveness.length,
                hedgeThresholds: hedgeThresholds.length,
                hedgePolicies: hedgePolicies.length,
                boundaryRanges: boundaryRanges.length,
                boundaryRisks: boundaryRisks.length,
                finalSensitivity: finalSensitivity.length,
                executionBuffers: executionBuffers.length,
            },
        },
        current: {
            strategyConfig: baseStrategy,
            hedgeConfig: baseHedge,
            periods: currentPeriods,
            robustness: currentRobustness,
        },
        fixedRangeDevelopmentBenchmarks: fixedRangeBenchmarks,
        primaryCandidateId: primary.id,
        primaryCandidate: primary,
        topCandidates: ranked.slice(0, 100),
        stageLeaders: {
            rangeStructures: structures.slice(0, 20),
            rangeTriggers: triggers.slice(0, 20),
            adaptiveRisk: adaptiveRisk.slice(0, 20),
            onlineLearning: learning.slice(0, 20),
            aaveLiveness: liveness.slice(0, 20),
            hedgeThresholds: hedgeThresholds.slice(0, 20),
            hedgePolicies: hedgePolicies.slice(0, 20),
            boundaryRanges: boundaryRanges.slice(0, 20),
            boundaryRisks: boundaryRisks.slice(0, 20),
            finalSensitivity: finalSensitivity.slice(0, 20),
            executionBuffers: executionBuffers.slice(0, 20),
        },
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, 'dn-development-optimization-frozen.json');
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`DN development optimization frozen: ${written}\n`);
    process.stdout.write(`Primary candidate: ${primary.id}\n`);
    process.stdout.write(`Frozen SHA-256: ${report.integrity.payloadSha256}\n`);
}

function runWorker() {
    const datasets = workerData.datasetPaths.map((filePath) => readVerifiedDataset(filePath).payload);
    const dnContext = {
        ...readDnContext(workerData.contextPath).payload,
        ...workerData.operationalContextOverrides,
        swapExecutionFeeBps: workerData.swapExecutionFeeBps,
    };
    parentPort.on('message', ({ taskId, candidate }) => {
        try {
            parentPort.postMessage({
                taskId,
                periods: evaluateCandidate(
                    candidate,
                    datasets,
                    dnContext,
                    workerData.liquidityShareBps,
                    workerData.capitalReferenceConfig,
                ),
            });
        } catch (error) {
            parentPort.postMessage({
                taskId,
                error: error instanceof Error ? error.message : String(error),
            });
        }
    });
}

if (!isMainThread) {
    runWorker();
} else if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`DN development optimization failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    DN_DEVELOPMENT_GATES,
    DN_FREQUENCY_DIAGNOSTICS,
    DN_COVERAGE_DIAGNOSTIC_BPS,
    EvaluationPool,
    adaptiveRiskCandidates,
    boundaryRangeCandidates,
    boundaryRiskCandidates,
    aggregateDnMetrics,
    assertCompatibleDevelopmentDatasets,
    candidateKey,
    chooseDnPlateauPrimary,
    completeHedgeConfig,
    completeStrategyConfig,
    dnEconomics,
    evaluateCandidate,
    fixedRangeDevelopmentBenchmarks,
    finalSensitivityCandidates,
    hedgeDeltaCandidates,
    hedgeThresholdCandidates,
    learningCandidates,
    livenessCandidates,
    isHedgeConfigDeployable,
    makeBenchmarkContext,
    parseDnOperationalEnvironment,
    readDevelopmentDatasetInputs,
    rankDnCandidates,
    rangeTriggerCandidates,
    structuralCandidates,
    transitionBufferCandidates,
};

#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {
    ACTION,
    SAMPLE_LIQUIDITY,
    alignedRange,
    liquidityForValue1,
} = require('./model');
const { analyzeVariant } = require('./analyze-historical-economics');
const { simulateHybrid } = require('./calibrate-history');
const {
    DATA_ROOT,
    atomicWriteJson,
    parseArgs,
    readVerifiedDataset,
    requireString,
    sha256,
} = require('./io');

function readVerifiedShortlist(filePath) {
    const resolved = path.resolve(filePath);
    const payload = JSON.parse(fs.readFileSync(resolved, 'utf8'));
    if (payload.schema !== 'liquidhub.range-strategy-frozen-shortlist.v1') {
        throw new Error('Unsupported frozen shortlist schema');
    }
    const { integrity, ...unsigned } = payload;
    if (!integrity || integrity.payloadSha256 !== sha256(unsigned)) throw new Error('Shortlist checksum mismatch');
    if (payload.methodology.validationDatasetRead !== false) throw new Error('Shortlist was not frozen pre-validation');
    return { payload, resolved };
}

function fixedRangeDecisions(dataset, halfWidth, initialPositionValue1 = null) {
    const first = dataset.observations[0];
    const range = alignedRange(first.spotTick, halfWidth, halfWidth, dataset.strategyConfig.tickSpacing);
    const liquidity = initialPositionValue1 === null
        ? SAMPLE_LIQUIDITY
        : liquidityForValue1(
            range.lower,
            range.upper,
            first.spotTick,
            BigInt(initialPositionValue1),
        );
    return dataset.observations.map((observation) => ({
        timestamp: observation.timestamp,
        blockNumber: observation.blockNumber,
        action: ACTION.NO_ACTION,
        reason: 'FIXED_RANGE',
        transitionCostBps: 0,
        appliedLower: range.lower,
        appliedUpper: range.upper,
        appliedLiquidity: liquidity.toString(),
    }));
}

function robustness(calibration, validation, currentCalibration, currentValidation) {
    return {
        worstPeriodManagementAlphaBps: Math.min(
            calibration.managementAlphaBps,
            validation.managementAlphaBps,
        ),
        meanPeriodManagementAlphaBps: Math.trunc((
            calibration.managementAlphaBps
            + validation.managementAlphaBps
        ) / 2),
        minimumFeeFrictionSurplusBps: Math.min(
            calibration.feeFrictionSurplusBps,
            validation.feeFrictionSurplusBps,
        ),
        totalRebalances: calibration.rebalances + validation.rebalances,
        calibrationAlphaDeltaVsCurrentBps: calibration.managementAlphaBps
            - currentCalibration.managementAlphaBps,
        validationAlphaDeltaVsCurrentBps: validation.managementAlphaBps
            - currentValidation.managementAlphaBps,
        improvesCurrentInBothPeriods:
            calibration.managementAlphaBps > currentCalibration.managementAlphaBps
            && validation.managementAlphaBps > currentValidation.managementAlphaBps,
        positiveAlphaInBothPeriods:
            calibration.managementAlphaBps > 0 && validation.managementAlphaBps > 0,
    };
}

function rankValidated(left, right) {
    return Number(right.robustness.positiveAlphaInBothPeriods)
            - Number(left.robustness.positiveAlphaInBothPeriods)
        || Number(right.robustness.improvesCurrentInBothPeriods)
            - Number(left.robustness.improvesCurrentInBothPeriods)
        || right.robustness.worstPeriodManagementAlphaBps
            - left.robustness.worstPeriodManagementAlphaBps
        || right.robustness.meanPeriodManagementAlphaBps
            - left.robustness.meanPeriodManagementAlphaBps
        || right.robustness.minimumFeeFrictionSurplusBps
            - left.robustness.minimumFeeFrictionSurplusBps
        || left.robustness.totalRebalances - right.robustness.totalRebalances;
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const { payload: shortlist, resolved: shortlistPath } = readVerifiedShortlist(requireString(args, 'shortlist'));
    const { payload: validation, resolved: validationPath } = readVerifiedDataset(requireString(args, 'validation'));
    if (validation.integrity.observationsSha256 === shortlist.calibration.observationsSha256) {
        throw new Error('Validation and calibration datasets must differ');
    }
    if (validation.source.fromTimestamp < shortlist.calibration.toTimestamp) {
        throw new Error('Validation period overlaps the calibration period');
    }
    if (validation.strategyConfig.profile !== 'EXPOSED') throw new Error('Expected an Exposed validation dataset');

    const currentConfig = validation.strategyConfig;
    const currentValidation = analyzeVariant(
        'current',
        simulateHybrid(currentConfig, validation.observations),
        validation,
        0,
        0,
    );
    const currentCalibration = shortlist.current.metrics;
    const candidates = shortlist.candidates.map((candidate) => {
        const config = { ...currentConfig, ...candidate.config };
        const validationMetrics = analyzeVariant(
            candidate.id,
            simulateHybrid(config, validation.observations),
            { ...validation, strategyConfig: config },
            0,
            0,
        );
        return {
            id: candidate.id,
            config: candidate.config,
            calibrationMetrics: candidate.metrics,
            validationMetrics,
            robustness: robustness(candidate.metrics, validationMetrics, currentCalibration, currentValidation),
        };
    });
    const validationRanking = [...candidates].sort(rankValidated).map((candidate) => candidate.id);
    const selected = candidates.find((candidate) => candidate.id === shortlist.primaryCandidateId);
    if (!selected) throw new Error('Frozen primary candidate is missing from the shortlist');
    const acceptance = {
        improvesCurrentManagementAlphaInBothPeriods: selected.robustness.improvesCurrentInBothPeriods,
        positiveManagementAlphaInBothPeriods: selected.robustness.positiveAlphaInBothPeriods,
        positiveFeeFrictionSurplusInBothPeriods:
            selected.calibrationMetrics.feeFrictionSurplusBps > 0
            && selected.validationMetrics.feeFrictionSurplusBps > 0,
        reducesTotalRebalances:
            selected.robustness.totalRebalances
            < currentCalibration.rebalances + currentValidation.rebalances,
    };
    acceptance.passed = Object.values(acceptance).every(Boolean);

    const fixedRanges = [500, 1000, 1500, 2400, 3000, 5000].map((halfWidth) => ({
        halfWidth,
        metrics: analyzeVariant(
            `fixed-${halfWidth}`,
            fixedRangeDecisions(validation, halfWidth),
            validation,
            0,
            0,
        ),
    }));
    const report = {
        schema: 'liquidhub.range-strategy-out-of-sample-validation.v1',
        generatedAt: new Date().toISOString(),
        methodology: {
            shortlistFrozenBeforeValidation: true,
            validationUsedForRetuning: false,
            selection: 'primary candidate frozen from calibration; validation cannot replace it',
            diagnosticRanking: 'improve current range-management alpha in both periods, then maximize worst-period alpha and fee-versus-friction surplus',
            exactEconomicEvidence: false,
        },
        shortlist: {
            path: shortlistPath,
            payloadSha256: shortlist.integrity.payloadSha256,
        },
        validation: {
            path: validationPath,
            observationsSha256: validation.integrity.observationsSha256,
            fromTimestamp: validation.source.fromTimestamp,
            toTimestamp: validation.source.toTimestamp,
            observations: validation.observations.length,
        },
        current: {
            config: currentConfig,
            calibrationMetrics: currentCalibration,
            validationMetrics: currentValidation,
        },
        fixedRangeValidationBenchmarks: fixedRanges,
        candidates,
        validationRanking,
        selected,
        acceptance,
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, 'exposed-out-of-sample-validation.json');
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`Out-of-sample validation written: ${written}\n`);
    process.stdout.write(`Selected robust candidate: ${report.selected.id}\n`);
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Out-of-sample validation failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = { fixedRangeDecisions, rankValidated, readVerifiedShortlist, robustness };

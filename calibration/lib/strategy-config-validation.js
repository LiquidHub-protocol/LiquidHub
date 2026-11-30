'use strict';

const MAX_DAY_SECONDS = 86_400;
const MAX_WEEK_SECONDS = 7 * MAX_DAY_SECONDS;

function strategyConfigValidationErrors(config) {
    const errors = [];
    const integer = (field) => {
        const value = config?.[field];
        if (!Number.isSafeInteger(value) || value < 0) {
            errors.push(`${field} must be a non-negative safe integer`);
            return null;
        }
        return value;
    };
    const value = Object.fromEntries([
        'epochSeconds',
        'tacticalHorizonSeconds',
        'strategicHorizonSeconds',
        'decisionValiditySeconds',
        'rebalanceCooldownSeconds',
        'maxOutOfRangeSeconds',
        'fallbackRangeUpTicks',
        'fallbackRangeDownTicks',
        'minHalfRangeTicks',
        'maxHalfRangeTicks',
        'maxSkewBps',
        'minEdgeBps',
        'tailRiskBps',
        'learningInfluenceBps',
        'maxLearningInfluenceBps',
        'maxCenterMoveBps',
        'maxWidthChangeBps',
        'transitionCostBps',
        'dnMinStressHfBps',
        'dnHedgeOnlyMinEdgeBps',
        'dnMinHedgeDeltaBps',
        'tickSpacing',
    ].map((field) => [field, integer(field)]));
    if (errors.length) return errors;

    if (value.epochSeconds < 300 || value.epochSeconds > MAX_DAY_SECONDS) {
        errors.push('epochSeconds is outside the Solidity bounds');
    }
    if (
        value.tacticalHorizonSeconds < 300
        || value.tacticalHorizonSeconds >= value.strategicHorizonSeconds
        || value.strategicHorizonSeconds > MAX_WEEK_SECONDS
    ) errors.push('strategy horizons are outside the Solidity bounds');
    if (value.decisionValiditySeconds !== value.epochSeconds) {
        errors.push('decisionValiditySeconds must equal epochSeconds');
    }
    if (value.rebalanceCooldownSeconds > MAX_DAY_SECONDS) {
        errors.push('rebalanceCooldownSeconds exceeds the Solidity bound');
    }
    if (
        value.maxOutOfRangeSeconds < value.epochSeconds
        || value.maxOutOfRangeSeconds > MAX_WEEK_SECONDS
    ) errors.push('maxOutOfRangeSeconds is outside the Solidity bounds');
    if (value.tickSpacing === 0 || value.minHalfRangeTicks < value.tickSpacing * 5) {
        errors.push('minHalfRangeTicks is below the pool tick-spacing bound');
    }
    if (value.maxHalfRangeTicks <= value.minHalfRangeTicks || value.maxHalfRangeTicks > 5000) {
        errors.push('maxHalfRangeTicks is outside the Solidity bounds');
    }
    if (
        value.tickSpacing > 0
        && Math.ceil(value.minHalfRangeTicks / value.tickSpacing)
            > Math.floor(value.maxHalfRangeTicks / value.tickSpacing)
    ) errors.push('range bounds contain no tick-spacing-aligned half-width');
    for (const field of ['fallbackRangeUpTicks', 'fallbackRangeDownTicks']) {
        if (value[field] < value.minHalfRangeTicks || value[field] > value.maxHalfRangeTicks) {
            errors.push(`${field} must stay between minHalfRangeTicks and maxHalfRangeTicks`);
        }
    }
    if (value.maxSkewBps > 5000) errors.push('maxSkewBps exceeds the Solidity bound');
    if (value.minEdgeBps === 0 || value.minEdgeBps > 2000) {
        errors.push('minEdgeBps is outside the Solidity bounds');
    }
    if (value.tailRiskBps < 100 || value.tailRiskBps > 5000) {
        errors.push('tailRiskBps is outside the Solidity bounds');
    }
    if (value.maxLearningInfluenceBps === 0 || value.maxLearningInfluenceBps > 5000) {
        errors.push('maxLearningInfluenceBps is outside the Solidity bounds');
    }
    if (
        value.learningInfluenceBps === 0
        || value.learningInfluenceBps > value.maxLearningInfluenceBps
    ) errors.push('learningInfluenceBps is outside the Solidity bounds');
    if (value.maxCenterMoveBps > 10_000) errors.push('maxCenterMoveBps exceeds the Solidity bound');
    if (value.maxWidthChangeBps > 10_000) errors.push('maxWidthChangeBps exceeds the Solidity bound');
    if (value.transitionCostBps > 1000) errors.push('transitionCostBps exceeds the Solidity bound');

    if (config.profile === 'DELTA_NEUTRAL') {
        if (value.dnMinStressHfBps < 11_000 || value.dnMinStressHfBps > 30_000) {
            errors.push('dnMinStressHfBps is outside the Solidity bounds');
        }
        if (value.dnHedgeOnlyMinEdgeBps === 0 || value.dnHedgeOnlyMinEdgeBps > 5000) {
            errors.push('dnHedgeOnlyMinEdgeBps is outside the Solidity bounds');
        }
        if (value.dnMinHedgeDeltaBps === 0 || value.dnMinHedgeDeltaBps > 2000) {
            errors.push('dnMinHedgeDeltaBps is outside the Solidity bounds');
        }
    } else if (value.dnMinStressHfBps !== 0) {
        errors.push('dnMinStressHfBps must be zero outside the Delta Neutral profile');
    }
    return errors;
}

function assertStrategyConfigDeployable(config, label = 'Strategy configuration') {
    const errors = strategyConfigValidationErrors(config);
    if (errors.length) throw new Error(`${label} is not deployable: ${errors.join('; ')}`);
    return config;
}

function isStrategyConfigDeployable(config) {
    return strategyConfigValidationErrors(config).length === 0;
}

module.exports = {
    assertStrategyConfigDeployable,
    isStrategyConfigDeployable,
    strategyConfigValidationErrors,
};

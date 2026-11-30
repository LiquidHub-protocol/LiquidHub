#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {
    ACTION,
    REASON,
    SAMPLE_LIQUIDITY,
    alignedRange,
    checkpointEngine,
    makeEngineState,
} = require('./model');
const { buildDnContext } = require('./replay-history');
const {
    DATA_ROOT,
    atomicWriteJson,
    loadPoolEnvironment,
    parseArgs,
    parsePositiveInteger,
    parseStrategyConfig,
    readVerifiedDataset,
    requireString,
    sha256,
} = require('./io');
const { assertStrategyConfigDeployable } = require('./strategy-config-validation');
const { parseDnOperationalEnvironment } = require('./optimize-dn-development');

const ACTION_IDS = Object.freeze({
    [ACTION.NO_ACTION]: 0,
    [ACTION.CHECKPOINT_ONLY]: 1,
    [ACTION.RANGE_REBALANCE]: 2,
    [ACTION.HEDGE_ONLY]: 3,
    [ACTION.RANGE_AND_HEDGE]: 4,
    [ACTION.HF_REPAIR]: 5,
});

const REASON_IDS = Object.freeze({
    [REASON.INITIAL_MINT_REQUIRED]: 1,
    CHECKPOINT_DUE: 2,
    DATA_STALE: 3,
    ORACLE_GUARD: 4,
    [REASON.IN_RANGE_EDGE_LOW]: 5,
    [REASON.OUT_OF_RANGE_EVALUATING]: 6,
    [REASON.EDGE_SUFFICIENT]: 7,
    [REASON.OUT_OF_RANGE_PERSISTENT]: 8,
    [REASON.OUT_OF_RANGE_DEEP]: 9,
    [REASON.COOLDOWN_ACTIVE]: 10,
    [REASON.HEDGE_DRIFT]: 11,
    [REASON.HEDGE_CONFIRMING]: 16,
    [REASON.HEDGE_COALESCING]: 17,
    [REASON.HEALTH_FACTOR_CRITICAL]: 12,
    [REASON.AAVE_CONSTRAINT]: 13,
    [REASON.NO_ADMISSIBLE_CANDIDATE]: 14,
    DECISION_ALREADY_EXECUTED: 15,
});

function readJson(filePath) {
    return JSON.parse(fs.readFileSync(path.resolve(filePath), 'utf8'));
}

function readApprovedHoldoutValidation(filePath) {
    const resolved = path.resolve(filePath);
    const payload = readJson(resolved);
    const exposed = payload.schema === 'liquidhub.range-strategy-untouched-holdout-validation.v1';
    const deltaNeutral = payload.schema
        === 'liquidhub.range-strategy-dn-untouched-holdout-validation.v1';
    if (!exposed && !deltaNeutral) {
        throw new Error('Unsupported approved validation schema');
    }
    const { integrity, ...unsigned } = payload;
    if (!integrity || integrity.payloadSha256 !== sha256(unsigned)) {
        throw new Error('Approved validation checksum mismatch');
    }
    const accepted = exposed
        ? payload.configurationApproved === true && payload.acceptance?.passed === true
        : payload.holdoutAccepted === true && payload.selected?.robustness?.qualifies === true;
    if (!accepted) {
        throw new Error('Fork fixture requires an approved untouched holdout validation');
    }
    const selectedConfig = exposed ? payload.selected?.config : payload.selected?.strategyConfig;
    const candidateConsistent = exposed
        ? payload.selected?.id === payload.optimization?.primaryCandidateId
        : typeof payload.optimization?.primaryCandidateId === 'string';
    if (!selectedConfig || !candidateConsistent) {
        throw new Error('Approved validation candidate is missing or inconsistent');
    }
    if (deltaNeutral && !payload.selected?.hedgeConfig) {
        throw new Error('Approved DN validation is missing its hedge configuration');
    }
    assertStrategyConfigDeployable(selectedConfig, 'Obsolete approved validation; regenerate from current --pool configuration (not an approval)');
    const profile = deltaNeutral ? 'DELTA_NEUTRAL' : selectedConfig.profile || 'EXPOSED';
    if (!['EXPOSED', 'DELTA_NEUTRAL', 'STABLE'].includes(profile)) throw new Error('Invalid approved profile');
    return { payload, resolved, profile };
}

function applyApprovedConfiguration(dataset, approval) {
    if (!approval) return { dataset, provenance: null };
    const approved = approval.payload;
    const samePeriod = dataset.source.fromTimestamp === approved.holdout.fromTimestamp
        && dataset.source.toTimestamp === approved.holdout.toTimestamp;
    const sameMarket = String(dataset.source.chainId) === String(approved.holdout.chainId)
        && dataset.source.poolAddress.toLowerCase() === approved.holdout.poolAddress.toLowerCase();
    if (!samePeriod || !sameMarket) {
        throw new Error('Fork dataset does not match the approved holdout market and period');
    }
    if (dataset.strategyConfig.profile !== approval.profile) {
        throw new Error('Fork dataset profile does not match the approved holdout profile');
    }
    if (dataset.integrity.observationsSha256 !== approved.holdout.observationsSha256) {
        throw new Error('Fork dataset does not match the approved holdout observations');
    }
    const selectedConfig = approval.profile === 'DELTA_NEUTRAL'
        ? approved.selected.strategyConfig
        : approved.selected.config;

    return {
        dataset: {
            ...dataset,
            strategyConfig: {
                ...dataset.strategyConfig,
                ...selectedConfig,
                profile: dataset.strategyConfig.profile,
                dnMinStressHfBps: dataset.strategyConfig.dnMinStressHfBps,
            },
        },
        dnContextOverrides: approval.profile === 'DELTA_NEUTRAL'
            ? approved.selected.hedgeConfig
            : null,
        provenance: {
            validationPath: approval.resolved,
            validationPayloadSha256: approved.integrity.payloadSha256,
            primaryCandidateId: approved.optimization.primaryCandidateId,
            configurationApproved: true,
        },
    };
}

// Replay the current strategy configuration without rewriting the
// immutable observations or claiming that an older optimization approved this config.
function applyPoolEnvironmentConfiguration(dataset, poolName, env) {
    if (dataset.source.poolName !== poolName
        || String(dataset.source.chainId) !== String(env.CHAINID)
        || ['poolAddress', 'token0', 'token1'].some((key, index) =>
            String(dataset.source[key]).toLowerCase()
                !== String(env[['POOL_ADDRESS', 'TOKEN0_ADDRESS', 'TOKEN1_ADDRESS'][index]]).toLowerCase())) {
        throw new Error('Fork dataset does not match the selected pool environment');
    }
    const config = { ...dataset.strategyConfig, ...parseStrategyConfig(env),
        tickSpacing: dataset.strategyConfig.tickSpacing };
    if (config.profile !== dataset.strategyConfig.profile
        || config.token0Decimals !== dataset.strategyConfig.token0Decimals
        || config.token1Decimals !== dataset.strategyConfig.token1Decimals) {
        throw new Error('Fork dataset profile or token decimals differ from the pool environment');
    }
    assertStrategyConfigDeployable(config, 'Current pool fork-parity configuration');
    const dnContextOverrides = config.profile === 'DELTA_NEUTRAL'
        ? parseDnOperationalEnvironment(env)
        : null;
    return { dataset: { ...dataset, strategyConfig: config }, dnContextOverrides,
        provenance: { poolName, strategyConfigSha256: sha256(config),
            hedgeConfigSha256: dnContextOverrides ? sha256(dnContextOverrides) : null,
            source: 'current-pool-environment', configurationApproved: false } };
}

function deterministicIndices(length, requested) {
    if (!Number.isInteger(length) || length < 1) throw new Error('Dataset must contain observations');
    const count = Math.min(length, requested);
    if (count === 1) return [0];
    const indices = [];
    for (let index = 0; index < count; index += 1) {
        const selected = Math.floor((index * (length - 1)) / (count - 1));
        if (indices.at(-1) !== selected) indices.push(selected);
    }
    return indices;
}

function buildFixture(dataset, requestedCases, dnSource = null) {
    const config = dataset.strategyConfig;
    assertStrategyConfigDeployable(config, 'Fork-parity strategy configuration');
    if (config.profile === 'DELTA_NEUTRAL' && !dnSource) throw new Error('DN fork fixture requires --dn-context');
    const state = makeEngineState(config, 'HYBRID');
    const selected = deterministicIndices(dataset.observations.length, requestedCases);
    const arrays = {
        actions: [],
        admissibleCandidateCounts: [],
        analyticalAnchorTicks: [],
        aaveVariableBorrowRateRay: [],
        blockNumbers: [],
        candidateCounts: [],
        currentScores: [],
        expectedFees: [],
        edges: [],
        fastVolatilityTicks: [],
        forecastFeeRates: [],
        forecastTrendTicks: [],
        forecastVolatilityTicks: [],
        learningUpdated: [],
        price0: [],
        price1: [],
        reasons: [],
        riskPenalties: [],
        slowVolatilityTicks: [],
        spotTicks: [],
        strategicTicks: [],
        tacticalTicks: [],
        targetScores: [],
        targetTickLower: [],
        targetTickUpper: [],
        thresholds: [],
        timestamps: [],
        transitionCosts: [],
        uncertainties: [],
    };
    // The supplied DN context describes an existing Aave hedge. Start its parity
    // scenario with an explicit, valid LP instead of fabricating a 0/0 NFT after
    // an initial NO_ACTION decision. The standard scenario still starts empty.
    const initialPosition = config.profile === 'DELTA_NEUTRAL'
        ? { ...alignedRange(dataset.observations[selected[0]].spotTick,
            config.fallbackRangeDownTicks, config.fallbackRangeUpTicks, config.tickSpacing),
        liquidity: SAMPLE_LIQUIDITY }
        : null;
    let position = initialPosition;
    for (const observationIndex of selected) {
        const source = dataset.observations[observationIndex];
        const observation = {
            ...source,
            dn: config.profile === 'DELTA_NEUTRAL'
                ? buildDnContext(
                    source,
                    dnSource,
                    config.token0Decimals,
                    config.token1Decimals,
                )
                : null,
        };
        const checkpoint = checkpointEngine(state, observation, position);
        const decision = checkpoint.decision;
        const market = checkpoint.market;
        const actionId = ACTION_IDS[decision.action];
        const reasonId = REASON_IDS[decision.reason];
        if (actionId === undefined || reasonId === undefined) {
            throw new Error(`Unsupported fork fixture decision ${decision.action}/${decision.reason}`);
        }
        arrays.actions.push(actionId);
        arrays.admissibleCandidateCounts.push(decision.admissibleCandidateCount || 0);
        arrays.analyticalAnchorTicks.push(decision.analyticalAnchorTick || 0);
        arrays.aaveVariableBorrowRateRay.push(source.aaveVariableBorrowRateRay || '0');
        arrays.blockNumbers.push(source.blockNumber);
        arrays.candidateCounts.push(decision.candidateCount || 0);
        arrays.currentScores.push(decision.currentScoreBps);
        arrays.expectedFees.push(decision.expectedFeesBps || 0);
        arrays.edges.push(decision.edgeBps);
        arrays.fastVolatilityTicks.push(market.fastVolatilityTicks);
        arrays.forecastFeeRates.push(market.forecastFeeRateBps);
        arrays.forecastTrendTicks.push(market.forecastTrendTicks);
        arrays.forecastVolatilityTicks.push(market.forecastVolatilityTicks);
        arrays.learningUpdated.push(checkpoint.learningUpdated);
        arrays.price0.push(source.price0);
        arrays.price1.push(source.price1);
        arrays.reasons.push(reasonId);
        arrays.riskPenalties.push(decision.riskPenaltyBps || 0);
        arrays.slowVolatilityTicks.push(market.slowVolatilityTicks);
        arrays.spotTicks.push(source.spotTick);
        arrays.strategicTicks.push(source.strategicTwapTick);
        arrays.tacticalTicks.push(source.tacticalTwapTick);
        arrays.targetScores.push(decision.targetScoreBps);
        arrays.targetTickLower.push(decision.targetTickLower);
        arrays.targetTickUpper.push(decision.targetTickUpper);
        arrays.thresholds.push(decision.thresholdBps);
        arrays.timestamps.push(source.timestamp);
        arrays.transitionCosts.push(decision.transitionCostBps || 0);
        arrays.uncertainties.push(decision.uncertaintyBps);

        if ((!position && decision.reason === REASON.INITIAL_MINT_REQUIRED)
            || decision.action === ACTION.RANGE_REBALANCE || decision.action === ACTION.RANGE_AND_HEDGE) {
            if (decision.targetTickLower >= decision.targetTickUpper) {
                throw new Error('A parity range action must provide a valid position');
            }
            position = {
                lower: decision.targetTickLower,
                upper: decision.targetTickUpper,
                liquidity: SAMPLE_LIQUIDITY,
            };
        }
        if (decision.action === ACTION.RANGE_REBALANCE || decision.action === ACTION.RANGE_AND_HEDGE) {
            state.lastRebalanceTime = source.timestamp;
        }
    }
    return {
        schema: 'liquidhub.range-strategy-fork-fixture.v2',
        provenance: { strategyConfigSha256: sha256(config), dnContextSha256: dnSource ? sha256(dnSource) : null,
            modelSha256: sha256(fs.readFileSync(path.join(__dirname, 'model.js'), 'utf8')) },
        generatedAt: new Date().toISOString(),
        profile: config.profile,
        source: {
            observationsSha256: dataset.integrity.observationsSha256,
            poolAddress: dataset.source.poolAddress,
            token0: dataset.source.token0,
            token1: dataset.source.token1,
            cases: selected.length,
            firstObservationIndex: selected[0],
            lastObservationIndex: selected.at(-1),
        },
        strategyConfig: config,
        initialPosition: initialPosition ? { ...initialPosition, liquidity: initialPosition.liquidity.toString() } : null,
        dnContext: dnSource,
        arrays,
    };
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    if (args.pool && args['approved-validation']) {
        throw new Error('Choose --pool or --approved-validation, not both');
    }
    const { payload: sourceDataset } = readVerifiedDataset(requireString(args, 'dataset'));
    const approval = typeof args['approved-validation'] === 'string'
        ? readApprovedHoldoutValidation(args['approved-validation'])
        : null;
    const { dataset, provenance, dnContextOverrides } = args.pool
        ? applyPoolEnvironmentConfiguration(sourceDataset, requireString(args, 'pool'),
            loadPoolEnvironment(requireString(args, 'pool')).env)
        : applyApprovedConfiguration(sourceDataset, approval);
    const requestedCases = parsePositiveInteger(args.cases, '--cases', 500);
    const rawDnSource = dataset.strategyConfig.profile === 'DELTA_NEUTRAL'
        ? { ...readJson(requireString(args, 'dn-context')), ...(dnContextOverrides || {}) }
        : null;
    const firstObservation = dataset.observations[0];
    const dnSource = rawDnSource && firstObservation
        ? {
            ...rawDnSource,
            borrowLtvBps: rawDnSource.borrowLtvBps ?? rawDnSource.maximumLtvBps,
            operationalHfTargetBps: rawDnSource.operationalHfTargetBps
                ?? rawDnSource.reserveHfTargetBps + (rawDnSource.operationalHfBufferBps || 0),
            idleStableToken1: rawDnSource.idleStableToken1 ?? (
                (BigInt(rawDnSource.idleStableBase || 0)
                    * (10n ** BigInt(dataset.strategyConfig.token1Decimals)))
                / BigInt(firstObservation.price1)
            ).toString(),
        }
        : rawDnSource;
    if (dnSource) {
        for (const field of ['reserveHfTargetBps', 'operationalHfTargetBps', 'borrowLtvBps', 'swapSlippageBps', 'criticalHedgeBps']) {
            if (!Number.isSafeInteger(dnSource[field]) || dnSource[field] < 0) throw new Error(`Obsolete DN context: ${field} missing/invalid; use the current context example`);
        }
    }
    const fixture = buildFixture(dataset, requestedCases, dnSource);
    fixture.approvedConfiguration = args.pool ? null : provenance;
    if (args.pool) fixture.currentConfiguration = provenance;
    fixture.integrity = { payloadSha256: sha256(fixture) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, `${dataset.source.poolName}-fork-parity-${fixture.source.cases}.json`);
    const written = atomicWriteJson(output, fixture, args.force === true);
    process.stdout.write(`Fork parity fixture written: ${written}\n`);
    process.stdout.write(`Cases: ${fixture.source.cases}\n`);
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Fork parity fixture generation failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    ACTION_IDS,
    REASON_IDS,
    applyApprovedConfiguration,
    applyPoolEnvironmentConfiguration,
    buildFixture,
    deterministicIndices,
    readApprovedHoldoutValidation,
};

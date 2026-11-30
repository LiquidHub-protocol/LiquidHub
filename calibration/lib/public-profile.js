'use strict';

// Public constants only. RPC credentials are deliberately kept in a separate
// operator file and never enter a dataset, proposal or publication bundle.
const fs = require('node:fs');
const path = require('node:path');
const { ethers } = require('ethers');
const FIELDS = new Set([
    'CHAINID', 'POOL_ADDRESS', 'FEE', 'TOKEN0_ADDRESS', 'TOKEN1_ADDRESS',
    'TOKEN0_DECIMALS', 'TOKEN1_DECIMALS', 'TOKEN0_ORACLE_RAW', 'TOKEN1_ORACLE_RAW',
    'MAX_SLIPPAGE_BPS', 'TAUX_PRELEV_BPS', 'AAVE_POOL_ADDRESS',
    'HEDGE_TARGET_BPS', 'HEDGE_ADJUST_BPS', 'HEDGE_CRITICAL_BPS',
    'HF_REPAIR_TRIGGER_BPS', 'HF_REPAIR_TARGET_BPS', 'HEDGE_OPERATIONAL_HF_BUFFER_BPS',
    'LIQ_THRESHOLD_BPS', 'SWAP_SLIPPAGE_BPS', 'HEDGE_ADJUST_COOLDOWN',
    'STRATEGY_PROFILE', 'STRATEGY_DECISION_MODE', 'STRATEGY_EPOCH_SECONDS',
    'STRATEGY_TACTICAL_HORIZON_SECONDS', 'STRATEGY_STRATEGIC_HORIZON_SECONDS',
    'STRATEGY_DECISION_VALIDITY_SECONDS', 'STRATEGY_REBALANCE_COOLDOWN_SECONDS',
    'STRATEGY_MAX_OUT_OF_RANGE_SECONDS', 'STRATEGY_FALLBACK_RANGE_UP_TICKS',
    'STRATEGY_FALLBACK_RANGE_DOWN_TICKS', 'STRATEGY_MIN_HALF_RANGE_TICKS',
    'STRATEGY_MAX_HALF_RANGE_TICKS', 'STRATEGY_MAX_SKEW_BPS', 'STRATEGY_MIN_EDGE_BPS',
    'STRATEGY_TAIL_RISK_BPS', 'STRATEGY_LEARNING_INFLUENCE_BPS',
    'STRATEGY_MAX_LEARNING_INFLUENCE_BPS', 'STRATEGY_MAX_CENTER_MOVE_BPS',
    'STRATEGY_MAX_WIDTH_CHANGE_BPS', 'STRATEGY_TRANSITION_COST_BPS',
    'STRATEGY_DN_MIN_STRESS_HF_BPS', 'STRATEGY_DN_HEDGE_ONLY_MIN_EDGE_BPS',
    'STRATEGY_DN_MIN_HEDGE_DELTA_BPS',
]);
function readPublicProfile(file, poolName) {
    const resolved = path.resolve(file);
    const raw = fs.readFileSync(resolved, 'utf8');
    if (Buffer.byteLength(raw) > 32_768) throw Error('Public profile too large');
    const p = JSON.parse(raw);
    if (p.schema !== 'liquidhub.range-research-environment.v1'
        || !/^[A-Z0-9-]+$/.test(p.poolName) || poolName && p.poolName !== poolName
        || !p.environment || Array.isArray(p.environment)
        || Object.keys(p).some(k => !['schema', 'poolName', 'purpose', 'environment'].includes(k))) {
        throw Error('Invalid public calibration profile');
    }
    for (const [key, value] of Object.entries(p.environment)) {
        if (!FIELDS.has(key) || typeof value !== 'string' || value.length > 80
            || !/^[A-Z0-9_xa-f-]*$/i.test(value)) throw Error(`Invalid public field ${key}`);
    }
    for (const key of ['POOL_ADDRESS', 'TOKEN0_ADDRESS', 'TOKEN1_ADDRESS', 'TOKEN0_ORACLE_RAW', 'TOKEN1_ORACLE_RAW']) {
        if (!ethers.isAddress(p.environment[key]) || p.environment[key] === ethers.ZeroAddress) throw Error(`Invalid ${key}`);
    }
    const e = p.environment;
    if (e.TAUX_PRELEV_BPS === undefined) e.TAUX_PRELEV_BPS = '1000';
    if (!/^[1-9]\d*$/.test(e.CHAINID || '') || !['EXPOSED', 'DELTA_NEUTRAL', 'STABLE'].includes(e.STRATEGY_PROFILE)
        || !/^\d+$/.test(e.TAUX_PRELEV_BPS || '') || Number(e.TAUX_PRELEV_BPS) < 1000
        || Number(e.TAUX_PRELEV_BPS) > 2000) throw Error('Invalid public economics or chain');
    return { poolDir: path.dirname(resolved), env: e, researchOnly: true, publicProfile: p };
}
function admittedDnCandidate(candidate, env) {
    // Factory-installed DN starts at the fixed 1.50 repair target + 0.50
    // operational cushion. Critical drift and delay belong to the model's
    // economic fingerprint. Research must not optimize un-installable values.
    return candidate.hedgeConfig.criticalHedgeBps === Number(env.HEDGE_CRITICAL_BPS)
        && candidate.hedgeConfig.cooldownSeconds === Number(env.HEDGE_ADJUST_COOLDOWN)
        && candidate.hedgeConfig.operationalHfBufferBps === Number(env.HEDGE_OPERATIONAL_HF_BUFFER_BPS);
}
module.exports = { readPublicProfile, FIELDS, admittedDnCandidate };

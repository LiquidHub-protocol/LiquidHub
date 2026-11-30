'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const dotenv = require('dotenv');
const { ethers } = require('ethers');

const APP_ROOT = path.resolve(__dirname, '..', '..');
const POOLS_ROOT = path.join(APP_ROOT, 'pools');
const DATA_ROOT = path.join(APP_ROOT, 'data', 'range-strategy-research');

function parseArgs(argv) {
    const args = {};
    for (let i = 0; i < argv.length; i += 1) {
        const item = argv[i];
        if (!item.startsWith('--')) throw new Error(`Unexpected argument: ${item}`);
        const key = item.slice(2);
        const next = argv[i + 1];
        if (!next || next.startsWith('--')) args[key] = true;
        else {
            args[key] = next;
            i += 1;
        }
    }
    return args;
}

function requireString(args, key) {
    const value = args[key];
    if (typeof value !== 'string' || !value.trim()) throw new Error(`--${key} is required`);
    return value.trim();
}

function parsePositiveInteger(value, label, fallback) {
    if (value === undefined && fallback !== undefined) return fallback;
    if (!/^\d+$/.test(String(value)) || BigInt(value) === 0n || BigInt(value) > BigInt(Number.MAX_SAFE_INTEGER)) {
        throw new Error(`${label} must be a positive safe integer`);
    }
    return Number(value);
}

function resolvePoolDirectory(poolName) {
    if (!/^[A-Z0-9-]+$/.test(poolName)) throw new Error('Invalid pool directory name');
    const poolDir = path.resolve(POOLS_ROOT, poolName);
    if (path.dirname(poolDir) !== POOLS_ROOT || !fs.existsSync(path.join(poolDir, '.env'))) {
        throw new Error(`Pool .env not found: ${poolName}`);
    }
    return poolDir;
}

function loadPoolEnvironment(poolName) {
    if (process.env.LIQUIDHUB_CALIBRATION_PROFILE) {
        return require('./public-profile').readPublicProfile(process.env.LIQUIDHUB_CALIBRATION_PROFILE, poolName);
    }
    if (!/^[A-Z0-9-]+$/.test(poolName)) throw new Error('Invalid pool directory name');
    const poolDir = path.join(POOLS_ROOT, poolName);
    const live = path.join(poolDir, '.env');
    if (fs.existsSync(live)) return { poolDir, env: dotenv.parse(fs.readFileSync(live, 'utf8')) };
    // Research profiles do not create a discoverable pool, project DB entry or
    // deployable configuration. They contain public constants, never RPC keys.
    const file = path.join(__dirname, 'profiles', `${poolName}.json`);
    if (!fs.existsSync(file)) throw new Error(`Pool .env not found: ${poolName}`);
    const profile = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (profile.schema !== 'liquidhub.range-research-environment.v1' || profile.poolName !== poolName
        || !profile.environment || Object.entries(profile.environment).some(([key, value]) =>
            /RPC|PRIVATE|SECRET|PASSWORD|API_KEY/.test(key) || typeof value !== 'string')) {
        throw new Error('Invalid public research environment');
    }
    return { poolDir: path.dirname(file), env: profile.environment, researchOnly: true };
}

function collectionEnvironment(poolName, rpcPoolName, loader = loadPoolEnvironment) {
    if (process.env.LIQUIDHUB_CALIBRATION_PROFILE && rpcPoolName) throw new Error('Public calibration does not borrow private pool RPC configuration');
    const target = loader(poolName);
    if (!rpcPoolName) return target.env;
    const source = loader(rpcPoolName).env;
    if (String(source.CHAINID) !== String(target.env.CHAINID)) throw new Error('Research RPC chain mismatch');
    return { ...target.env, ...Object.fromEntries(['RPC_URL', 'RPC_BACKUP_1', 'RPC_BACKUP_2']
        .map(key => [key, requireEnv(source, key)])) };
}

function requireEnv(env, key) {
    const value = String(env[key] || '').trim();
    if (!value) throw new Error(`Missing ${key} in pool environment`);
    return value;
}

function requireAddress(env, key) {
    const value = requireEnv(env, key);
    if (!ethers.isAddress(value) || value === ethers.ZeroAddress) throw new Error(`Invalid ${key}`);
    return ethers.getAddress(value);
}

function parseStrategyConfig(env) {
    const number = (key) => parsePositiveInteger(requireEnv(env, key), key);
    const nonNegative = (key) => {
        const value = requireEnv(env, key);
        if (!/^\d+$/.test(value) || BigInt(value) > BigInt(Number.MAX_SAFE_INTEGER)) {
            throw new Error(`${key} must be a non-negative safe integer`);
        }
        return Number(value);
    };
    const profile = requireEnv(env, 'STRATEGY_PROFILE');
    if (!['EXPOSED', 'DELTA_NEUTRAL', 'STABLE'].includes(profile)) throw new Error('Invalid STRATEGY_PROFILE');
    const config = {
        profile,
        epochSeconds: number('STRATEGY_EPOCH_SECONDS'),
        tacticalHorizonSeconds: number('STRATEGY_TACTICAL_HORIZON_SECONDS'),
        strategicHorizonSeconds: number('STRATEGY_STRATEGIC_HORIZON_SECONDS'),
        decisionValiditySeconds: number('STRATEGY_DECISION_VALIDITY_SECONDS'),
        rebalanceCooldownSeconds: nonNegative('STRATEGY_REBALANCE_COOLDOWN_SECONDS'),
        maxOutOfRangeSeconds: number('STRATEGY_MAX_OUT_OF_RANGE_SECONDS'),
        fallbackRangeUpTicks: number('STRATEGY_FALLBACK_RANGE_UP_TICKS'),
        fallbackRangeDownTicks: number('STRATEGY_FALLBACK_RANGE_DOWN_TICKS'),
        minHalfRangeTicks: number('STRATEGY_MIN_HALF_RANGE_TICKS'),
        maxHalfRangeTicks: number('STRATEGY_MAX_HALF_RANGE_TICKS'),
        maxSkewBps: nonNegative('STRATEGY_MAX_SKEW_BPS'),
        minEdgeBps: number('STRATEGY_MIN_EDGE_BPS'),
        tailRiskBps: number('STRATEGY_TAIL_RISK_BPS'),
        learningInfluenceBps: number('STRATEGY_LEARNING_INFLUENCE_BPS'),
        maxLearningInfluenceBps: number('STRATEGY_MAX_LEARNING_INFLUENCE_BPS'),
        maxCenterMoveBps: nonNegative('STRATEGY_MAX_CENTER_MOVE_BPS'),
        maxWidthChangeBps: nonNegative('STRATEGY_MAX_WIDTH_CHANGE_BPS'),
        transitionCostBps: nonNegative('STRATEGY_TRANSITION_COST_BPS'),
        dnMinStressHfBps: profile === 'DELTA_NEUTRAL' ? number('STRATEGY_DN_MIN_STRESS_HF_BPS') : 0,
        dnHedgeOnlyMinEdgeBps: profile === 'DELTA_NEUTRAL'
            ? number('STRATEGY_DN_HEDGE_ONLY_MIN_EDGE_BPS')
            : 0,
        dnMinHedgeDeltaBps: profile === 'DELTA_NEUTRAL'
            ? number('STRATEGY_DN_MIN_HEDGE_DELTA_BPS')
            : 0,
        token0Decimals: number('TOKEN0_DECIMALS'),
        token1Decimals: number('TOKEN1_DECIMALS'),
        tickSpacing: 0,
    };
    if (config.decisionValiditySeconds !== config.epochSeconds) {
        throw new Error('STRATEGY_DECISION_VALIDITY_SECONDS must equal STRATEGY_EPOCH_SECONDS');
    }
    return config;
}

function uniswapFeePipsToBps(feePipsValue) {
    if (!/^\d+$/.test(String(feePipsValue))) throw new Error('Pool fee must be an integer');
    const poolFeePips = Number(feePipsValue);
    if (!Number.isSafeInteger(poolFeePips) || poolFeePips <= 0 || poolFeePips >= 1_000_000) {
        throw new Error('Pool fee is outside the Uniswap V3 fee domain');
    }
    if (poolFeePips % 100 !== 0) {
        throw new Error('Pool fee cannot be represented as an integer number of basis points');
    }
    return { poolFeePips, poolFeeBps: poolFeePips / 100 };
}

function resolveDatasetPoolEconomics(dataset) {
    if (!dataset?.source?.poolName || !dataset?.source?.poolAddress) {
        throw new Error('Dataset source is missing its pool identity');
    }
    const { env } = loadPoolEnvironment(dataset.source.poolName);
    const configuredPool = requireAddress(env, 'POOL_ADDRESS');
    if (configuredPool.toLowerCase() !== String(dataset.source.poolAddress).toLowerCase()) {
        throw new Error('Dataset pool address does not match the current pool environment');
    }
    const feePipsValue = dataset.source.poolFeePips ?? requireEnv(env, 'FEE');
    const { poolFeePips, poolFeeBps } = uniswapFeePipsToBps(feePipsValue);
    const maxSlippageValue = requireEnv(env, 'MAX_SLIPPAGE_BPS');
    if (!/^\d+$/.test(maxSlippageValue)) throw new Error('MAX_SLIPPAGE_BPS must be an integer');
    const maxSlippageBps = Number(maxSlippageValue);
    if (!Number.isSafeInteger(maxSlippageBps) || maxSlippageBps <= 0 || maxSlippageBps >= 10_000) {
        throw new Error('MAX_SLIPPAGE_BPS is outside its supported domain');
    }
    return {
        poolFeePips,
        poolFeeBps,
        maxSlippageBps,
    };
}

function createArchiveProvider(env) {
    if (process.env.LIQUIDHUB_CALIBRATION_PROFILE) {
        const { PublicArchiveProvider, readRpcSettings } = require('./public-rpc');
        if (!process.env.LIQUIDHUB_CALIBRATION_RPC_FILE) throw new Error('An operator RPC settings file is required');
        return new PublicArchiveProvider(readRpcSettings(process.env.LIQUIDHUB_CALIBRATION_RPC_FILE), requireEnv(env, 'CHAINID'));
    }
    // This helper accepts only RPC_URL and premium backups and rejects public endpoints.
    return require('../../pools/deployment-tooling').createPremiumRpcProvider(env);
}

function canonicalJson(value) {
    if (Array.isArray(value)) return `[${value.map(canonicalJson).join(',')}]`;
    if (value && typeof value === 'object') {
        return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${canonicalJson(value[key])}`).join(',')}}`;
    }
    return JSON.stringify(value);
}

function sha256(value) {
    const input = typeof value === 'string' ? value : canonicalJson(value);
    return crypto.createHash('sha256').update(input).digest('hex');
}

function atomicWriteJson(filePath, payload, force = false) {
    const resolved = path.resolve(filePath);
    fs.mkdirSync(path.dirname(resolved), { recursive: true, mode: 0o700 });
    if (fs.existsSync(resolved) && !force) throw new Error(`Refusing to overwrite ${resolved}; pass --force`);
    const temporary = `${resolved}.${process.pid}.${Date.now()}.tmp`;
    fs.writeFileSync(temporary, `${JSON.stringify(payload, null, 2)}\n`, { encoding: 'utf8', mode: 0o600 });
    fs.renameSync(temporary, resolved);
    return resolved;
}

function readVerifiedDataset(filePath) {
    const resolved = path.resolve(filePath);
    const payload = JSON.parse(fs.readFileSync(resolved, 'utf8'));
    if (payload.schema !== 'liquidhub.range-strategy-history.v1') throw new Error('Unsupported dataset schema');
    if (!payload.integrity || sha256(payload.observations) !== payload.integrity.observationsSha256) {
        throw new Error('Observation checksum mismatch');
    }
    if (sha256(payload.eventIntervals || []) !== payload.integrity.eventIntervalsSha256) {
        throw new Error('Event interval checksum mismatch');
    }
    return { resolved, payload };
}

function gitCommit() {
    try {
        return execFileSync('git', ['rev-parse', 'HEAD'], { cwd: __dirname, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
    } catch {
        return 'unknown';
    }
}

module.exports = {
    APP_ROOT,
    DATA_ROOT,
    atomicWriteJson,
    canonicalJson,
    collectionEnvironment,
    createArchiveProvider,
    gitCommit,
    loadPoolEnvironment,
    parseArgs,
    parsePositiveInteger,
    parseStrategyConfig,
    readVerifiedDataset,
    resolveDatasetPoolEconomics,
    uniswapFeePipsToBps,
    requireAddress,
    requireEnv,
    requireString,
    sha256,
};

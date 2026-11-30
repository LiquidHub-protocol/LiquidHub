#!/usr/bin/env node
'use strict';

const path = require('node:path');
const { ethers } = require('ethers');
const {
    DATA_ROOT,
    atomicWriteJson,
    collectionEnvironment,
    createArchiveProvider,
    gitCommit,
    loadPoolEnvironment,
    parseArgs,
    parsePositiveInteger,
    parseStrategyConfig,
    requireAddress,
    requireEnv,
    requireString,
    sha256,
} = require('./io');

const POOL_ABI = [
    'function token0() view returns (address)',
    'function token1() view returns (address)',
    'function fee() view returns (uint24)',
    'function tickSpacing() view returns (int24)',
    'function slot0() view returns (uint160 sqrtPriceX96,int24 tick,uint16 observationIndex,uint16 observationCardinality,uint16 observationCardinalityNext,uint8 feeProtocol,bool unlocked)',
    'function liquidity() view returns (uint128)',
    'function feeGrowthGlobal0X128() view returns (uint256)',
    'function feeGrowthGlobal1X128() view returns (uint256)',
    'function observe(uint32[] secondsAgos) view returns (int56[] tickCumulatives,uint160[] secondsPerLiquidityCumulativeX128s)',
    'event Swap(address indexed sender,address indexed recipient,int256 amount0,int256 amount1,uint160 sqrtPriceX96,uint128 liquidity,int24 tick)',
    'event Mint(address sender,address indexed owner,int24 indexed tickLower,int24 indexed tickUpper,uint128 amount,uint256 amount0,uint256 amount1)',
    'event Burn(address indexed owner,int24 indexed tickLower,int24 indexed tickUpper,uint128 amount,uint256 amount0,uint256 amount1)',
];
const FEED_ABI = [
    'function decimals() view returns (uint8)',
    'function latestRoundData() view returns (uint80 roundId,int256 answer,uint256 startedAt,uint256 updatedAt,uint80 answeredInRound)',
];
const AAVE_ABI = [
    'function getReserveData(address asset) view returns ((uint256 configuration,uint128 liquidityIndex,uint128 currentLiquidityRate,uint128 variableBorrowIndex,uint128 currentVariableBorrowRate,uint128 currentStableBorrowRate,uint40 lastUpdateTimestamp,uint16 id,address aTokenAddress,address stableDebtTokenAddress,address variableDebtTokenAddress,address interestRateStrategyAddress,uint128 accruedToTreasury,uint128 unbacked,uint128 isolationModeTotalDebt))',
];

function normalizeFeed(answer, decimals) {
    const value = BigInt(answer);
    if (value <= 0n) throw new Error('Oracle returned a non-positive answer');
    if (decimals === 8) return value;
    if (decimals > 8) return value / (10n ** BigInt(decimals - 8));
    return value * (10n ** BigInt(8 - decimals));
}

function delay(ms) {
    return new Promise((resolve) => setTimeout(resolve, ms));
}

async function withRpcRetry(operation, label, attempts = 4) {
    let lastError;
    for (let attempt = 1; attempt <= attempts; attempt += 1) {
        try {
            return await operation();
        } catch (error) {
            lastError = error;
            if (attempt === attempts) break;
            const waitMs = [500, 1500, 4000][attempt - 1] || 4000;
            process.stderr.write(`${label} temporarily failed; retry ${attempt + 1}/${attempts} in ${waitMs}ms\n`);
            await delay(waitMs);
        }
    }
    throw lastError;
}

async function findBlockAtOrAfter(provider, timestamp, low, high) {
    let left = low;
    let right = high;
    while (left < right) {
        const middle = Math.floor((left + right) / 2);
        const block = await provider.getBlock(middle);
        if (!block) throw new Error(`Block ${middle} unavailable during timestamp search`);
        if (block.timestamp < timestamp) left = middle + 1;
        else right = middle;
    }
    const block = await provider.getBlock(left);
    if (!block || block.timestamp < timestamp) throw new Error(`No block found at or after ${timestamp}`);
    return block;
}

async function mapWithConcurrency(items, concurrency, worker) {
    const results = new Array(items.length);
    let cursor = 0;
    const runners = Array.from({ length: Math.min(concurrency, items.length) }, async () => {
        while (true) {
            const index = cursor;
            cursor += 1;
            if (index >= items.length) return;
            results[index] = await worker(items[index], index);
        }
    });
    await Promise.all(runners);
    return results;
}

async function findBlockAtOrAfterInterpolated(provider, timestamp, lowBlock, highBlock, cache = new Map()) {
    if (timestamp <= lowBlock.timestamp) return lowBlock;
    if (timestamp > highBlock.timestamp) throw new Error(`No block found at or after ${timestamp}`);

    const getBlock = async (number) => {
        if (!cache.has(number)) {
            cache.set(number, provider.getBlock(number).then((block) => {
                if (!block) throw new Error(`Block ${number} unavailable during timestamp search`);
                return block;
            }));
        }
        return cache.get(number);
    };

    let left = lowBlock;
    let right = highBlock;
    while (left.number + 1 < right.number) {
        const blockSpan = right.number - left.number;
        const timeSpan = right.timestamp - left.timestamp;
        let estimate = timeSpan > 0
            ? left.number + Math.floor(((timestamp - left.timestamp) * blockSpan) / timeSpan)
            : left.number + Math.floor(blockSpan / 2);
        estimate = Math.max(left.number + 1, Math.min(right.number - 1, estimate));
        const block = await getBlock(estimate);
        if (block.timestamp < timestamp) left = block;
        else right = block;
    }
    return right;
}

async function findCanonicalBlocks(provider, timestamps, lowBlock, highBlock, concurrency, onProgress) {
    const cache = new Map([
        [lowBlock.number, Promise.resolve(lowBlock)],
        [highBlock.number, Promise.resolve(highBlock)],
    ]);
    let completed = 0;
    const blocks = await mapWithConcurrency(
        timestamps,
        concurrency,
        async (timestamp) => {
            const block = await findBlockAtOrAfterInterpolated(provider, timestamp, lowBlock, highBlock, cache);
            if (onProgress) onProgress(++completed, timestamps.length);
            return block;
        },
    );
    for (let index = 0; index < blocks.length; index += 1) {
        const block = blocks[index];
        if (block.timestamp < timestamps[index]) throw new Error(`Block ${block.number} precedes canonical epoch`);
        if (index > 0 && block.number < blocks[index - 1].number) {
            throw new Error('Canonical block resolution is not ordered');
        }
    }
    return blocks;
}

function meanTick(delta, seconds) {
    let value = delta / BigInt(seconds);
    if (delta < 0n && delta % BigInt(seconds) !== 0n) value -= 1n;
    return Number(value);
}

async function readFeed(feed, blockTag, decimals) {
    const round = await feed.latestRoundData({ blockTag });
    return {
        value: normalizeFeed(round.answer, decimals).toString(),
        updatedAt: Number(round.updatedAt),
        roundId: round.roundId.toString(),
    };
}

async function collectObservationOnce(context, block) {
    const { pool, feed0, feed1, feed0Decimals, feed1Decimals, strategy, aavePool, token0 } = context;
    const epoch = Math.floor(block.timestamp / strategy.epochSeconds);
    const boundary = epoch * strategy.epochSeconds;
    const offset = block.timestamp - boundary;
    const secondsAgos = [
        offset + strategy.strategicHorizonSeconds,
        offset + strategy.tacticalHorizonSeconds,
        offset,
    ];
    const [slot0, liquidity, fee0, fee1, observed, price0, price1] = await Promise.all([
        pool.slot0({ blockTag: block.number }),
        pool.liquidity({ blockTag: block.number }),
        pool.feeGrowthGlobal0X128({ blockTag: block.number }),
        pool.feeGrowthGlobal1X128({ blockTag: block.number }),
        pool.observe(secondsAgos, { blockTag: block.number }),
        readFeed(feed0, block.number, feed0Decimals),
        readFeed(feed1, block.number, feed1Decimals),
    ]);
    const cumulatives = observed.tickCumulatives;
    const result = {
        epoch,
        blockNumber: block.number,
        blockHash: block.hash,
        timestamp: block.timestamp,
        baseFeePerGas: block.baseFeePerGas ? block.baseFeePerGas.toString() : null,
        sqrtPriceX96: slot0.sqrtPriceX96.toString(),
        spotTick: Number(slot0.tick),
        tacticalTwapTick: meanTick(
            BigInt(cumulatives[2]) - BigInt(cumulatives[1]),
            strategy.tacticalHorizonSeconds,
        ),
        strategicTwapTick: meanTick(
            BigInt(cumulatives[2]) - BigInt(cumulatives[0]),
            strategy.strategicHorizonSeconds,
        ),
        observationCardinality: Number(slot0.observationCardinality),
        activeLiquidity: liquidity.toString(),
        feeGrowthGlobal0X128: fee0.toString(),
        feeGrowthGlobal1X128: fee1.toString(),
        price0: price0.value,
        price1: price1.value,
        oracle0UpdatedAt: price0.updatedAt,
        oracle1UpdatedAt: price1.updatedAt,
    };
    if (aavePool) {
        const reserve = await aavePool.getReserveData(token0, { blockTag: block.number });
        result.aaveVariableBorrowRateRay = reserve.currentVariableBorrowRate.toString();
    }
    return result;
}

async function collectObservation(context, block) {
    return withRpcRetry(
        () => collectObservationOnce(context, block),
        `Archive observation at block ${block.number}`,
    );
}

async function getLogsAdaptive(provider, filter, fromBlock, toBlock, output = []) {
    if (fromBlock > toBlock) return output;
    try {
        output.push(...await provider.getLogs({ ...filter, fromBlock, toBlock }));
        return output;
    } catch (error) {
        if (fromBlock === toBlock) throw error;
        const middle = Math.floor((fromBlock + toBlock) / 2);
        await getLogsAdaptive(provider, filter, fromBlock, middle, output);
        await getLogsAdaptive(provider, filter, middle + 1, toBlock, output);
        return output;
    }
}

async function collectEventIntervals(
    provider,
    poolAddress,
    observations,
    concurrency = 3,
    intervalChunkSize = 96,
) {
    if (observations.length < 2) return [];
    const iface = new ethers.Interface(POOL_ABI);
    const topics = [
        iface.getEvent('Swap').topicHash,
        iface.getEvent('Mint').topicHash,
        iface.getEvent('Burn').topicHash,
    ];
    const intervals = observations.slice(1).map((observation, index) => ({
        fromBlock: observations[index].blockNumber,
        toBlock: observation.blockNumber,
        swaps: 0,
        minSwapTick: null,
        maxSwapTick: null,
        mints: 0,
        burns: 0,
        swapAmount0Abs: 0n,
        swapAmount1Abs: 0n,
        mintAmount0: 0n,
        mintAmount1: 0n,
        burnAmount0: 0n,
        burnAmount1: 0n,
    }));

    const chunks = [];
    for (let start = 0; start < intervals.length; start += intervalChunkSize) {
        chunks.push({ start, end: Math.min(start + intervalChunkSize, intervals.length) });
    }
    let completed = 0;
    await mapWithConcurrency(chunks, Math.min(concurrency, 4), async ({ start, end }) => {
        const logs = await getLogsAdaptive(
            provider,
            { address: poolAddress, topics: [topics] },
            intervals[start].fromBlock + 1,
            intervals[end - 1].toBlock,
        );
        let cursor = start;
        for (const log of logs) {
            while (cursor < end - 1 && log.blockNumber > intervals[cursor].toBlock) cursor += 1;
            const interval = intervals[cursor];
            if (!interval || log.blockNumber <= interval.fromBlock || log.blockNumber > interval.toBlock) continue;
            const parsed = iface.parseLog(log);
            if (!parsed) continue;
            if (parsed.name === 'Swap') {
                interval.swaps += 1;
                const swapTick = Number(parsed.args.tick);
                interval.minSwapTick = interval.minSwapTick === null
                    ? swapTick
                    : Math.min(interval.minSwapTick, swapTick);
                interval.maxSwapTick = interval.maxSwapTick === null
                    ? swapTick
                    : Math.max(interval.maxSwapTick, swapTick);
                interval.swapAmount0Abs += BigInt(parsed.args.amount0) < 0n
                    ? -BigInt(parsed.args.amount0)
                    : BigInt(parsed.args.amount0);
                interval.swapAmount1Abs += BigInt(parsed.args.amount1) < 0n
                    ? -BigInt(parsed.args.amount1)
                    : BigInt(parsed.args.amount1);
            } else if (parsed.name === 'Mint') {
                interval.mints += 1;
                interval.mintAmount0 += BigInt(parsed.args.amount0);
                interval.mintAmount1 += BigInt(parsed.args.amount1);
            } else if (parsed.name === 'Burn') {
                interval.burns += 1;
                interval.burnAmount0 += BigInt(parsed.args.amount0);
                interval.burnAmount1 += BigInt(parsed.args.amount1);
            }
        }
        completed += 1;
        if (completed % 10 === 0 || completed === chunks.length) {
            process.stdout.write(`Collected event logs for ${completed}/${chunks.length} chunks\n`);
        }
    });
    return intervals.map((interval) => Object.fromEntries(
        Object.entries(interval).map(([key, value]) => [key, typeof value === 'bigint' ? value.toString() : value]),
    ));
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const poolName = requireString(args, 'pool');
    const env = collectionEnvironment(poolName, args['rpc-pool']);
    const strategy = parseStrategyConfig(env);
    const provider = createArchiveProvider(env);
    try {
    const network = await provider.getNetwork();
    if (network.chainId !== BigInt(requireEnv(env, 'CHAINID'))) throw new Error('Premium RPC chain mismatch');

    const poolAddress = requireAddress(env, 'POOL_ADDRESS');
    const token0 = requireAddress(env, 'TOKEN0_ADDRESS');
    const token1 = requireAddress(env, 'TOKEN1_ADDRESS');
    const feed0Address = requireAddress(env, 'TOKEN0_ORACLE_RAW');
    const feed1Address = requireAddress(env, 'TOKEN1_ORACLE_RAW');
    const pool = new ethers.Contract(poolAddress, POOL_ABI, provider);
    const feed0 = new ethers.Contract(feed0Address, FEED_ABI, provider);
    const feed1 = new ethers.Contract(feed1Address, FEED_ABI, provider);
    const latest = await provider.getBlock('latest');
    if (!latest) throw new Error('Latest block unavailable');
    const toTimestamp = args.to ? Math.floor(new Date(String(args.to)).getTime() / 1000) : latest.timestamp;
    const days = parsePositiveInteger(args.days, '--days', 30);
    const fromTimestamp = args.from
        ? Math.floor(new Date(String(args.from)).getTime() / 1000)
        : toTimestamp - days * 86_400;
    if (!Number.isFinite(fromTimestamp) || !Number.isFinite(toTimestamp) || fromTimestamp >= toTimestamp) {
        throw new Error('Invalid --from/--to interval');
    }
    const genesis = await provider.getBlock(0);
    if (!genesis) throw new Error('Genesis block unavailable');
    const fromBlock = await findBlockAtOrAfter(provider, fromTimestamp, 0, latest.number);
    const toBlock = await findBlockAtOrAfter(provider, toTimestamp, fromBlock.number, latest.number);
    const every = parsePositiveInteger(args['sample-every-epochs'], '--sample-every-epochs', 1);
    const concurrency = parsePositiveInteger(args.concurrency, '--concurrency', 3);
    if (concurrency > 12) throw new Error('--concurrency must not exceed 12');
    const eventIntervalChunkSize = parsePositiveInteger(
        args['event-interval-chunk-size'],
        '--event-interval-chunk-size',
        96,
    );
    if (eventIntervalChunkSize > 672) {
        throw new Error('--event-interval-chunk-size must not exceed 672');
    }
    const firstEpoch = Math.ceil(fromTimestamp / strategy.epochSeconds);
    const lastEpoch = Math.floor(toTimestamp / strategy.epochSeconds);
    const targetEpochs = [];
    for (let epoch = firstEpoch; epoch <= lastEpoch; epoch += every) targetEpochs.push(epoch);
    if (targetEpochs.length < 3) throw new Error('At least three observations are required');
    if (targetEpochs.length > 5_000 && args['allow-large'] !== true) {
        throw new Error(`Collection would create ${targetEpochs.length} observations; pass --allow-large`);
    }

    const [poolToken0, poolToken1, poolFeePips, tickSpacing, feed0Decimals, feed1Decimals] = await Promise.all([
        pool.token0({ blockTag: toBlock.number }),
        pool.token1({ blockTag: toBlock.number }),
        pool.fee({ blockTag: toBlock.number }),
        pool.tickSpacing({ blockTag: toBlock.number }),
        feed0.decimals({ blockTag: toBlock.number }),
        feed1.decimals({ blockTag: toBlock.number }),
    ]);
    if (poolToken0.toLowerCase() !== token0.toLowerCase() || poolToken1.toLowerCase() !== token1.toLowerCase()) {
        throw new Error('Pool tokens do not match the pool environment');
    }
    if (BigInt(requireEnv(env, 'FEE')) !== BigInt(poolFeePips)) {
        throw new Error('Pool fee does not match the pool environment');
    }
    strategy.tickSpacing = Number(tickSpacing);
    const aavePool = strategy.profile === 'DELTA_NEUTRAL'
        ? new ethers.Contract(requireAddress(env, 'AAVE_POOL_ADDRESS'), AAVE_ABI, provider)
        : null;
    const context = { pool, feed0, feed1, feed0Decimals: Number(feed0Decimals), feed1Decimals: Number(feed1Decimals), strategy, aavePool, token0 };

    const targets = targetEpochs.map((epoch) => epoch * strategy.epochSeconds);
    const canonicalBlocks = await findCanonicalBlocks(provider, targets, fromBlock, toBlock, concurrency,
        (done, total) => { if (done % 500 === 0 || done === total) process.stdout.write(`Resolved ${done}/${total} exact canonical blocks\n`); });
    const uniqueBlocks = canonicalBlocks.filter((block, index) => index === 0 || block.number !== canonicalBlocks[index - 1].number);
    let completed = 0;
    const observations = await mapWithConcurrency(uniqueBlocks, concurrency, async (block) => {
        const observation = await collectObservation(context, block);
        completed += 1;
        if (completed % 25 === 0 || completed === uniqueBlocks.length) {
            process.stdout.write(`Collected ${completed}/${uniqueBlocks.length} canonical epochs\n`);
        }
        return observation;
    });
    const eventIntervals = args.events === 'none'
        ? []
        : await collectEventIntervals(
            provider,
            poolAddress,
            observations,
            concurrency,
            eventIntervalChunkSize,
        );
    const payload = {
        schema: 'liquidhub.range-strategy-history.v1',
        generatedAt: new Date().toISOString(),
        sourceCommit: gitCommit(),
        source: {
            poolName,
            chainId: network.chainId.toString(),
            poolAddress,
            poolFeePips: Number(poolFeePips),
            token0,
            token1,
            feed0: feed0Address,
            feed1: feed1Address,
            feed0Decimals: Number(feed0Decimals),
            feed1Decimals: Number(feed1Decimals),
            fromBlock: observations[0].blockNumber,
            toBlock: observations.at(-1).blockNumber,
            fromTimestamp: observations[0].timestamp,
            toTimestamp: observations.at(-1).timestamp,
            providerPolicy: process.env.LIQUIDHUB_CALIBRATION_PROFILE ? 'operator-read-only-archive' : 'premium-archive-only',
            rpcEndpointsPersisted: false,
        },
        strategyConfig: strategy,
        collection: {
            sampleEveryEpochs: every,
            concurrency,
            eventIntervalChunkSize,
            eventMode: args.events === 'none' ? 'none' : 'interval-summary',
            noLookAhead: true,
        },
        observations,
        eventIntervals,
        integrity: {
            observationsSha256: sha256(observations),
            eventIntervalsSha256: sha256(eventIntervals),
        },
    };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, `${poolName}-${observations[0].blockNumber}-${observations.at(-1).blockNumber}.json`);
    const written = atomicWriteJson(output, payload, args.force === true);
    process.stdout.write(`Dataset written: ${written}\n`);
    process.stdout.write(`Observations SHA-256: ${payload.integrity.observationsSha256}\n`);
    } finally { provider.destroy(); }
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Range history collection failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    AAVE_ABI,
    FEED_ABI,
    POOL_ABI,
    collectObservation,
    collectEventIntervals,
    findBlockAtOrAfterInterpolated,
    findBlockAtOrAfter,
    findCanonicalBlocks,
    mapWithConcurrency,
    withRpcRetry,
};

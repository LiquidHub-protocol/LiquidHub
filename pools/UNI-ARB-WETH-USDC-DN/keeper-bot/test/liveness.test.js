// SPDX-License-Identifier: MIT

const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const fsSync = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { ethers } = require('ethers');

const { Rebalancer, calculateChunkPlan, divideIntoChunks } = require('../src/rebalancer');
const { PersistentActionAlerts } = require('../src/utils/action-alerts');
const { RPCPool } = require('../src/utils/rpc');

const TEST_BLOCK_HASH = `0x${'ab'.repeat(32)}`;
const confirmedReceipt = (hash, blockNumber = 123) => ({
  status: 1,
  hash,
  transactionHash: hash,
  blockHash: TEST_BLOCK_HASH,
  blockNumber,
});

test('DN keeper keeps HF safety ahead of timed recovery and idle remint', async () => {
  const state = { locked: true, startedAt: 100n, now: 3699n, established: true, positions: [] };
  let hfChecks = 0;
  const r = Object.create(Rebalancer.prototype);
  r.wallet = { address: '0x0000000000000000000000000000000000000011' };
  r.beforeProgressiveStep = async () => { hfChecks++; };
  r.rpcPool = { executeWithRetry: async (read) => read({ getBlock: async () => ({ timestamp: state.now }) }) };
  r.rangeManager = { connect: () => ({ getOwnerPositions: async () => state.positions,
    getCurrentBalances: async () => [500n, 500n] }) };
  r.vault = { connect: () => ({ getRebalanceLockStatus: async () => [state.locked, state.startedAt],
    isRebalancing: async () => state.locked,
    initialPositionEstablished: async () => state.established }) };
  r.secureBotModule = { connect: () => ({ mintIdlePosition: { staticCall: async () => {} } }) };
  const sent = [];
  r._sendProgressiveTransaction = async (method, args) => {
    sent.push({ method, args, hfChecks });
    return confirmedReceipt('0x123');
  };
  assert.equal(await r._recoverExpiredProgressive(), null);
  state.now = 3700n;
  assert.equal((await r._recoverExpiredProgressive()).recoveredToIdle, true);
  assert.equal(sent.at(-1).method, 'recoverProgressiveToIdle');
  assert.equal(sent.at(-1).hfChecks, 1);
  state.locked = false;
  state.established = false;
  assert.equal(await r.mintIdlePositionIfNeeded(), null);
  state.established = true;
  assert.equal((await r.mintIdlePositionIfNeeded()).idleRemint, true);
  assert.equal(sent.at(-1).method, 'mintIdlePosition');
  assert.equal(sent.at(-1).hfChecks, 2);
});

// Keep the production RPC retry and progressive orchestration together: replacing
// executeWithRetry with a one-argument stub used to hide an incompatible call.
function progressiveFixture(overrides = {}) {
  const state = {
    status: 2, locked: true, planEpoch: 1n, cacheValid: true,
    amount: 2511639308n, reads: 0, plans: 0, refreshes: 0, failures: 0,
    refreshKeepsInvalid: false, persistentChunkError: false, ...overrides,
  };
  const sent = [];
  const provider = {};
  const rpc = Object.assign(Object.create(RPCPool.prototype), {
    providers: [{ provider, chainVerified: true }],
    getProvider: () => provider,
  });
  const connectable = (value) => Object.assign(value, { connect() { return this; } });
  const cache = () => ({ valid: state.cacheValid, price0: 200000000000n, price1: 100000000n });
  const r = Object.create(Rebalancer.prototype);
  r.rpcPool = rpc;
  r.wallet = { address: '0x0000000000000000000000000000000000000011' };
  r.rangeManager = connectable({
    priceCache: async () => { state.reads++; return cache(); },
    getOwnerPositions: async () => state.locked ? [] : [1n],
    config: async () => ({ token0Decimals: 18, token1Decimals: 6, maxSlippageBps: 100 }),
    initMultiSwapTvl: async () => 10000n,
  });
  r.vault = connectable({ isRebalancing: async () => state.locked });
  r.strategyEngine = connectable({
    previewDecision: async () => ({ epoch: 1n, dataFresh: true, reason: 1, decisionHash: 'canonical-hash' }),
    checkpointDue: async () => false,
  });
  r.secureBotModule = connectable({
    progressiveRebalanceStatus: async () => state.status,
    progressivePlanEpoch: async () => state.planEpoch,
    progressiveDecisionHash: async () => state.planHash || 'canonical-hash',
    getProgressiveSwapParams: async () => {
      state.plans++;
      return { swapNeeded: true, zeroForOne: false, amountIn: state.amount };
    },
    progressiveSwapBudgetUsdE8: async () => 90000n * 100000000n,
    progressiveCycleBudgetUsdE8: async () => 90000n * 100000000n,
    progressiveReverseBudgetUsdE8: async () => 90000n * 100000000n,
    progressiveInitialZeroForOne: async () => false,
    refreshProgressiveRebalance: { staticCall: async (hash) => assert.equal(hash, 'canonical-hash') },
  });
  // Only external chain effects are simulated; cache checks, plan reads, caps,
  // minOut calculation, error classification and retry limits are production code.
  r._refreshPriceCacheForAction = async () => {
    state.refreshes++;
    state.cacheValid = !state.refreshKeepsInvalid;
    state.amount = 1948531563n;
    return cache();
  };
  r._sendProgressiveTransaction = async (method, args) => {
    sent.push({ method, args });
    if (method === 'beginProgressiveRebalance' || method === 'refreshProgressiveRebalance') {
      assert.deepEqual(args, ['canonical-hash']);
      state.status = 2;
      state.locked = true;
      state.planEpoch = 1n;
      state.planHash = 'canonical-hash';
    } else {
      assert.equal(method, 'finalizeProgressiveRebalance');
      if (state.failures > 0 || state.persistentChunkError) {
        state.failures--;
        throw new Error('execution reverted: "Invalid chunk"');
      }
      state.status = 0;
      state.locked = false;
    }
    return { hash: '0x' + sent.length };
  };
  return { r, state, sent };
}

test('progressive cache uses the real keeper RPC retry with a healthy provider', async () => {
  const { r, state } = progressiveFixture();
  assert.equal(await r._ensureProgressivePriceCache(), false);
  assert.equal(state.reads, 1, 'the provider callback must actually execute');
  assert.equal(state.refreshes, 0, 'a healthy cache does not spend gas');
});

test('progressive cache refreshes once and refuses a persistently invalid oracle', async () => {
  const recovered = progressiveFixture({ cacheValid: false });
  assert.equal(await recovered.r._ensureProgressivePriceCache(), true);
  assert.equal(await recovered.r._ensureProgressivePriceCache(), false);
  assert.equal(recovered.state.reads, 2);
  assert.equal(recovered.state.refreshes, 1);
  const failed = progressiveFixture({ cacheValid: false, refreshKeepsInvalid: true });
  await assert.rejects(failed.r._runProgressiveRebalance(), /priceCache invalid after/);
  assert.equal(failed.state.refreshes, 1);
  assert.equal(failed.state.plans, 0);
  assert.deepEqual(failed.sent, []);
});

for (const scenario of [
  { name: 'start', status: 0, locked: false, planEpoch: 1n, first: 'beginProgressiveRebalance' },
  { name: 'resume', status: 2, locked: true, planEpoch: 1n, first: 'finalizeProgressiveRebalance' },
  { name: 'retarget after configuration change', status: 2, locked: true, planEpoch: 1n, planHash: 'previous-policy', first: 'refreshProgressiveRebalance' },
  { name: 'adopt after module rotation', status: 0, locked: true, planEpoch: 0n, first: 'refreshProgressiveRebalance' },
]) {
  test('real keeper RPC permits progressive ' + scenario.name + ' through completion', async () => {
    const { r, state, sent } = progressiveFixture(scenario);
    const result = scenario.locked
      ? await r.resumeProgressiveRebalanceIfActive()
      : await r._runProgressiveRebalance('canonical-hash');
    assert.equal(result.success, true);
    assert.equal(state.locked, false);
    assert.ok(state.reads > 0);
    assert.equal(state.refreshes, 0);
    assert.equal(sent[0].method, scenario.first);
    assert.equal(sent.at(-1).method, 'finalizeProgressiveRebalance');
  });
}

test('Invalid chunk refreshes a still-valid cache and recomputes the final amount and minOut', async () => {
  const { r, state, sent } = progressiveFixture({ failures: 1 });
  const result = await r.resumeProgressiveRebalanceIfActive();
  assert.equal(result.success, true);
  assert.equal(state.refreshes, 1);
  assert.equal(state.plans, 2);
  assert.equal(state.locked, false);
  assert.deepEqual(sent.map((tx) => tx.method), ['finalizeProgressiveRebalance', 'finalizeProgressiveRebalance']);
  assert.deepEqual(sent.map((tx) => tx.args), [
    [2511639308n, 1243261457460000000n],
    [1948531563n, 964523123685000000n],
  ]);
  assert.deepEqual(result.txHashes, ['0x2'], 'a reverted attempt is not reported as mined');
});

test('Invalid chunk recovery is bounded to two refreshes and leaves the cycle resumable', async () => {
  const { r, state, sent } = progressiveFixture({ persistentChunkError: true });
  await assert.rejects(r.resumeProgressiveRebalanceIfActive(), /Invalid chunk/);
  assert.equal(state.refreshes, 2);
  assert.equal(state.plans, 3);
  assert.equal(sent.length, 3);
  assert.equal(state.status, 2);
  assert.equal(state.locked, true);
  assert.equal(r._shouldRefreshForPlanError(new Error('unauthorized')), false);
});


test('compound simulates a useful reinvestment before sending one parameterless operation', async () => {
  const r = Object.create(Rebalancer.prototype);
  const sent = [];
  let invested = 250000000n;
  r.wallet = { address: '0x0000000000000000000000000000000000000001' };
  r.rpcPool = { executeWithRetry: async (fn) => fn({}) };
  r._requireProgressiveModule = () => ({ connect: () => ({ compound: {
    staticCall: async ({ from }) => { assert.equal(from, r.wallet.address); return invested; },
  } }) });
  r._sendProgressiveTransaction = async (...args) => { sent.push(args); return { hash: '0xcompound' }; };
  assert.deepEqual((await r.compoundPosition()).txHashes, ['0xcompound']);
  assert.deepEqual(sent, [['compound', [], 'compound']]);
  invested = 99999999n;
  assert.equal((await r.compoundPosition()).noAction, true);
  assert.equal(sent.length, 1, 'negligible reinvestments do not spend gas');
  r.rpcPool.executeWithRetry = async () => { throw new Error('oracle unavailable'); };
  await assert.rejects(r.compoundPosition(), /oracle unavailable/);
  assert.equal(sent.length, 1, 'a failed simulation cannot sign a transaction');
});

test('HF safety lane runs before ordinary topology and derives the Aave pool on-chain', () => {
  const source = fsSync.readFileSync(path.join(__dirname, '../src/keeper.js'), 'utf8');
  const main = source.slice(source.indexOf('async function main()'));
  assert.ok(main.indexOf('await runHfSafetyLane(') >= 0);
  assert.ok(main.indexOf('await runHfSafetyLane(') < main.indexOf('await assertKeeperTopology('));
  assert.match(source, /async function readLiveHfSafetyState[\s\S]{0,500}hm\.pool\(\{ blockTag \}\)/);
  assert.match(source, /async function assertHfRepairTopology[\s\S]{0,700}hm\.hfRepairTriggerBps\(\{ blockTag \}\)/);
  const safetyTopology = source.slice(
    source.indexOf('async function assertHfRepairTopology'),
    source.indexOf('/**', source.indexOf('async function assertHfRepairTopology'))
  );
  assert.match(safetyTopology, /VAULT_ADDRESS/);
  assert.match(safetyTopology, /RANGEMANAGER_ADDRESS/);
  assert.doesNotMatch(safetyTopology, /strategyEngine/);
});

function keeperHfFixture(startingHfBps) {
  const source = fsSync.readFileSync(path.join(__dirname, '../src/keeper.js'), 'utf8');
  const section = (start, end) => {
    const from = source.indexOf(start);
    const to = source.indexOf(end, from);
    assert.ok(from >= 0 && to > from);
    return source.slice(from, to);
  };
  const state = { hfBps: startingHfBps, debt: 1000n, attempts: 0, repairSimulations: 0, ordinarySimulations: 0 };
  const incidents = [];
  const chainEthers = {
    ...ethers,
    Contract: class {
      async getUserAccountData() {
        return { totalDebtBase: state.debt, healthFactor: state.hfBps * 100_000_000_000_000n };
      }
    },
  };
  // Execute the production safety lane, post-check and error classification;
  // only external chain reads, signing and transaction outcomes are simulated.
  const { runHfSafetyLane } = new Function('ethers', 'console', `
    const CHECK_ONLY = false;
    const AAVE_POOL_ABI = [];
    const HEDGE_ERROR_IFACE = new ethers.Interface(['error HedgeCheck(uint8 code)']);
    const HEDGE_NO_ACTION_CODES = new Set([41, 42, 44]);
    ${section('function hedgeCheckCode(', 'function needsPriceCacheRefresh(')}
    ${section('async function readLiveHfSafetyState(', 'async function assertHfRepairTopology(')}
    ${section('async function trackAction(', 'function persistedActionName(')}
    ${section('async function executeHedgeIfReady(', 'async function main(')}
    return { runHfSafetyLane };
  `)(chainEthers, { log() {} });
  const provider = {};
  const wallet = { connect: () => wallet };
  const hedgeManager = {
    target: '0x1111111111111111111111111111111111111111',
    connect() { return this; },
    pool: async () => '0x2222222222222222222222222222222222222222',
    hfRepairTriggerBps: async () => 14000n,
    repairHealthFactor: {
      staticCall: async () => { state.repairSimulations++; throw { revert: { name: 'HedgeCheck', args: [42] } }; },
      populateTransaction: async () => ({ to: 'hedge-manager', data: 'repairHealthFactor' }),
    },
    adjustHedge: { staticCall: async () => {
      state.ordinarySimulations++;
      throw { revert: { name: 'HedgeCheck', args: [42] } };
    } },
  };
  const rpcPool = {
    executeSnapshotConsensusRead: async (fn) => fn(provider, 123),
    executeWithRetry: async (fn) => fn(provider),
    isProviderError: () => false,
    executeSignedTxWithRetry: async (fn, label, retries, options) => {
      assert.equal(label, 'hfRepair');
      assert.equal(options.bypassFeeCap, true);
      const payload = await fn(provider);
      assert.equal(payload.request.data, 'repairHealthFactor');
      state.attempts++;
      if (state.attempts === 1) throw new Error('Temporary repair failure');
      state.hfBps = state.attempts === 2 ? startingHfBps + 20n : 20000n;
      state.debt -= 50n;
      return confirmedReceipt(`0x${state.attempts}`);
    },
  };
  const actionAlerts = Object.fromEntries(['failure', 'success', 'critical'].map((kind) => [
    kind, async (...args) => incidents.push({ kind, args }),
  ]));
  return { state, incidents, run: () => runHfSafetyLane({ rpcPool, hedgeManager, wallet, actionAlerts }) };
}

for (const startingHfBps of [13900n, 12500n, 11500n, 10500n]) {
  test(`keeper HF ${Number(startingHfBps) / 10000}: repair failure and partial recovery keep automatic repair eligible`, async () => {
    const { state, incidents, run } = keeperHfFixture(startingHfBps);
    await assert.rejects(run(), /HF remains below the on-chain repair trigger/);
    assert.equal(state.repairSimulations, 0, 'a lone simulation cannot veto emergency repair');
    assert.equal(state.ordinarySimulations, 0, 'ordinary hedge eligibility cannot clear a failed HF repair');
    assert.equal(incidents.at(-1).kind, 'failure');
    await assert.rejects(run(), /HF remains below the on-chain repair trigger/);
    assert.equal(incidents.at(-1).kind, 'critical', 'a partial repayment remains an incident until HF is restored');
    assert.match(incidents.at(-1).args[1], /Les réparations automatiques restent prioritaires/);
    assert.deepEqual(await run(), { required: true, repaired: true });
    assert.deepEqual(await run(), { required: false, repaired: false });
    assert.equal(state.attempts, 3, 'recovered HF suppresses duplicate transactions');
  });
}

test('RPC timeout releases a silent provider call', async () => {
  const pool = Object.create(RPCPool.prototype);
  await assert.rejects(
    pool.withTimeout(() => new Promise(() => {}), 5, 'silent read'),
    (error) => error.code === 'TIMEOUT' && /silent read timeout/.test(error.message)
  );
});

test('RPC chain authentication rejects an endpoint from another network', async () => {
  const pool = Object.create(RPCPool.prototype);
  pool.chainId = '42161';
  pool.withTimeout = async (fn) => await fn();
  const entry = {
    provider: { send: async () => '0x1' },
    healthy: true,
    chainVerified: false,
    chainMismatch: false,
  };

  await assert.rejects(
    pool._verifyProviderChain(entry),
    (error) => error.code === 'RPC_CHAIN_MISMATCH'
  );
  assert.equal(entry.healthy, false);
  assert.equal(entry.chainVerified, false);
  assert.equal(entry.chainMismatch, true);
});

test('a wrong-chain endpoint is excluded while an authenticated fallback remains usable', async () => {
  const pool = Object.create(RPCPool.prototype);
  pool.chainId = '42161';
  pool.withTimeout = async (fn) => await fn();
  const wrong = {
    provider: { send: async () => '0x1' },
    healthy: true,
    chainVerified: false,
    chainMismatch: false,
  };
  const correct = {
    provider: { send: async () => '0xa4b1' },
    healthy: true,
    chainVerified: false,
    chainMismatch: false,
  };
  pool.providers = [wrong, correct];

  await pool.verifyProviderChains();

  assert.equal(wrong.healthy, false);
  assert.equal(wrong.chainMismatch, true);
  assert.equal(correct.chainVerified, true);
  assert.equal(correct.healthy, true);
});

test('signed nonce and broadcast paths never consult a rejected wrong-chain endpoint', async () => {
  const pool = Object.create(RPCPool.prototype);
  pool.chainId = '42161';
  pool.signerAddress = '0x0000000000000000000000000000000000000011';
  pool.withTimeout = async (fn) => await fn();
  let wrongChainCalls = 0;
  let correctBroadcasts = 0;
  let broadcasted = false;
  const wrong = {
    getTransactionCount: async () => { wrongChainCalls += 1; return 999; },
    getTransactionReceipt: async () => { wrongChainCalls += 1; return null; },
    broadcastTransaction: async () => { wrongChainCalls += 1; },
  };
  const correct = {
    getTransactionCount: async () => 7,
    getTransactionReceipt: async (hash) => broadcasted ? confirmedReceipt(hash) : null,
    broadcastTransaction: async () => { correctBroadcasts += 1; broadcasted = true; },
  };
  pool.providers = [
    { provider: wrong, healthy: false, errorCount: 0, chainVerified: false, chainMismatch: true },
    { provider: correct, healthy: true, errorCount: 0, chainVerified: true, chainMismatch: false },
  ];

  assert.equal(await pool._latestSignerNonce(), null, 'wrong-chain peers do not lower configured quorum');
  pool.providers.push({ ...pool.providers[1], provider: { ...correct } });
  assert.equal(await pool._latestSignerNonce(), 7);
  const receipt = await withSignerContext(pool, () => pool._broadcastSignedTransaction('0x1234', '0xabcd', 'rebalance', 0, 1));

  assert.equal(receipt.status, 1);
  assert.equal(correctBroadcasts, 2);
  assert.equal(wrongChainCalls, 0);
});

test('nonce conflicts are not treated as an already-known raw transaction', () => {
  const pool = Object.create(RPCPool.prototype);
  assert.equal(pool.isAlreadyKnownTx(new Error('already known')), true);
  assert.equal(pool.isAlreadyKnownTx(new Error('nonce too low')), false);
  assert.equal(pool.isAlreadyKnownTx(new Error('nonce has already been used')), false);
  assert.equal(pool.isConsumedNonceError(new Error('nonce too low')), true);
  assert.equal(pool.isConsumedNonceError(new Error('nonce has already been used')), true);
});

const { acquireSignerFileLock } = require('../src/utils/signer-file-lock');
async function withSignerContext(pool, operation) {
  const ownedDir = !pool.processLockFile && !pool.pendingTxFile
    ? fsSync.mkdtempSync(path.join(os.tmpdir(), 'keeper-unit-lock-')) : null;
  const previousPath = pool.processLockFile;
  pool.processLockFile ||= path.join(ownedDir || path.dirname(pool.pendingTxFile), 'signer.lock');
  const lock = await acquireSignerFileLock(pool.processLockFile);
  try { return await lock.run(operation); }
  finally {
    lock.release();
    if (ownedDir) { fsSync.rmSync(ownedDir, { recursive: true, force: true }); pool.processLockFile = previousPath; }
  }
}

function configureSignerState(pool, { dir, wallet, poolName = 'POOL' }) {
  pool.stateDir = dir;
  pool.configuredPendingTxFile = null;
  pool.pendingTxFile = null;
  pool.processLockFile = null;
  pool.signerAddress = wallet.address.toLowerCase();
  pool.signerWallet = wallet;
  pool.maxGasPriceWei = ethers.parseUnits('10', 'gwei');
  pool.chainId = '42161';
  pool.poolName = poolName;
}

test('nonce reconciliation requires agreement and ignores one high outlier', async () => {
  const pool = Object.create(RPCPool.prototype);
  pool.providers = [{}, {}, {}];
  pool.signerAddress = '0x0000000000000000000000000000000000000011';
  pool.withTimeout = async (fn) => await fn();
  pool._authenticatedProviderEntries = async () => [7, 7, 999].map((nonce) => ({
    provider: { getTransactionCount: async () => nonce },
  }));
  assert.equal(await pool._latestSignerNonce(), 7);
});

test('nonce reconciliation requires configured quorum despite an unavailable RPC', async () => {
  const pool = Object.create(RPCPool.prototype);
  pool.providers = [{}, {}, {}];
  pool.signerAddress = '0x0000000000000000000000000000000000000011';
  pool.withTimeout = async (fn) => await fn();
  pool._authenticatedProviderEntries = async () => [
    { provider: { getTransactionCount: async () => 7 } },
    { provider: { getTransactionCount: async () => { throw new Error('offline'); } } },
  ];
  assert.equal(await pool._latestSignerNonce(), null);

  pool._authenticatedProviderEntries = async () => [7, 8].map((nonce) => ({
    provider: { getTransactionCount: async () => nonce },
  }));
  assert.equal(await pool._latestSignerNonce(), null);
});

test('signing nonce keeps one-RPC liveness but rejects two live disagreements', async () => {
  const pool = Object.create(RPCPool.prototype);
  pool.signerAddress = '0x0000000000000000000000000000000000000011';
  pool.withTimeout = async (fn) => await fn();
  pool.providers = [{}, {}];
  let entries = [
    { provider: { getTransactionCount: async () => 7 } },
    { provider: { getTransactionCount: async () => { throw new Error('offline'); } } },
  ];
  pool._authenticatedProviderEntries = async () => entries;
  await assert.rejects(pool._signingNonce(), { code: 'RPC_SIGNING_NONCE_QUORUM_UNAVAILABLE' });
  pool.providers = [{}];
  assert.equal(await pool._signingNonce(), 7);
  pool.providers = [{}, {}];

  entries = [7, 8].map((nonce) => ({ provider: { getTransactionCount: async () => nonce } }));
  await assert.rejects(() => pool._signingNonce(), { code: 'RPC_SIGNING_NONCE_QUORUM_UNAVAILABLE' });
});

test('critical reads and receipts keep one-RPC liveness but reject live disagreement', async () => {
  const pool = Object.create(RPCPool.prototype);
  pool.withTimeout = async (fn) => await fn();
  pool.providers = [{}, {}];
  let entries = [
    { provider: { read: async () => 'canonical' } },
    { provider: { read: async () => { throw new Error('offline'); } } },
  ];
  pool._authenticatedProviderEntries = async () => entries;
  await assert.rejects(pool.executeConsensusRead((provider) => provider.read(), String, 'test read'), { code: 'RPC_READ_QUORUM_UNAVAILABLE' });
  pool.providers = [{}];
  assert.equal(await pool.executeConsensusRead((provider) => provider.read(), String, 'single configured read'), 'canonical');
  pool.providers = [{}, {}];

  entries = ['canonical', 'forked'].map((value) => ({ provider: { read: async () => value } }));
  await assert.rejects(
    () => pool.executeConsensusRead((provider) => provider.read(), String, 'test read'),
    { code: 'RPC_READ_QUORUM_UNAVAILABLE' }
  );

  const txHash = '0xabcd';
  const survivingReceipt = confirmedReceipt(txHash);
  entries = [
    { provider: { getTransactionReceipt: async () => survivingReceipt } },
    { provider: { getTransactionReceipt: async () => { throw new Error('offline'); } } },
  ];
  assert.equal(await pool._readReceiptQuorum(entries, txHash, 'test receipt'), null);
  pool.providers = [{}];
  assert.deepEqual(await pool._readReceiptQuorum(entries.slice(0, 1), txHash, 'single configured RPC'), survivingReceipt);
  pool.providers = [{}, {}];
  assert.deepEqual(await pool._readReceiptQuorum([entries[0], entries[0]], txHash, 'two matching RPCs'), survivingReceipt);

  const conflictingBlockHash = `0x${'cd'.repeat(32)}`;
  entries[1] = {
    provider: {
      getTransactionReceipt: async () => ({ ...confirmedReceipt(txHash), blockHash: conflictingBlockHash }),
    },
  };
  assert.equal(await pool._readReceiptQuorum(entries, txHash, 'test receipt'), null);
});

test('signed broadcast reconciles a consumed nonce through the next RPC', async () => {
  const pool = Object.create(RPCPool.prototype);
  pool.withTimeout = async (fn) => await fn();
  let unhealthyMarks = 0;
  pool.markUnhealthy = () => { unhealthyMarks += 1; };
  let broadcasted = false;
  const expectedReceipt = confirmedReceipt('0xabcd');
  const first = {
    getTransactionReceipt: async () => broadcasted ? expectedReceipt : null,
    broadcastTransaction: async () => { broadcasted = true; throw new Error('nonce too low'); },
  };
  const second = {
    getTransactionReceipt: async () => broadcasted ? expectedReceipt : null,
    broadcastTransaction: async () => { broadcasted = true; },
  };
  const entries = [first, second].map((provider) => ({ provider }));
  pool.providers = entries;
  pool._authenticatedProviderEntries = async () => entries;

  assert.equal(
    await withSignerContext(pool, () => pool._broadcastSignedTransaction('0x1234', '0xabcd', 'rebalance', 0, 1)),
    expectedReceipt
  );
  assert.equal(unhealthyMarks, 0, 'a consumed nonce is not an RPC health failure');
});

test('keeper rejects RPC fee suggestions above its env-defined ceiling', () => {
  const pool = Object.create(RPCPool.prototype);
  pool.maxGasPriceWei = ethers.parseUnits('10', 'gwei');
  assert.throws(
    () => pool._assertFeeCap({ maxFeePerGas: ethers.parseUnits('11', 'gwei') }, 'rebalance'),
    /above KEEPER_MAX_GAS_PRICE_GWEI/
  );
});

test('fee-cap bypass is restricted to the configured HF repair calldata', () => {
  const pool = Object.create(RPCPool.prototype);
  const target = '0x00000000000000000000000000000000000000a1';
  pool.hfRepairTargetAddress = target.toLowerCase();
  pool.maxGasPriceWei = ethers.parseUnits('0.1', 'gwei');
  const expensiveRepair = {
    to: target,
    data: '0x30cbb735',
    value: 0n,
    gasLimit: 500_000n,
    maxFeePerGas: ethers.parseUnits('1', 'gwei'),
  };

  assert.equal(pool._applyFeeCapPolicy(expensiveRepair, 'hfRepair', true), true);
  assert.equal(pool._applyFeeCapPolicy({ ...expensiveRepair, maxFeePerGas: ethers.parseUnits('30', 'gwei') }, 'hfRepair', true), true);
  assert.throws(
    () => pool._applyFeeCapPolicy({ ...expensiveRepair, data: '0x12345678' }, 'hfRepair', true),
    /restricted to configured repairHealthFactor/
  );
  assert.throws(
    () => pool._applyFeeCapPolicy(expensiveRepair, 'adjustHedge', false),
    /above KEEPER_MAX_GAS_PRICE_GWEI/
  );
});

test('pending transaction can be replaced with the same nonce and a bounded fee bump', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-fee-replacement-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const wallet = ethers.Wallet.createRandom();
  const pool = Object.create(RPCPool.prototype);
  configureSignerState(pool, { dir, wallet });
  const provider = { send: async () => '0xa4b1', getFeeData: async () => ({ gasPrice: 2n }) };
  pool.providers = [{ provider, healthy: true, chainVerified: true, chainMismatch: false }];
  pool.withTimeout = async (fn) => await fn();
  await pool._ensureSignerState(provider);

  const rawTx = await wallet.signTransaction({
    chainId: 42161,
    nonce: 4,
    gasLimit: 21_000n,
    gasPrice: 1n,
    to: '0x0000000000000000000000000000000000000001',
  });
  const txHash = ethers.keccak256(rawTx);
  await withSignerContext(pool, () => pool._persistSignedTx(rawTx, txHash, 'rebalance', 4));
  let replacementRaw;
  pool._broadcastSignedTransaction = async (raw) => {
    replacementRaw = raw;
    return { status: 1 };
  };

  const result = await withSignerContext(pool, () => pool._replacePendingSignedTx(pool._readPendingSignedTx(), 1));
  const replacement = ethers.Transaction.from(replacementRaw);
  assert.equal(result.status, 'confirmed');
  assert.equal(replacement.nonce, 4);
  assert.ok(replacement.gasPrice > 1n);
  assert.ok(replacement.gasPrice <= pool.maxGasPriceWei);
  assert.equal(fsSync.existsSync(pool.pendingTxFile), false);
});

test('persisted HF repair can be replaced above the normal fee cap', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-hf-replacement-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const wallet = ethers.Wallet.createRandom();
  const pool = Object.create(RPCPool.prototype);
  configureSignerState(pool, { dir, wallet, poolName: 'DN' });
  pool.maxGasPriceWei = 10n;
  const target = '0x00000000000000000000000000000000000000a1';
  const provider = { send: async () => '0xa4b1', getFeeData: async () => ({ gasPrice: 20n }) };
  pool.providers = [{ provider, healthy: true, chainVerified: true, chainMismatch: false }];
  pool.withTimeout = async (fn) => await fn();
  await pool._ensureSignerState(provider);

  const rawTx = await wallet.signTransaction({
    chainId: 42161,
    nonce: 5,
    gasLimit: 100_000n,
    gasPrice: 1n,
    to: target,
    data: '0x30cbb735',
  });
  const txHash = ethers.keccak256(rawTx);
  await withSignerContext(pool, () => pool._persistSignedTx(rawTx, txHash, 'hfRepair', 5, {
    feeCapExempt: true,
    feeCapExemptTarget: target,
  }));
  let replacementRaw;
  pool._broadcastSignedTransaction = async (raw) => {
    replacementRaw = raw;
    return { status: 1 };
  };

  const persisted = pool._readPendingSignedTx();
  assert.equal(persisted.feeCapExempt, true);
  const result = await withSignerContext(pool, () => pool._replacePendingSignedTx(persisted, 1));
  const replacement = ethers.Transaction.from(replacementRaw);
  assert.equal(result.status, 'confirmed');
  assert.equal(replacement.nonce, 5);
  assert.equal(replacement.to, ethers.getAddress(target));
  assert.equal(replacement.data, '0x30cbb735');
  assert.ok(replacement.gasPrice > pool.maxGasPriceWei);
  assert.equal(fsSync.existsSync(pool.pendingTxFile), false);
});

for (const [name, nonce, pendingNonces] of [
  ['one RPC', 6, [7]],
  ['divergent mempools', 6, [7, 6, null]],
  ['nonce zero', 0, [1, 0, null]],
]) {
 test(`critical HF repair replaces the journal nonce with ${name}`, async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-hf-preemption-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const signingWallet = ethers.Wallet.createRandom();
  const pool = Object.create(RPCPool.prototype);
  configureSignerState(pool, { dir, wallet: signingWallet, poolName: 'DN' });
  pool.maxGasPriceWei = 10n;
  pool.emergencyMaxGasPriceWei = 200n;
  const repairTarget = '0x00000000000000000000000000000000000000a1';
  pool.hfRepairTargetAddress = repairTarget.toLowerCase();
  const nonceReads = [];
  const entries = pendingNonces.map(pendingNonce => ({
    healthy: true, chainVerified: true, chainMismatch: false,
    provider: {
      getFeeData: async () => ({ gasPrice: 100n }),
      estimateGas: async () => 100000n,
      getTransactionCount: async (_signer, tag) => {
        nonceReads.push(tag);
        if (pendingNonce === null) throw new Error('RPC offline');
        return tag === 'pending' ? pendingNonce : nonce;
      },
      getTransactionReceipt: async () => null,
    },
  }));
  const provider = entries[0].provider;
  pool.providers = entries;
  pool.pendingTxFile = path.join(dir, 'pending.json');
  pool.getProvider = () => provider;
  pool._ensureSignerState = async () => {};
  pool._authenticatedProviderEntries = async () => entries;
  pool.withTimeout = async (fn) => await fn();
  pool.executeWithRetry = async (fn) => await fn(provider);

  const ordinaryRaw = await signingWallet.signTransaction({
    chainId: 42161,
    nonce,
    gasLimit: 100_000n,
    gasPrice: 1n,
    to: '0x0000000000000000000000000000000000000002',
    data: '0x12345678',
  });
  const ordinaryHash = ethers.keccak256(ordinaryRaw);
  await withSignerContext(pool, () => pool._persistSignedTx(ordinaryRaw, ordinaryHash, 'rebalance', nonce));

  let replacementRaw;
  pool._broadcastSignedTransaction = async (raw) => {
    replacementRaw = raw;
    return { status: 1, hash: ethers.keccak256(raw) };
  };
  // Real ethers population must not perform a hidden pending-nonce lookup.
  const preparedWallet = signingWallet.connect({
    getNetwork: async () => ({ chainId: 42161n }),
    getFeeData: async () => ({ gasPrice: 100n }),
    getTransactionCount: async () => { throw new Error('implicit pending nonce lookup'); },
  });

  const receipt = await pool.executeSignedTxWithRetry(async () => ({
    wallet: preparedWallet,
    request: { to: repairTarget, data: '0x30cbb735', value: 0n, type: 0, gasLimit: 500_000n, gasPrice: 100n },
  }), 'hfRepair', 1, { bypassFeeCap: true });

  const replacement = ethers.Transaction.from(replacementRaw);
  assert.equal(receipt.status, 1);
  assert.equal(replacement.nonce, nonce);
  assert.ok(nonceReads.includes('latest'));
  assert.ok(!nonceReads.includes('pending'));
  assert.equal(replacement.to, ethers.getAddress(repairTarget));
  assert.equal(replacement.data, '0x30cbb735');
  assert.ok(replacement.gasPrice > pool.maxGasPriceWei);
  assert.equal(fsSync.existsSync(pool.pendingTxFile), false);
});
}

test('signed transaction failover prepares and signs once, then rebroadcasts the same raw tx', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-shared-signer-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const pool = Object.create(RPCPool.prototype);
  const broadcasts = [];
  const first = {
    send: async () => '0xa4b1',
    getTransactionCount: async () => 7,
    getTransactionReceipt: async (hash) => broadcasts.length >= 2 ? confirmedReceipt(hash) : null,
    broadcastTransaction: async (rawTx) => {
      broadcasts.push(rawTx);
      const error = new Error('primary network unavailable');
      error.code = 'NETWORK_ERROR';
      throw error;
    },
  };
  const second = {
    send: async () => '0xa4b1',
    getTransactionCount: async () => 7,
    getTransactionReceipt: async (hash) => broadcasts.length >= 2 ? confirmedReceipt(hash) : null,
    broadcastTransaction: async (rawTx) => { broadcasts.push(rawTx); },
  };
  pool.providers = [first, second].map((provider) => ({ provider, healthy: true, errorCount: 0 }));
  pool.currentIndex = 0;
  const signingWallet = ethers.Wallet.createRandom();
  configureSignerState(pool, { dir, wallet: signingWallet });
  const timeoutLabels = [];
  pool.withTimeout = async (fn, _timeoutMs, label) => {
    timeoutLabels.push(label);
    return await fn();
  };

  let prepareCount = 0;
  let populateCount = 0;
  let signCount = 0;
  const wallet = {
    address: signingWallet.address,
    populateTransaction: async (request) => {
      populateCount += 1;
      return {
        ...request,
        chainId: 42161,
        nonce: 7,
        gasLimit: 21_000n,
        gasPrice: 1n,
      };
    },
    signTransaction: async (request) => {
      signCount += 1;
      return await signingWallet.signTransaction(request);
    },
  };
  const receipt = await pool.executeSignedTxWithRetry(async (provider) => {
    prepareCount += 1;
    assert.equal(provider, first);
    return { wallet, request: { to: '0x0000000000000000000000000000000000000001' } };
  }, 'rebalance');

  assert.equal(receipt.status, 1);
  assert.equal(prepareCount, 1);
  assert.equal(populateCount, 1);
  assert.equal(signCount, 1);
  assert.equal(broadcasts.length, 2);
  assert.equal(broadcasts[0], broadcasts[1]);
  assert.ok(timeoutLabels.some((label) => label.includes('broadcast')));
  assert.ok(timeoutLabels.some((label) => label.includes('receipt')));
});

test('signed transaction persistence is atomic and hash-bound across restarts', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-pending-tx-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const pool = Object.create(RPCPool.prototype);
  pool.pendingTxFile = path.join(dir, 'pending.json');
  pool.chainId = '42161';
  pool.poolName = 'POOL';
  const wallet = ethers.Wallet.createRandom();
  pool.signerAddress = wallet.address.toLowerCase();
  const rawTx = await wallet.signTransaction({
    chainId: 42161,
    nonce: 9,
    gasLimit: 21_000n,
    gasPrice: 1n,
    to: '0x0000000000000000000000000000000000000001',
  });
  const txHash = ethers.keccak256(rawTx);

  await withSignerContext(pool, () => pool._persistSignedTx(rawTx, txHash, 'rebalance', 9));
  assert.deepEqual(pool._readPendingSignedTx(), {
    schemaVersion: 2,
    rawTx,
    txHash,
    label: 'rebalance',
    poolName: 'POOL',
    signer: wallet.address.toLowerCase(),
    chainId: '42161',
    nonce: 9,
    createdAt: pool._readPendingSignedTx().createdAt,
  });
  assert.equal(fsSync.statSync(pool.pendingTxFile).mode & 0o777, 0o600);
  await withSignerContext(pool, () => pool._clearPersistedSignedTx(txHash));
  assert.equal(fsSync.existsSync(pool.pendingTxFile), false);
});

test('legacy custom pending journal migrates under the canonical signer lock', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-canonical-state-'));
  const legacyDir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-legacy-state-'));
  t.after(() => Promise.all([
    fs.rm(dir, { recursive: true, force: true }),
    fs.rm(legacyDir, { recursive: true, force: true }),
  ]));
  const wallet = ethers.Wallet.createRandom();
  const pool = Object.create(RPCPool.prototype);
  configureSignerState(pool, { dir, wallet });
  pool.configuredPendingTxFile = path.join(legacyDir, 'custom-pending.json');
  const provider = { send: async () => '0xa4b1' };
  pool.providers = [{ provider, healthy: true, chainVerified: true, chainMismatch: false }];
  await pool._ensureSignerState(provider);

  const rawTx = await wallet.signTransaction({
    chainId: 42161,
    nonce: 10,
    gasLimit: 21_000n,
    gasPrice: 1n,
    to: '0x0000000000000000000000000000000000000001',
  });
  const txHash = ethers.keccak256(rawTx);
  fsSync.writeFileSync(pool.configuredPendingTxFile, `${JSON.stringify({
    schemaVersion: 2,
    rawTx,
    txHash,
    label: 'legacy pool action',
    poolName: 'POOL',
    signer: wallet.address.toLowerCase(),
    chainId: '42161',
    nonce: 10,
    createdAt: new Date().toISOString(),
  })}\n`, { mode: 0o600 });

  const migrated = await pool._withSignerLock(provider, async () => pool._readPendingSignedTx());
  assert.equal(migrated.txHash, txHash);
  assert.equal(fsSync.existsSync(pool.configuredPendingTxFile), false);
  assert.equal(fsSync.existsSync(pool.pendingTxFile), true);
  assert.equal(fsSync.statSync(pool.pendingTxFile).mode & 0o777, 0o600);
});

test('same signer on two pools shares state and serializes signed actions', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-signer-lock-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const wallet = ethers.Wallet.createRandom();
  const first = Object.create(RPCPool.prototype);
  const second = Object.create(RPCPool.prototype);
  configureSignerState(first, { dir, wallet, poolName: 'STANDARD' });
  configureSignerState(second, { dir, wallet, poolName: 'DN' });
  const provider = { send: async () => '0xa4b1' };
  first.providers = [{ provider, healthy: true, chainVerified: false, chainMismatch: false }];
  second.providers = [{ provider, healthy: true, chainVerified: false, chainMismatch: false }];
  await first._ensureSignerState(provider);
  await second._ensureSignerState(provider);
  assert.equal(first.pendingTxFile, second.pendingTxFile);
  assert.equal(first.processLockFile, second.processLockFile);

  const order = [];
  await Promise.all([
    first._withSignerLock(provider, async () => {
      order.push('first-start');
      await new Promise(resolve => setTimeout(resolve, 30));
      order.push('first-end');
    }),
    second._withSignerLock(provider, async () => {
      order.push('second-start');
      order.push('second-end');
    }),
  ]);
  assert.deepEqual(order, ['first-start', 'first-end', 'second-start', 'second-end']);
});

test('a stale signer lock is reclaimed even when its PID has been reused', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-stale-lock-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const wallet = ethers.Wallet.createRandom();
  const pool = Object.create(RPCPool.prototype);
  configureSignerState(pool, { dir, wallet });
  const provider = { send: async () => '0xa4b1' };
  pool.providers = [{ provider, healthy: true, chainVerified: false, chainMismatch: false }];
  await pool._ensureSignerState(provider);
  fsSync.writeFileSync(pool.processLockFile, `${JSON.stringify({ version: 2, pid: process.pid, processStartIdentity: 'ps:historical-process', token: 'stale' })}\n`, { mode: 0o600 });
  const staleAt = new Date(Date.now() - 3 * 60_000);
  fsSync.utimesSync(pool.processLockFile, staleAt, staleAt);

  let executed = false;
  await pool._withSignerLock(provider, async () => { executed = true; });
  assert.equal(executed, true);
  assert.equal(fsSync.existsSync(pool.processLockFile), false);
});

test('persisted transaction is cleared when its nonce was mined by a replacement', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-replaced-nonce-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const wallet = ethers.Wallet.createRandom();
  const pool = Object.create(RPCPool.prototype);
  configureSignerState(pool, { dir, wallet });
  const provider = {
    send: async () => '0xa4b1',
    getTransactionReceipt: async () => null,
    getTransactionCount: async () => 12,
  };
  pool.providers = [{ provider, healthy: true, errorCount: 0 }];
  pool.currentIndex = 0;
  pool.withTimeout = async (fn) => await fn();
  await pool._ensureSignerState(provider);

  const rawTx = await wallet.signTransaction({
    chainId: 42161,
    nonce: 11,
    gasLimit: 21_000n,
    gasPrice: 1n,
    to: '0x0000000000000000000000000000000000000001',
  });
  const txHash = ethers.keccak256(rawTx);
  await withSignerContext(pool, () => pool._persistSignedTx(rawTx, txHash, 'rebalance', 11));

  const recovered = await pool.reconcilePendingSignedTx();
  assert.equal(recovered.status, 'replaced');
  assert.equal(recovered.label, 'rebalance');
  assert.equal(fsSync.existsSync(pool.pendingTxFile), false);
});

test('chunk count and splitting stay in BigInt arithmetic', () => {
  const amountIn = 10n * 10n ** 18n;
  const priceUsd8 = 3_000n * 100_000_000n;
  const plan = calculateChunkPlan(amountIn, priceUsd8, 18, 10_000n);

  assert.equal(plan.amountUsd8, 30_000n * 100_000_000n);
  assert.equal(plan.chunkCount, 3n);

  const chunks = divideIntoChunks(amountIn, plan.chunkCount);
  assert.equal(chunks.length, 3);
  assert.equal(chunks.reduce((sum, value) => sum + value, 0n), amountIn);
  assert.ok(chunks.every((value) => typeof value === 'bigint'));
});

test('a high-TVL DN plan is simulated through the resumable module, never atomic rebalance', async () => {
  let atomicCalls = 0;
  let progressiveCalls = 0;
  const wallet = { connect: () => wallet };
  const rangeManager = {
    connect: () => ({
      rebalance: { staticCall: async () => { atomicCalls += 1; } },
    }),
  };
  const secureBotModule = {
    connect: () => ({
      beginProgressiveRebalance: {
        staticCall: async (decisionHash) => {
          progressiveCalls += 1;
          assert.equal(decisionHash, '0x' + '11'.repeat(32));
        },
      },
    }),
  };
  const rpcPool = { executeWithRetry: async (fn) => await fn({}) };
  const rebalancer = new Rebalancer(rangeManager, {}, {}, {}, wallet, rpcPool, secureBotModule);

  await rebalancer._simulateRebalance({
    chunkCount: 2n,
    decisionHash: '0x' + '11'.repeat(32),
  });

  assert.equal(progressiveCalls, 1);
  assert.equal(atomicCalls, 0);
});

test('a high-TVL DN plan does not allocate a stale off-chain chunk array', async () => {
  const rangeManager = {
    connect: () => ({
      initMultiSwapTvl: async () => 10n,
      config: async () => ({ token0Decimals: 0, token1Decimals: 0, maxSlippageBps: 100 }),
    }),
  };
  const rpcPool = { executeWithRetry: async (fn) => await fn({}) };
  const rebalancer = new Rebalancer(rangeManager, {}, {}, {}, {}, rpcPool, {});
  const plan = await rebalancer._buildPlan(
    true,
    1_000n,
    { price0: 100_000_000n, price1: 100_000_000n },
    false
  );

  assert.equal(plan.chunkCount, 100n);
  assert.deepEqual(plan.swapAmounts, []);
  assert.deepEqual(plan.minOuts, []);
});

test('progressive DN rebalance recomputes the remaining plan after every confirmed chunk', async () => {
  let safetyChecks = 0;
  const rebalancer = new Rebalancer({}, {}, {}, {}, {}, {}, {}, async () => {
    safetyChecks += 1;
  });
  rebalancer._maybeRefreshProgressiveTarget = async () => false;
  const methods = [];
  const remaining = [25n, 15n, 5n];
  let statusReads = 0;
  rebalancer.getProgressiveRebalanceStatus = async () => (++statusReads === 1 ? 0 : 2);
  rebalancer._sendProgressiveTransaction = async (method, args) => {
    methods.push({ method, amount: BigInt(args[0] || 0n) });
    return { hash: `0x${methods.length}` };
  };
  rebalancer._readProgressivePlan = async () => ({
    status: 2,
    plan: { swapNeeded: true, zeroForOne: true, amountIn: remaining.shift() },
    priceCache: { price0: 100_000_000n, price1: 100_000_000n },
    cfg: { token0Decimals: 0, token1Decimals: 0, maxSlippageBps: 100 },
    capUsd: 10n,
  });
  rebalancer._progressiveAmountCap = () => 10n;
  rebalancer._oracleMinOut = (_direction, amount) => amount;

  const result = await rebalancer._runProgressiveRebalance('0x' + '22'.repeat(32));

  assert.deepEqual(methods, [
    { method: 'beginProgressiveRebalance', amount: BigInt('0x' + '22'.repeat(32)) },
    { method: 'continueProgressiveRebalance', amount: 10n },
    { method: 'continueProgressiveRebalance', amount: 10n },
    { method: 'finalizeProgressiveRebalance', amount: 5n },
  ]);
  assert.equal(remaining.length, 0);
  assert.equal(safetyChecks, 4);
  assert.equal(result.success, true);
  assert.equal(result.txHashes.length, 4);
});

test('progressive chunks respect total and reverse-direction on-chain budgets', () => {
  const rebalancer = new Rebalancer({}, {}, {}, {}, {}, {});
  const usd8 = 100_000_000n;
  const base = {
    priceCache: { price0: usd8, price1: usd8 },
    cfg: { token0Decimals: 0, token1Decimals: 0 },
    capUsd: 10n,
    budgetUsd8: 5n * usd8,
    cycleBudgetUsd8: 5n * usd8,
    reverseBudgetUsd8: 1n * usd8,
    initialZeroForOne: true,
  };
  assert.equal(rebalancer._progressiveAmountCap({ ...base, plan: { zeroForOne: true } }), 5n);
  assert.equal(rebalancer._progressiveAmountCap({ ...base, plan: { zeroForOne: false } }), 1n);
  assert.throws(
    () => rebalancer._progressiveAmountCap({ ...base, reverseBudgetUsd8: 0n, plan: { zeroForOne: false } }),
    /budget exhausted/
  );
});

test('atomic action gas is buffered but never allowed to reach the block limit', async () => {
  const rebalancer = new Rebalancer({}, {}, {}, {}, {}, {});
  const signer = { address: '0x0000000000000000000000000000000000000011' };
  const provider = {
    estimateGas: async () => 100n,
    getBlock: async () => ({ gasLimit: 1_000n }),
  };
  assert.equal((await rebalancer._boundTransactionGas(provider, signer, {}, 'rebalance')).gasLimit, 120n);
  provider.estimateGas = async () => 1_000n;
  await assert.rejects(rebalancer._boundTransactionGas(provider, signer, {}, 'rebalance'), /above block limit/);
});

test('failure threshold and recovery survive a restart', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-alerts-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const stateFile = path.join(dir, 'state.json');
  const messages = [];
  const sender = async (message) => { messages.push(message); return true; };

  const first = new PersistentActionAlerts({ poolName: 'POOL', stateFile, sender });
  await first.init();
  await first.failure('deposit', 'one');
  await first.failure('deposit', 'two');
  assert.equal(messages.length, 0);
  await first.failure('deposit', 'three');
  assert.equal(messages.length, 1);

  const restarted = new PersistentActionAlerts({ poolName: 'POOL', stateFile, sender });
  await restarted.init();
  await restarted.success('deposit', 'processed');
  assert.equal(messages.length, 2);
  assert.match(messages[1], /^\[POOL\] Keeper deposit recovered/);
});

test('critical keeper alert is immediate, persisted and deduplicated', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'keeper-critical-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const stateFile = path.join(dir, 'state.json');
  const messages = [];
  const alerts = new PersistentActionAlerts({
    poolName: 'POOL',
    stateFile,
    sender: async (message) => { messages.push(message); return true; },
  });
  await alerts.init();
  await alerts.critical('hfRepairPostCheck', 'HF 1.35 remains below 1.40');
  await alerts.critical('hfRepairPostCheck', 'duplicate');
  assert.equal(messages.length, 1);
  assert.match(messages[0], /CRITICAL hfRepairPostCheck/);
});

test('confirmed hedge transactions require an on-chain HF post-check without a manual handover', () => {
  const keeper = fsSync.readFileSync(path.join(__dirname, '..', 'src', 'keeper.js'), 'utf8');
  assert.match(keeper, /hfRepairTriggerBps\(\{ blockTag \}\)/);
  assert.match(keeper, /hfRepairPostCheck/);
  assert.match(keeper, /hfBps <= 12_500n/);
  assert.match(keeper, /HF impossible à vérifier après la transaction confirmée/);
  assert.match(keeper, /Les réparations automatiques restent prioritaires aux contrôles suivants/);
  assert.doesNotMatch(keeper, /Contrôle Safe immédiat requis|alerte Safe renforcée et intervention immédiate/);
});

function readJavaScriptTree(dir) {
  return fsSync.readdirSync(dir, { withFileTypes: true }).map((entry) => {
    const target = path.join(dir, entry.name);
    if (entry.isDirectory()) return readJavaScriptTree(target);
    return entry.name.endsWith('.js') ? fsSync.readFileSync(target, 'utf8') : '';
  }).join('\n');
}

test('community keeper source has no protocol Telegram, Tenderly or AWS secret transport', () => {
  const source = readJavaScriptTree(path.join(__dirname, '..', 'src'));
  assert.doesNotMatch(
    source,
    /TELEGRAM_|api\.telegram\.org|sendTelegram|TENDERLY_|tenderly\.co|aws-sdk|SecretsManager|secrets-manager|AWS_SECRET/i
  );
});

test('rebalance syncs fees before planning and refreshes only for a retryable rejection', async () => {
  const events = [];
  const wallet = { connect: () => wallet };
  const rangeManager = {
    connect: () => ({
      rebalance: {
        populateTransaction: async () => ({ to: '0x1' }),
      },
    }),
  };
  const rpcPool = {
    executeSignedTxWithRetry: async (prepare, label) => {
      events.push(`send:${label}`);
      await prepare({});
      return { hash: '0xabc' };
    },
  };
  const rebalancer = new Rebalancer(rangeManager, {}, {}, {}, wallet, rpcPool);
  let buildCount = 0;
  let simulationCount = 0;
  rebalancer._readPriceCache = async () => ({ valid: true });
  rebalancer._readRangeDecision = async () => ({ decisionHash: '0x' + '11'.repeat(32) });
  rebalancer._buildRebalancePlan = async () => {
    events.push(`build:${++buildCount}`);
    return {
      decisionHash: '0x' + '11'.repeat(32),
      swapAmounts: [],
      minOuts: [],
      tokenIn: '0x1',
      tokenOut: '0x2',
      chunkCount: 0n,
    };
  };
  rebalancer._simulateRebalance = async () => {
    events.push(`simulate:${++simulationCount}`);
    if (simulationCount === 1) throw new Error('stale plan');
  };
  rebalancer._refreshPriceCacheForAction = async () => {
    events.push('refresh');
    return { valid: true };
  };
  rebalancer._syncFeesForActionPlan = async (action) => { events.push(`sync:${action}`); };
  rebalancer._boundTransactionGas = async (_provider, _signer, request) => request;
  rebalancer._logPlan = () => {};

  const result = await rebalancer.executeRebalance(1n);
  assert.equal(result.success, true);
  assert.deepEqual(events, [
    'build:1',
    'simulate:1',
    'refresh',
    'build:2',
    'simulate:2',
    'send:rebalance',
  ]);
});

test('unrelated rebalance revert does not trigger an isolated price refresh', async () => {
  const rebalancer = new Rebalancer({}, {}, {}, {}, {}, {});
  let refreshCount = 0;
  rebalancer._readPriceCache = async () => ({ valid: true });
  rebalancer._readRangeDecision = async () => ({ decisionHash: '0x' + '11'.repeat(32) });
  rebalancer._syncFeesForActionPlan = async () => {};
  rebalancer._buildRebalancePlan = async () => ({ swapAmounts: [], minOuts: [] });
  rebalancer._simulateRebalance = async () => { throw new Error('E03 cooldown active'); };
  rebalancer._refreshPriceCacheForAction = async () => { refreshCount += 1; };

  const result = await rebalancer.executeRebalance(1n);
  assert.equal(result.success, false);
  assert.equal(refreshCount, 0);
});

test('DN rebalance no longer needed does not sync fees, refresh, or send a tx', async () => {
  const rebalancer = new Rebalancer({}, {}, {}, {}, {}, {});
  let feeSyncCount = 0;
  let refreshCount = 0;
  rebalancer._readPriceCache = async () => ({ valid: true });
  rebalancer._readRangeDecision = async () => ({ decisionHash: '0x' + '11'.repeat(32) });
  rebalancer._buildRebalancePlan = async () => ({ swapAmounts: [], minOuts: [] });
  rebalancer._simulateRebalance = async () => { throw new Error('E96'); };
  rebalancer._syncFeesForActionPlan = async () => { feeSyncCount += 1; };
  rebalancer._refreshPriceCacheForAction = async () => { refreshCount += 1; };

  const result = await rebalancer.executeRebalance(1n);
  assert.equal(result.success, true);
  assert.equal(result.noAction, true);
  assert.equal(feeSyncCount, 0);
  assert.equal(refreshCount, 0);
});

test('deposit is deferred when the final on-chain instruction requires a rebalance', async () => {
  let feeSyncCount = 0;
  let signedTxCount = 0;
  const strategyEngine = {
    connect: () => ({
      previewDecision: async () => ({ action: 4n, dataFresh: true }),
    }),
  };
  const rpcPool = {
    executeWithRetry: async (fn) => await fn({}),
    executeSignedTxWithRetry: async () => { signedTxCount += 1; },
  };
  const rebalancer = new Rebalancer({}, {}, strategyEngine, {}, {}, rpcPool);
  rebalancer._syncFeesForActionPlan = async () => { feeSyncCount += 1; };

  const result = await rebalancer.processDeposit();
  assert.equal(result.success, false);
  assert.equal(result.deferred, true);
  assert.equal(feeSyncCount, 0);
  assert.equal(signedTxCount, 0);
});

test('DN range execution accepts only a fresh RANGE_AND_HEDGE decision', async () => {
  const strategyEngine = {
    connect: () => ({
      previewDecision: async () => ({
        action: 4n,
        dataFresh: true,
        decisionHash: '0x' + '22'.repeat(32),
      }),
    }),
  };
  const rpcPool = { executeWithRetry: async (fn) => await fn({}) };
  const rebalancer = new Rebalancer({}, {}, strategyEngine, {}, {}, rpcPool);
  const decision = await rebalancer._readRangeDecision();
  assert.equal(Number(decision.action), 4);
  assert.equal(decision.decisionHash, '0x' + '22'.repeat(32));
});

test('DN deposit plan errors E72 and E73 trigger refresh and recompute', () => {
  const rebalancer = new Rebalancer({}, {}, {}, {}, {}, {});
  assert.equal(rebalancer._shouldRefreshForPlanError(new Error('execution reverted: E72')), true);
  assert.equal(rebalancer._shouldRefreshForPlanError(new Error('execution reverted: E73')), true);
});

test('router fill errors trigger one action-coupled refresh and plan recompute', () => {
  const rebalancer = new Rebalancer({}, {}, {}, {}, {}, {});
  assert.equal(rebalancer._shouldRefreshForPlanError(new Error('Too little received')), true);
  assert.equal(rebalancer._shouldRefreshForPlanError(new Error('execution reverted: PartialFill()')), true);
  assert.equal(rebalancer._shouldRefreshForPlanError(new Error('execution reverted: Use atomic')), true);
  assert.equal(rebalancer._shouldRefreshForPlanError(new Error('execution reverted: E91')), true);
  assert.equal(rebalancer._shouldRefreshForPlanError(new Error('SwapChunkAboveCap()')), true);
  const contractsSource = fsSync.readFileSync(path.join(__dirname, '../src/utils/contracts.js'), 'utf8');
  assert.match(contractsSource, /error SwapChunkAboveCap\(\)/);
});

test('emergency transaction preparation retries a forged EVM revert on the next RPC', async () => {
  const pool=Object.create(RPCPool.prototype);
  const bad={},good={};let index=0;
  pool.providers=[{provider:bad,chainVerified:true},{provider:good,chainVerified:true}];
  pool.getProvider=()=>pool.providers[index].provider;
  pool.markUnhealthy=()=>{index=1;};
  pool.withTimeout=async fn=>fn();
  const prepare=async provider=>{if(provider===bad)throw Object.assign(Error('execution reverted'),{code:'CALL_EXCEPTION',action:'estimateGas',data:'0x12345678'});return 'prepared';};
  assert.equal(await pool.executeWithRetry(prepare,2,100,true),'prepared');
  index=0;
  await assert.rejects(pool.executeWithRetry(prepare,2,100),/execution reverted/);
});

test('HF topology binds reciprocal contracts to the configured deployment', async () => {
  const source=fsSync.readFileSync(path.join(__dirname,'../src/keeper.js'),'utf8');
  const start=source.indexOf('async function assertHfRepairTopology(');
  const code=source.slice(start,source.indexOf('/**',start));
  const addr=n=>`0x${String(n).padStart(40,'0')}`;
  let wrong=false;
  const mockEthers={...ethers,Contract:class {
    constructor(target){this.target=target;}
    async hedgeManager(){return wrong?addr(99):addr(1);}
    async rangeManager(){return addr(3);}
    async vault(){return addr(2);}
  }};
  const check=new Function('ethers','process',`${code};return assertHfRepairTopology;`)(mockEthers,{env:{AAVE_HEDGE_MANAGER_ADDRESS:addr(1),VAULT_ADDRESS:addr(2),RANGEMANAGER_ADDRESS:addr(3)}});
  const provider={getCode:async()=> '0x6001'};
  const hm={connect(){return this;},pool:async()=>addr(4),hfRepairTriggerBps:async()=>14000n,vault:async()=>addr(2),rangeManager:async()=>addr(3)};
  const rpc={executeSnapshotConsensusRead:async fn=>fn(provider,123)};
  await check(rpc,hm);
  const wrongPool={...hm,vault:async()=>addr(88)};
  await assert.rejects(check(rpc,wrongPool),/non-reciprocal/);
  wrong=true;await assert.rejects(check(rpc,hm),/non-reciprocal/);
});


test('RPC error text cannot erase the journal; a corroborated mined revert can', async () => {
  const pool=Object.create(RPCPool.prototype);let cleared=0;
  pool.providers=[];
  pool._readPendingSignedTx=()=>({nonce:0,txHash:'0x1234',rawTx:'0x00',label:'fixture'});
  pool._authenticatedProviderEntries=async()=>[];
  pool._readReceiptQuorum=async()=>null;
  pool._latestSignerNonce=async()=>0;
  pool._clearPersistedSignedTx=()=>{cleared++;};
  pool._broadcastSignedTransaction=async()=>{throw Error('untrusted RPC: failed on-chain');};
  await assert.rejects(pool._reconcilePendingSignedTxLocked(),/failed on-chain/);
  assert.equal(cleared,0);
  let reads=0;
  pool._readReceiptQuorum=async()=>++reads===1?null:{status:0};
  pool._broadcastSignedTransaction=RPCPool.prototype._broadcastSignedTransaction;
  const result=await pool._reconcilePendingSignedTxLocked();
  assert.equal(result.status,'failed');assert.equal(cleared,1);
});

test('missing public endpoints cannot consume critical RPC capacity', async () => {
  const rpc = Object.assign(Object.create(RPCPool.prototype), {
    publicProviders: [],
    executeWithRetry() { assert.fail('Unexpected critical RPC access'); },
  });
  await assert.rejects(rpc.executePublicRead(() => 1), /Public RPC tier unavailable/);
});

test('keeper requires separate public and operational endpoints before startup', () => {
  const names = ['RPC_URL', 'RPC_BACKUP_1', 'RPC_BACKUP_2'];
  const keys = [...names, ...names.map(name => name + '_PUBLIC')];
  const saved = new Map(keys.map(key => [key, process.env[key]]));
  try {
    names.forEach((name, i) => { process.env[name] = 'https://service' + i + '.example.org'; });
    names.forEach((name, i) => { process.env[name + '_PUBLIC'] = 'https://public' + i + '.example.org'; });
    delete process.env.RPC_BACKUP_2_PUBLIC;
    assert.throws(() => new RPCPool(), /Three public RPC endpoints/);
    process.env.RPC_BACKUP_2_PUBLIC = process.env.RPC_URL + '/';
    assert.throws(() => new RPCPool(), /different endpoints/);
    process.env.RPC_BACKUP_2_PUBLIC = process.env.RPC_URL_PUBLIC + '/rpc';
    assert.throws(() => new RPCPool(), /distinct hosts/);
  } finally {
    for (const [key, value] of saved) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

'use strict';

// Exercises the real keeper planner with the USDC/USDT0 6/6 layout. Chain
// metadata is simulated here; native contract execution has separate receipts.
const test = require('node:test');
const assert = require('node:assert/strict');
const { Rebalancer } = require('../src/rebalancer');
const { assertKeeperTopology } = require('../src/utils/contracts');
const address = n => `0x${n.toString(16).padStart(40, '0')}`;
const connectable = values => ({ connect() { return this; }, ...values });

function environment(t, extra = {}) {
  const values = { STRATEGY_PROFILE: 'STABLE', TOKEN0_ADDRESS: address(4), TOKEN1_ADDRESS: address(5), ...extra };
  const old = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(old)) value === undefined ? delete process.env[key] : process.env[key] = value; });
}

for (const zeroForOne of [true, false]) {
  test(`STABLE keeper plans ${zeroForOne ? 'USDC to USDT0' : 'USDT0 to USDC'} using both six-decimal assets and real USD prices`, async t => {
    environment(t);
    const planner = Object.assign(Object.create(Rebalancer.prototype), {
      rpcPool: { executeWithRetry: fn => fn({}) },
      rangeManager: connectable({ initMultiSwapTvl: async () => 50n,
        config: async () => ({ token0Decimals: 6, token1Decimals: 6, maxSlippageBps: 50 }) }),
    });
    const plan = await planner._buildPlan(zeroForOne, 100_000_000n,
      { price0: 100_000_000n, price1: 99_800_000n }, true);
    assert.deepEqual(plan.swapAmounts, [50_000_000n, 50_000_000n]);
    assert.equal(plan.chunkCount, 2n);
    assert.equal(plan.amountUsd8, zeroForOne ? 10_000_000_000n : 9_980_000_000n);
    assert.deepEqual(plan.minOuts, Array(2).fill(zeroForOne ? 49_849_699n : 49_650_500n));
    assert.equal(plan.tokenIn, address(zeroForOne ? 4 : 5));
    assert.equal(plan.tokenOut, address(zeroForOne ? 5 : 4));
  });
}

test('STABLE progressive keeper cap uses USDT0 price and six decimals without spending more than the remaining USD budget', () => {
  const planner = Object.create(Rebalancer.prototype);
  assert.equal(planner._progressiveAmountCap({
    plan: { zeroForOne: false }, priceCache: { price0: 100_000_000n, price1: 99_800_000n },
    cfg: { token0Decimals: 6, token1Decimals: 6 }, capUsd: 50n,
    budgetUsd8: 4_000_000_000n, cycleBudgetUsd8: 3_000_000_000n,
    reverseBudgetUsd8: 9_000_000_000n, initialZeroForOne: false,
  }), 30_060_120n);
});

test('STABLE keeper accepts only the matching native profile and follows the common non-DN topology', async t => {
  environment(t, { RANGEMANAGER_ADDRESS: address(1), VAULT_ADDRESS: address(2), RANGE_STRATEGY_ENGINE_ADDRESS: address(3) });
  let profile = 2;
  const values = { rangeManager: address(1), vault: address(2), strategyEngine: address(3),
    token0: address(4), token1: address(5), pool: address(8), getAddress: address(7), decisionMode: 1, strategyVersion: 2 };
  const contracts = Object.fromEntries(['rangeManager', 'vault', 'strategyEngine', 'secureBotModule'].map(key => [key,
    connectable(Object.fromEntries(Object.entries(values).map(([name, value]) => [name, async () => value])))]));
  contracts.strategyEngine.profile = async () => profile;
  const rpc = { executeConsensusRead: fn => fn({ getCode: async () => '0x6000' }) };
  await assert.doesNotReject(assertKeeperTopology(rpc, contracts));
  for (profile of [0, 1]) await assert.rejects(assertKeeperTopology(rpc, contracts), /engine profile does not match/);
});

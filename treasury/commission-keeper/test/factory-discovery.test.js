// SPDX-License-Identifier: MIT
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { ethers } = require('ethers');
const { discoverTreasuryConversions, PAGE_SIZE, TREASURY_DISCOVERY_ABI,
  REGISTRY_DISCOVERY_ABI, VAULT_DISCOVERY_ABI } = require('../src/treasury-discovery');
const { prepareFeeConversion, REVENUE_CONVERSION_ABI } = require('../src/revenue-maintenance');
const A = n => ethers.getAddress(ethers.zeroPadValue(ethers.toBeHex(n), 20));

// ABI-encoded chain fixture; no external RPC, configured operator key or DB.
function chain() {
  const treasury = A(1), stable = A(2), registry = A(3);
  const state = { pools: [], calls: [], bindings: new Map(), assets: new Set(), countOverride: null };
  const interfaces = new Map([
    [treasury, new ethers.Interface(TREASURY_DISCOVERY_ABI)],
    [registry, new ethers.Interface(REGISTRY_DISCOVERY_ABI)],
  ]);
  function addPool(profile, n, { active = true, destination = treasury, token = A(1000 + n) } = {}) {
    const vault = A(100 + n);
    const row = [vault, A(2000 + n), A(3000 + n), token, stable,
      ethers.encodeBytes32String('UNISWAP_V3'), ethers.encodeBytes32String(profile), 1, 50, 50, active];
    state.pools.push(row);
    state.bindings.set(vault, { destination, registry, sealed: true, source: vault, sourceSealed: true });
    state.assets.add(token); interfaces.set(vault, new ethers.Interface(VAULT_DISCOVERY_ABI));
    return { vault, token, row, binding: state.bindings.get(vault) };
  }
  const provider = {
    getBlock: async () => ({ number: 100, hash: ethers.id('canonical discovery block') }),
    call: async tx => {
      state.calls.push(tx); assert.equal(Number(tx.blockTag), 100);
      const iface = interfaces.get(tx.to); assert.ok(iface, 'Only the configured Treasury, its Registry and received vaults');
      const fn = iface.parseTransaction(tx), args = fn.args;
      let value;
      if (tx.to === treasury) {
        if (fn.name === 'governancePolicy') value = [A(4), A(5), registry];
        if (fn.name === 'usdc') value = stable;
        if (fn.name === 'sourceOf') value = state.bindings.get(args[0])?.source || ethers.ZeroAddress;
        if (fn.name === 'revenueSourceSealed') value = state.bindings.get(args[0])?.sourceSealed || false;
        if (fn.name === 'assetSealed') value = state.assets.has(args[0]);
      } else if (tx.to === registry) {
        if (fn.name === 'vaultCount') value = state.countOverride ?? state.pools.length;
        if (fn.name === 'getVaults') value = state.pools.slice(Number(args[0]), Number(args[0] + args[1]));
      } else {
        const binding = state.bindings.get(tx.to);
        if (binding.broken) throw Error('Source RPC read unavailable');
        value = { treasuryAddress: binding.destination, governanceRegistry: binding.registry,
          installationSealed: binding.sealed }[fn.name];
      }
      assert.notEqual(value, undefined, fn.name);
      return iface.encodeFunctionResult(fn.name, iface.getFunction(fn.name).outputs.length > 1 ? value : [value]);
    },
  };
  return { treasury, stable, registry, state, provider, addPool };
}

for (const profile of ['EXPOSED', 'DN', 'STABLE']) {
  test(`new ${profile} pool commissions are discovered after an empty previous cycle`, async () => {
    const f = chain();
    assert.deepEqual((await discoverTreasuryConversions(f.treasury, f.provider)).conversions, []);
    const p = f.addPool(profile, 1);
    const next = await discoverTreasuryConversions(f.treasury, f.provider);
    assert.deepEqual(next.conversions, [{ source: p.vault, token: p.token }, { source: f.treasury, token: p.token }]);
    assert.equal(next.nextOffset, 0); assert.equal(next.skipped, 0);
    assert.ok(next.conversions.every(item => item.token !== f.stable));
  });
}

test('bounded registry pages rotate through all pools and include later appended entries', async () => {
  const f = chain();
  for (let n = 0; n < PAGE_SIZE + 1; n++) f.addPool('EXPOSED', n);
  const first = await discoverTreasuryConversions(f.treasury, f.provider);
  assert.equal(first.nextOffset, PAGE_SIZE); assert.equal(first.conversions.length, PAGE_SIZE * 2);
  const last = f.addPool('STABLE', PAGE_SIZE + 1);
  const second = await discoverTreasuryConversions(f.treasury, f.provider, first.nextOffset);
  assert.equal(second.nextOffset, 0); assert.equal(second.conversions.length, 4);
  assert.ok(second.conversions.some(item => item.source === last.vault));
});

test('other-chain-Treasury bindings, unsealed sources and inconsistent Registry entries are ignored', async () => {
  for (const mutate of [
    p => { p.binding.destination = A(999); }, p => { p.binding.registry = A(999); },
    p => { p.binding.sealed = false; }, p => { p.binding.source = A(999); },
    p => { p.binding.sourceSealed = false; }, p => { p.binding.broken = true; },
  ]) {
    const f = chain(), p = f.addPool('DN', 1); mutate(p);
    const r = await discoverTreasuryConversions(f.treasury, f.provider);
    assert.deepEqual(r.conversions, []); assert.equal(r.skipped, 1);
  }
});

test('retired pool revenues remain convertible, direct-token duplicates merge and unknown routes are skipped', async () => {
  const f = chain(), a = f.addPool('EXPOSED', 1, { active: false });
  const b = f.addPool('STABLE', 2, { token: a.token });
  const c = f.addPool('DN', 3); f.state.assets.delete(c.token);
  const r = await discoverTreasuryConversions(f.treasury, f.provider);
  assert.deepEqual(new Set(r.conversions.map(x => x.source)), new Set([a.vault, b.vault, f.treasury]));
  assert.equal(r.conversions.length, 3); assert.equal(r.skipped, 1);
});

test('incomplete pages and unsafe cursors never become conversion candidates', async () => {
  const f = chain(); f.addPool('EXPOSED', 1); f.state.countOverride = 2;
  await assert.rejects(discoverTreasuryConversions(f.treasury, f.provider), /Incomplete/);
  await assert.rejects(discoverTreasuryConversions(f.treasury, f.provider, -1), /cursor/);
});

function conversionCycle(f, sourceTranches = new Map()) {
  const source = fs.readFileSync(path.join(__dirname, '../src/keeper.js'), 'utf8');
  const body = source.slice(source.indexOf('async function processTreasury('), source.indexOf('// ===== One polling pass'));
  const iface = new ethers.Interface(REVENUE_CONVERSION_ABI), sends = [], consumed = new Set();
  class Treasury {
    constructor(address) { this.target = address; }
    async usdc() { return f.stable; }
    async previewSourceFeeConversion(source, token) {
      const amount = sourceTranches.get(source) ?? 100n;
      return [consumed.has(`${source}:${token}`) ? 0n : amount, 50_000_000n, 0n];
    }
    convertSourceFeeChunk = { populateTransaction: async (source, token, amount) => ({ to: f.treasury,
      data: iface.encodeFunctionData('convertSourceFeeChunk', [source, token, amount]) }) };
  }
  const provider = { ...f.provider, estimateGas: async () => 100n };
  class RpcPool {
    async verifyChains() {}
    async execute(fn) { return fn(provider); }
    async sendSigned(_wallet, prepare) {
      const { request } = await prepare(provider); sends.push(request);
      const tx = iface.parseTransaction(request); consumed.add(`${tx.args[0]}:${tx.args[1]}`);
      return { status: 1, logs: [] };
    }
  }
  const processTreasury = vm.runInNewContext(body + ';processTreasury;', {
    ethers: { ...ethers, Contract: Treasury, Wallet: class { address = A(9999); } },
    RpcPool, TREASURY_ABI: [], prepareFeeConversion, prepareNativeWrap: async () => null,
    authenticateTreasuryUsdc: require('../src/keeper').authenticateTreasuryUsdc,
    discoverTreasuryConversions, sourceDiscoveryOffsets: new WeakMap(),
    readConversionBounty: async () => ({ enabled: false, amount: 0n, cap: 0n }),
    decodeConversionBounty: () => 0n, safeErrorMessage: e => e.message, console: { log() {} },
  });
  const entry = { address: f.treasury, usdc: f.stable, tokens: [], conversions: [] };
  return { entry, sends, iface, run: () => processTreasury(entry, {
    privateKey: 'unused local fixture', enableUnpaidFeeConversions: true, conversionMaxGas: 300_000n,
  }) };
}

for (const profile of ['EXPOSED', 'DN', 'STABLE']) test(`public conversion cycle handles a newly added ${profile} source without editing its empty token list`, async () => {
  const f = chain(), c = conversionCycle(f);
  await c.run(); assert.equal(c.sends.length, 0);
  const p = f.addPool(profile, 1);
  const result = await c.run();
  assert.equal(result.conversionsCompleted, 2); assert.equal(c.sends.length, 2);
  for (const tx of c.sends) {
    assert.equal(tx.to, f.treasury);
    const parsed = c.iface.parseTransaction(tx);
    assert.equal(parsed.name, 'convertSourceFeeChunk'); assert.equal(parsed.args[1], p.token);
  }
  assert.deepEqual(c.entry.tokens, []); assert.deepEqual(c.entry.conversions, []);
  await c.run(); assert.equal(c.sends.length, 2, 'completed conversions do not repeat');
  assert.equal(result.bounty, 0n, 'empty bounty budgets do not block voluntary maintenance');
});

test('a shared fee token uses the independent preview for each pool and the Treasury', async () => {
  const f = chain();
  const first = f.addPool('EXPOSED', 1);
  const second = f.addPool('STABLE', 2, { token: first.token });
  const tranches = new Map([[first.vault, 35n], [second.vault, 80n], [f.treasury, 60n]]);
  const cycle = conversionCycle(f, tranches);
  assert.equal((await cycle.run()).conversionsCompleted, 3);
  const converted = new Map(cycle.sends.map(request => {
    const [source, token, amount] = cycle.iface.parseTransaction(request).args;
    assert.equal(token, first.token);
    return [source, amount];
  }));
  assert.deepEqual(converted, tranches);
  await cycle.run();
  assert.equal(cycle.sends.length, 3);
});

test('separate SwapTreasury can opt out without any pool Registry read or transaction', async () => {
  const f = chain(), c = conversionCycle(f);
  c.entry.discoverSources = false; f.addPool('EXPOSED', 1);
  await c.run(); assert.equal(f.state.calls.length, 0); assert.equal(c.sends.length, 0);
});

test('one unavailable source does not starve the other new pool', async () => {
  const f = chain(), broken = f.addPool('DN', 1), good = f.addPool('STABLE', 2);
  broken.binding.broken = true;
  const result = await discoverTreasuryConversions(f.treasury, f.provider);
  assert.equal(result.skipped, 1);
  assert.ok(result.conversions.some(item => item.source === good.vault));
  assert.ok(!result.conversions.some(item => item.source === broken.vault));
});

'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
const { PublicArchiveProvider, readRpcSettings } = require('./public-rpc');
function fixture(t, { chain = '0xa4b1', maxRequests = 10, failFirst = false } = {}) {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'lh-public-rpc-'));
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    const calls = [];
    const provider = new PublicArchiveProvider({ urls: ['https://free.example', 'https://fallback.example/private-token'],
        maxRequests, confirmations: 20, cacheDirectory: path.join(root, 'cache') }, 42161, { fetchImpl: async (url, req) => {
        const query = JSON.parse(req.body); calls.push({ url, query });
        if (failFirst && url.includes('free.')) throw Error('Do not print https://free.example/secret');
        return { ok: true, text: async () => JSON.stringify(query.map(p => ({ id: p.id, jsonrpc: '2.0',
            result: p.method === 'eth_chainId' ? chain : p.method === 'eth_blockNumber' ? '0x100' : '0x1234' }))) };
    } });
    t.after(() => provider.destroy());
    return { root, provider, calls };
}
test('confirmed head is pinned once and immutable archive calls are cached without URLs', async t => {
    const f = fixture(t);
    assert.equal(await f.provider.getBlockNumber(), 236);
    assert.equal(await f.provider.getCode('0x' + '1'.repeat(40), 100), '0x1234');
    assert.equal(await f.provider.getCode('0x' + '1'.repeat(40), 100), '0x1234');
    assert.equal(f.provider.stats().cacheHits, 1);
    assert.equal(f.calls.length, 2);
    for (const file of fs.readdirSync(path.join(f.root, 'cache'))) {
        assert.doesNotMatch(fs.readFileSync(path.join(f.root, 'cache', file), 'utf8'), /https|private-token/);
    }
});
test('write, signing, impersonation and node-control methods never reach a provider', async t => {
    const f = fixture(t);
    for (const m of ['eth_sendRawTransaction', 'eth_sendTransaction', 'personal_sign', 'eth_sign', 'anvil_setBalance', 'evm_mine']) {
        await assert.rejects(f.provider.send(m, []), /read methods only/);
    }
    assert.equal(f.calls.length, 0);
});
test('fallback is used only after the first archive provider fails; errors remain credential free', async t => {
    const f = fixture(t, { failFirst: true });
    assert.equal(await f.provider.request('eth_getCode', ['0x' + '1'.repeat(40), '0x64']), '0x1234');
    assert.match(f.calls[0].url, /free/);
    assert.match(f.calls[1].url, /fallback/);
    assert.doesNotMatch(JSON.stringify(f.provider.stats()), /private-token/);
});
test('wrong-chain responses fail closed rather than falling back and accepting mixed chain history', async t => {
    const f = fixture(t, { chain: '0x1' });
    await assert.rejects(f.provider.request('eth_getCode', ['0x' + '1'.repeat(40), '0x64']), /chain mismatch/);
    assert.equal(f.calls.length, 1);
});
test('request budget applies to actual attempted batches including fallback; cached reads remain free', async t => {
    const f = fixture(t, { maxRequests: 4 });
    await f.provider.request('eth_getCode', ['0x' + '1'.repeat(40), '0x64']);
    await f.provider.request('eth_getCode', ['0x' + '1'.repeat(40), '0x64']);
    await assert.rejects(f.provider.request('eth_getCode', ['0x' + '2'.repeat(40), '0x64']), /budget exhausted/);
    assert.equal(f.calls.length, 2);
});
test('corrupt cache is rejected, never silently trusted', async t => {
    const f = fixture(t);
    await f.provider.request('eth_getCode', ['0x' + '1'.repeat(40), '0x64']);
    f.provider.memory.clear();
    const dir = path.join(f.root, 'cache'), file = path.join(dir, fs.readdirSync(dir)[0]);
    const entry = JSON.parse(fs.readFileSync(file)); entry.result = '0xfeed'; fs.writeFileSync(file, JSON.stringify(entry));
    await assert.rejects(f.provider.request('eth_getCode', ['0x' + '1'.repeat(40), '0x64']), /integrity mismatch/);
});
test('operator file validates URLs, budgets, duplicates and has no implicit company endpoints', t => {
    const f = fixture(t), file = path.join(f.root, 'rpc.json');
    for (const bad of [{ urls: ['http://example.com'] }, { urls: ['https://u:p@example.com'] },
        { urls: ['https://example.com'], maxRequests: 0 }, { urls: [] },
        { urls: ['https://a', 'https://a'] }, { urls: ['https://a'], privateKey: 'secret' },
        { urls: ['https://a'], timeoutMs: 999 }, { urls: ['https://a'], timeoutMs: 60001 }]) {
        fs.writeFileSync(file, JSON.stringify(bad)); assert.throws(() => readRpcSettings(file));
    }
    fs.writeFileSync(file, JSON.stringify({ urls: ['https://arb1.arbitrum.io/rpc'], cacheDirectory: 'cache' }));
    assert.equal(readRpcSettings(file).cacheDirectory, path.join(f.root, 'cache'));
});

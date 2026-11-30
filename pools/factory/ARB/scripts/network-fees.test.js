'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const { ethers } = require('../contract_commands');
const { quotePublication, verifyPublication, adapter, OP_ABI, ARB_ABI, envelopeSize } = require('./network-fees');
const input = { chainId: 8453, blockNumber: 100, from: ethers.getAddress('0x' + '11'.repeat(20)), to: ethers.getAddress('0x' + '22'.repeat(20)), data: '0x1234', gasUsed: 100000 };
test('Base costs quote a complete unsigned envelope and operator gas at the same block, exactly once', async () => {
    const calls = [];
    const row = await quotePublication({ ...input, request: async (method, args) => {
        calls.push([method, args]); assert.equal(args[1], '0x64');
        const name = OP_ABI.getFunction(args[0].data.slice(0, 10)).name;
        return OP_ABI.encodeFunctionResult(name, [name === 'getL1FeeUpperBound' ? 1000 : 200]);
    } });
    assert.equal(row.wei, '1200'); assert.equal(row.operatorWei, '200'); assert.equal(calls.length, 2);
    assert(row.unsignedSize > ethers.dataLength(input.data)); assert.equal(row.unsignedSize, envelopeSize(input));
    assert.deepEqual(verifyPublication(row, input), row);
    for (const change of [r => { r.wei = '1'; }, r => { r.calls[0].transaction.data = '0x'; }, r => { r.calls.pop(); }]) {
        const bad = structuredClone(row); change(bad); assert.throws(() => verifyPublication(bad, input));
    }
    assert.throws(() => verifyPublication(row, { ...input, gasUsed: 90000 }));
});
test('Ethereum execution needs no extra publication fee; unsupported networks cannot silently use zero', async () => {
    const row = await quotePublication({ ...input, chainId: 1, request: () => assert.fail('No separate Ethereum fee call') });
    assert.equal(row.wei, '0'); verifyPublication(row, { ...input, chainId: 1 });
    assert.throws(() => adapter(123456), /unreceived/);
    await assert.rejects(quotePublication({ ...input, chainId: 123456 }), /unreceived/);
});
test('Arbitrum preserves the native NodeInterface quote and fails closed on malformed or zero results', async () => {
    const options = { ...input, chainId: 42161, request: async () => ARB_ABI.encodeFunctionResult('gasEstimateL1Component', [10, 20, 30]) };
    const row = await quotePublication(options); assert.equal(row.wei, '200'); assert.equal(row.calls.length, 1); verifyPublication(row, options);
    await assert.rejects(quotePublication({ ...options, request: async () => '0x' }));
    await assert.rejects(quotePublication({ ...options, request: async () => ARB_ABI.encodeFunctionResult('gasEstimateL1Component', [0, 20, 30]) }));
});

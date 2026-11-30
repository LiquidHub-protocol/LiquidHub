'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const { ethers } = require('../../contract_commands');
const { collect, ABI, assertionHash } = require('../prepare-nitro-finality.cjs');
const { executionRlp } = require('../prepare-ethereum-finality.cjs');
const fixture = require('../../test/fixtures/base-anchor-live.json');
function setup() {
    const fields = ethers.decodeRlp(fixture.executionHeader), keys = ['parentHash', 'sha3Uncles', 'miner', 'stateRoot', 'transactionsRoot', 'receiptsRoot',
        'logsBloom', 'difficulty', 'number', 'gasLimit', 'gasUsed', 'timestamp', 'extraData', 'mixHash', 'nonce', 'baseFeePerGas', 'withdrawalsRoot',
        'blobGasUsed', 'excessBlobGas', 'parentBeaconBlockRoot', 'requestsHash'];
    const header = Object.fromEntries(fields.map((v, i) => [keys[i], v]));
    for (const k of ['difficulty', 'baseFeePerGas', 'blobGasUsed', 'excessBlobGas']) if (header[k] === '0x') header[k] = '0x0';
    header.hash = ethers.keccak256(executionRlp(header));
    const anchor = '0x00000000000000000000000000000000000000A1', parent = ethers.id('parent'), accumulator = ethers.id('accumulator');
    const state = { hashes: [header.hash, ethers.id('send root')], positions: ['9', '3'], machineStatus: 1, historyRoot: ethers.id('history') };
    const assertion = assertionHash(parent, state, accumulator), creation = 90, block = { number: 100, hash: ethers.id('Ethereum finalized block'), timestamp: Number(BigInt(header.timestamp)) + 60 };
    const after = [[state.hashes, state.positions], 1, state.historyRoot];
    const before = [[ethers.id('prevprev'), ethers.id('seq'), [ethers.id('wasm'), 1, anchor, 10, 20]], after, after];
    const encoded = ABI.encodeEventLog(ABI.getEvent('AssertionCreated'), [assertion, parent, before, accumulator, 1, ethers.id('wasm'), 1, anchor, 10]);
    const log = { ...encoded, address: anchor, blockHash: ethers.id('creation'), blockNumber: creation, removed: false };
    const calls = [];
    const l1 = { getNetwork: async () => ({ chainId: 1n }), getBlock: async n => n === creation ? { number: creation, hash: log.blockHash } : block,
        getCode: async (_a, n) => { assert.equal(n, 100); return '0x6000'; }, getLogs: async query => { calls.push(query); return [log]; } };
    const l2 = { getNetwork: async () => ({ chainId: 42161n }), send: async (method, params) => { assert.equal(method, 'eth_getBlockByHash'); assert.equal(params[0], header.hash); return header; } };
    const rollup = { chainId: async () => 42161n, latestConfirmed: async tag => { assert.equal(tag.blockTag, 100); return assertion; }, getAssertionCreationBlockForLogLookup: async () => 90n };
    return { l1, l2, anchor, chainId: 42161, network: ethers.id('Arbitrum One'), contract: () => rollup, rollup, calls, header, log, block, state };
}
test('Nitro collector builds the exact public command from one confirmed BoLD event and pinned finalized L1 state', async () => {
    const input = setup(), result = await collect(input);
    assert.equal(result.afterState.machineStatus, 1); assert.equal(result.blockHash, input.header.hash);
    assert.deepEqual(input.calls.map(q => [q.fromBlock, q.toBlock]), [[90, 90]]);
    assert.equal(result.jobPacket.jobs[0].command, 'finality/observe-nitro');
    assert.equal(result.jobPacket.jobs[0].args.length, 5); assert(!JSON.stringify(result).includes('http'));
});
test('Nitro rejects wrong chain, pending assertion, missing code, invalid lookup and incomplete headers', async () => {
    for (const mutate of [i => { i.chainId = 8453; }, i => { i.rollup.latestConfirmed = async () => ethers.ZeroHash; },
        i => { i.l1.getCode = async () => '0x'; }, i => { i.rollup.getAssertionCreationBlockForLogLookup = async () => 101; },
        i => { i.l2.send = async () => null; }, i => { i.header.stateRoot = ethers.id('forged root'); }]) {
        const input = setup(); mutate(input); await assert.rejects(collect(input));
    }
});
test('Nitro rejects duplicate, removed, unrelated and forged-preimage assertion events', async () => {
    for (const mutate of [i => { i.l1.getLogs = async () => [i.log, i.log]; }, i => { i.log.removed = true; },
        i => { i.log.address = ethers.ZeroAddress; }, i => { i.log.topics[2] = ethers.id('wrong parent'); },
        i => { i.l1.getBlock = async n => n === 90 ? { hash: ethers.id('reorg') } : i.block; }]) {
        const input = setup(); mutate(input); await assert.rejects(collect(input));
    }
});
test('Nitro refuses a changed finalized block or changed assertion while producing the packet', async () => {
    let input = setup(); input.l1.getBlock = async n => n === 'finalized' ? input.block : n === 90 ? { hash: input.log.blockHash } : { ...input.block, hash: ethers.id('changed') };
    await assert.rejects(collect(input), /changed during collection/);
    input = setup(); let n = 0; input.rollup.latestConfirmed = async () => ++n === 1 ? assertionHash(ethers.id('parent'), input.state, ethers.id('accumulator')) : ethers.ZeroHash;
    await assert.rejects(collect(input), /changed during collection/);
});

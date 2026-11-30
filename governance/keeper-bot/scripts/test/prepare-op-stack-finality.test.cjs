'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { ethers } = require('../../contract_commands');
const { collect, outputRoot } = require('../prepare-op-stack-finality.cjs');
const fixture = JSON.parse(fs.readFileSync(path.join(__dirname, '../../test/fixtures/base-anchor-live.json'), 'utf8'));
const encoded = ethers.decodeRlp(fixture.executionHeader);
function setup({ chain = 8453, fallback = false, valid = true, badClaim = false } = {}) {
  const calls = [];
  const header = {
    parentHash: encoded[0], sha3Uncles: encoded[1], miner: encoded[2], stateRoot: encoded[3], transactionsRoot: encoded[4], receiptsRoot: encoded[5], logsBloom: encoded[6],
    difficulty: encoded[7] === '0x' ? '0x0' : encoded[7], number: encoded[8], gasLimit: encoded[9], gasUsed: encoded[10], timestamp: encoded[11], extraData: encoded[12], mixHash: encoded[13], nonce: encoded[14], baseFeePerGas: encoded[15], withdrawalsRoot: encoded[16], blobGasUsed: encoded[17], excessBlobGas: encoded[18], parentBeaconBlockRoot: encoded[19], requestsHash: encoded[20], hash: fixture.blockHash
  };
  for (const key of ['difficulty', 'baseFeePerGas', 'blobGasUsed', 'excessBlobGas']) if (header[key] === '0x') header[key] = '0x0';
  const l1 = { getNetwork: async () => ({ chainId: 1n }), getBlock: async () => ({ number: fixture.l1Block, hash: ethers.id('finalized Ethereum') }), getCode: async () => '0x6000' };
  const l2 = { getNetwork: async () => ({ chainId: BigInt(chain) }), send: async (method, params) => { calls.push(method); if (method === 'eth_getBlockByNumber') return header; assert.equal(params[0], '0x4200000000000000000000000000000000000016'); return { storageHash: fixture.messagePasserRoot }; } };
  const contract = address => address.toLowerCase() === '0x49048044d57e1c92a77f79988d21fa8faf74e97e' ? { anchorStateRegistry: async tag => { assert.equal(tag.blockTag, fixture.l1Block); return fixture.anchor; } } : {
    anchorGame: async () => '0x00000000000000000000000000000000000000f0', isGameClaimValid: async () => valid,
    getAnchorRoot: async () => [badClaim ? ethers.ZeroHash : fixture.outputRoot, BigInt(fixture.l2Block)]
  };
  return { l1, l2, portal: '0x49048044D57e1C92A77f79988d21Fa8fAF74E97e', chainId: 8453, network: fixture.network, contract, calls, header };
}
test('reconstructs the real Base header and avoids archival proof calls when the root matches', async () => {
  const input = setup(); const result = await collect(input);
  assert.equal(result.outputRoot, fixture.outputRoot); assert.equal(result.blockHash, fixture.blockHash); assert.equal(result.executionHeader, fixture.executionHeader);
  assert.deepEqual(input.calls, ['eth_getBlockByNumber']); assert.equal(result.method, 'header-withdrawals-root');
  assert(!JSON.stringify(result).includes('http')); assert.equal(result.source.kind, 1);
});
test('rejects the wrong RPC network or an invalid anchor game', async () => {
  await assert.rejects(collect(setup({ chain: 10 })), /chain mismatch/);
  await assert.rejects(collect(setup({ valid: false })), /valid finalized claim/);
});
test('a fake claim cannot be accepted by supplying matching client metadata', async () => {
  await assert.rejects(collect(setup({ badClaim: true })), /does not match/);
});
test('uses a proof fallback for a genuine pre-Isthmus header, still checking its output root', async () => {
  const input = setup(); input.header.withdrawalsRoot = ethers.id('legacy empty withdrawals');
  const { executionRlp } = require('../prepare-ethereum-finality.cjs'); input.header.hash = ethers.keccak256(executionRlp(input.header));
  const claim = outputRoot(input.header.stateRoot, fixture.messagePasserRoot, input.header.hash);
  const baseContract = input.contract;
  input.contract = address => { const c = baseContract(address); if (c.getAnchorRoot) c.getAnchorRoot = async () => [claim, BigInt(fixture.l2Block)]; return c; };
  const result = await collect(input); assert.equal(result.method, 'eth_getProof'); assert.deepEqual(input.calls, ['eth_getBlockByNumber', 'eth_getProof']);
});

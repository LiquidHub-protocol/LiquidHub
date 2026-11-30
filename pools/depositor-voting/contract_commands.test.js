'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { parse, command, PARAMS } = require('./contract_commands');
const pool = '0x1111111111111111111111111111111111111111';
const content = `0x${'12'.repeat(32)}`;
test('typed parameter IDs and uint32 protect the execution boundary', () => {
  assert.equal(PARAMS.operationalHfBufferBps, 4);
  assert.deepEqual(command({ action: 'propose', pool, parameter: 'minEdgeBps', value: '350', 'content-hash': content }),
    { signature: 'propose(address,uint8,uint32,bytes32)', args: [pool, '0', '350', content] });
  assert.throws(() => command({ action: 'propose', pool, parameter: '5', value: '350', 'content-hash': content }));
  assert.throws(() => command({ action: 'propose', pool, parameter: '0', value: '4294967296', 'content-hash': content }));
});
test('batch bounds, choices, valid IDs and exclusive execution modes', () => {
  assert.throws(() => command({ action: 'process-maturities', pool, batch: '257' }));
  assert.throws(() => command({ action: 'vote', id: '0', choice: 'for' }));
  assert.throws(() => command({ action: 'vote', id: '1', choice: 'yes' }));
  assert.equal(command({ action: 'vote', id: '1', choice: 'abstain' }).args[1], '2');
  assert.throws(() => parse(['--send', '--simulate']));
});
test('no arbitrary target/call action or implicit signer is supported', () => {
  assert.throws(() => command({ action: 'call', pool }));
  assert.equal(parse(['--action', 'execute', '--id', '1']).send, undefined);
});
test('per-setting waiting periods are public reads without a signer', () => {
  assert.deepEqual(command({ action: 'cooldown', pool, parameter: 'minEdgeBps' }), {
    signature: 'parameterCooldown(address,uint8)(uint64,uint64,uint64)', args: [pool, '0'], read: true,
  });
});

test('waiting proposals can be inspected and the author can prepare a withdrawal', () => {
  assert.deepEqual(command({ action: 'waiting', pool }), {
    signature: 'proposalQueue(address)(uint256[5],uint256)', args: [pool], read: true,
  });
  assert.deepEqual(command({ action: 'withdraw-queued', id: '42' }), {
    signature: 'withdrawQueued(uint256)', args: ['42'],
  });
  assert.throws(() => command({ action: 'withdraw-queued', id: '0' }));
});

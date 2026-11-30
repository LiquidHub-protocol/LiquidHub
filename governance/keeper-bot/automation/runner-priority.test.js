'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { runPriorityCycle, createSnapshotReader, readPreparation } = require('./runner');
const { maintenanceActions } = require('./engine');

test('the internal bot scans all seats at boot, after six hours or on a membership revision', async () => {
  let now = 100;
  let revision = '1';
  const full = [];
  const reader = createSnapshotReader(async scanMembers => {
    full.push(scanMembers);
    return { membershipRevision: revision,
      members: scanMembers ? [{wallet:'0x0000000000000000000000000000000000000001',founder:false,active:true}] : [] };
  }, () => now);
  assert.equal((await reader.read()).fullMemberScan, true);
  now += 1800;
  assert.equal((await reader.read()).fullMemberScan, false);
  assert.equal(reader.wallets({members:[]}).length, 1);
  revision = '2';
  assert.equal((await reader.read()).fullMemberScan, true);
  now += 6 * 3600;
  assert.equal((await reader.read()).fullMemberScan, true);
  assert.deepEqual(full,[true,false,false,true,true]);
});

test('the internal bot drops an exited wallet at the next membership revision scan', async () => {
  let revision='1';
  let active=true;
  const wallet='0x0000000000000000000000000000000000000002';
  const reader=createSnapshotReader(async scanMembers=>({membershipRevision:revision,
    members:scanMembers&&active?[{wallet,active:true,founder:false}]:[]}));
  assert.deepEqual(reader.wallets(await reader.read()),[wallet]);
  active=false;
  revision='2';
  assert.deepEqual(reader.wallets(await reader.read()),[]);
  active=true;
  revision='3';
  assert.deepEqual(reader.wallets(await reader.read()),[wallet]);
});

test('the company bot waits one minute, then drops work completed by a public keeper', async () => {
  let reads = 0;
  let executed = 0;
  let keeperFinished = false;
  const result = await runPriorityCycle({
    read: async () => { reads++; return { due: !keeperFinished }; },
    plan: snapshot => snapshot.due ? [{ command: 'finalize', args: ['1'] }] : [],
    execute: async actions => { executed += actions.length; return actions; },
    wait: async ms => { assert.equal(ms, 60_000); keeperFinished = true; },
    priorityWindowMs: 60_000,
  });
  assert.equal(reads, 1);
  assert.equal(executed, 0);
  assert.deepEqual(result.results, []);
});

test('the company bot completes J14 observation, queue and admission while the 30-minute freshness window is open', async () => {
  let stage = 0;
  let priorityWindows = 0;
  const sent = [];
  await runPriorityCycle({
    read: async () => ({ stage, members: [{ applicant: true, qualification: { stage: 2 } }] }),
    plan: snapshot => snapshot.stage === 0 ? [{ command: 'members/observe-batch', args: [['wallet']] }]
      : snapshot.stage === 1 ? [{ command: 'application/queue', args: ['1'] }]
        : snapshot.stage === 2 ? [{ command: 'application/process', args: [32] }] : [],
    execute: async actions => { for (const action of actions) { sent.push(action.command); stage++; } return actions; },
    wait: async ms => { assert.equal(ms, 60_000); priorityWindows++; },
    priorityWindowMs: 60_000,
  });
  assert.deepEqual(sent, ['members/observe-batch', 'application/queue', 'application/process']);
  assert.equal(priorityWindows, 3);
});

test('public keeper execution is immediate and a stopped bot does not send after its priority window', async () => {
  let waits = 0;
  let sends = 0;
  const options = {
    read: async () => ({}),
    plan: () => [{ command: 'finalize', args: ['1'] }],
    execute: async actions => { sends += actions.length; return actions; },
    wait: async () => { waits++; },
  };
  await runPriorityCycle(options);
  assert.equal(waits, 0);
  assert.equal(sends, 1);
  await runPriorityCycle({ ...options, priorityWindowMs: 60_000, shouldStop: () => true });
  assert.equal(waits, 1);
  assert.equal(sends, 1);
});

test('an ordinary member control does not trigger extra full-population RPC scans', async () => {
  let reads = 0;
  await runPriorityCycle({
    read: async () => { reads++; return { members: [{ applicant: false }] }; },
    plan: () => [{ command: 'members/observe-batch', args: [['member']] }],
    execute: async actions => actions,
    wait: async ms => assert.equal(ms, 60_000),
    priorityWindowMs: 60_000,
  });
  assert.equal(reads, 1);
});

for (const [operator, delay] of [['bot', 60000], ['keeper', 0]]) {
  for (const seats of [100, 1000]) {
    test(`${operator} completes the opening of a ${seats}-seat ballot in the same cycle`, async () => {
      let cursor = 0;
      let scans = 0;
      let waits = 0;
      const snapshot = { technicalReady: true, readyCount: 1,
        proposals: [{ id: 7, proposal: { queued: true, result: 0, start: 0 } }] };
      const { results } = await runPriorityCycle({
        priorityWindowMs: delay, wait: async ms => { assert.equal(ms, 60000); waits++; },
        read: async () => { scans++; return snapshot; }, plan: maintenanceActions,
        execute: async actions => actions.map(action => {
          if (!cursor) assert.equal(action.command, 'proposal/open-next');
          else assert.deepEqual(action, {command: 'electorate/process', args: ['7', 32]});
          cursor = Math.min(seats, cursor + 32);
          return { command: action.command, transactionHash: 'confirmed' };
        }),
        readPage: async id => {
          assert.equal(id, '7');
          return cursor < seats ? {snapshotId: 1n, cursor, seats} : null;
        },
      });
      assert.equal(cursor, seats);
      assert.equal(results.length, Math.ceil(seats / 32));
      assert.equal(scans, 1);
      assert.equal(waits, delay ? 1 : 0);
    });
  }
}

test('a snapshot that expired at seat 96 resumes from the new on-chain cursor', async () => {
  const stale = { seats: 100, cursor: 96, complete: false };
  let cursor = 0;
  let sends = 0;
  const snapshot = { proposals: [{id: 8, valid: true, proposal: { action: 1 }, electorate: stale}] };
  await runPriorityCycle({
    read: async () => snapshot, plan: maintenanceActions,
    execute: async actions => actions.map(action => {
      sends++;
      cursor = Math.min(cursor + 32, 100);
      return {command: action.command, transactionHash: 'confirmed'};
    }),
    readPage: async () => cursor < 100 ? { snapshotId: 2n, seats: 100, cursor } : null,
  });
  assert.equal(sends, 4);
  assert.equal(cursor, 100);
});

test('pagination stops on peer completion, an unchanged cursor, simulation or uncertain receipt', async () => {
  const start = { command: 'electorate/process', args: ['3', 32] };
  const page = { snapshotId: 4n, seats: 100, cursor: 32 };
  for (const [result, state, sends, reads] of [
    [{ transactionHash: 'confirmed' }, null, 1, 1],
    [{ transactionHash: 'confirmed' }, page, 2, 2],
    [{ simulated: true }, page, 1, 0],
    [{ code: 'GOVERNANCE_TRANSACTION_UNCERTAIN' }, page, 1, 0],
  ]) {
    let sent = 0, seen = 0;
    await runPriorityCycle({
      read: async () => ({}), plan: () => [start],
      execute: async actions => { sent += actions.length; return [{command: start.command, ...result}]; },
      readPage: async () => { seen++; return state; },
    });
    assert.equal(sent, sends);
    assert.equal(seen, reads);
  }
});

test('targeted preparation reads pin the proposal and snapshot to the same fresh block', async () => {
  const at = { blockTag: '0x25' };
  const provider = { send: async method => { assert.equal(method, 'eth_blockNumber'); return at.blockTag; } };
  const checked = (value, expected) => async (id, block) => {
    assert.equal(id, expected); assert.deepEqual(block, at); return value;
  };
  const proposal = {queued: false, start: 0n, result: 0n};
  const page = {seats: 100n, cursor: 32n, complete: false};
  const contracts = { governance: { proposal: checked(proposal, '3'), proposalSnapshots: checked(5n, '3') },
    snapshots: { snapshot: checked(page, 5n) } };
  assert.deepEqual(await readPreparation(contracts, provider, '3'), { snapshotId: 5n, seats: 100, cursor: 32 });
  page.complete = true;
  assert.equal(await readPreparation(contracts, provider, '3'), null);
  contracts.snapshots.snapshot = () => assert.fail('closed and queued ballots need no snapshot read');
  proposal.queued = true;
  assert.equal(await readPreparation(contracts, provider, '3'), null);
  proposal.queued = false; proposal.start = 100n;
  assert.equal(await readPreparation(contracts, provider, '3'), null);
});

test('a blocked native ballot resumes in the cycle that refreshes its stale capital quotes', async () => {
  const item = {id: 3, proposal: {action: 6, result: 0, start: 0}, valid: true, financialReady: false,
    electorate: {seats: 100, cursor: 100, complete: true, totalEligible: 100}};
  const member = {wallet: 'member', active: true, eligible: true,
    qualification: {checkedAt: 30000}, sources: 17, refreshBallotQuote: true};
  let reads = 0, pages = 0, refreshed = 0;
  const sent = [];
  await runPriorityCycle({
    read: async () => { reads++; return {timestamp: 30100, proposals: [{...item, financialReady: refreshed === 2}], members: reads === 1 ? [member] : []}; },
    plan: maintenanceActions,
    execute: async actions => actions.map(a => {
      sent.push(a.command);
      if (a.command === 'exposure/refresh') refreshed++;
      else if (a.command === 'electorate/process') { assert.equal(refreshed, 2); pages++; }
      return {command: a.command, transactionHash: 'confirmed'};
    }),
    readPage: async () => pages < 4 ? {snapshotId: 2n, cursor: pages * 32, seats: 100} : null,
  });
  assert.equal(reads, 2);
  assert.deepEqual(sent, ['exposure/refresh','exposure/refresh',...Array(4).fill('electorate/process')]);
});

// SPDX-License-Identifier: MIT
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { createRequire } = require('node:module');
const { ethers } = require('../contract_commands');
const { GovernanceTransactions, stateDirectory, JOURNAL_OWNER } = require('./signer-transactions');
const { executeActions } = require('./engine');

const wallet = new ethers.Wallet(ethers.keccak256(ethers.toUtf8Bytes('LiquidHub governance offline signing test only')));
const target = '0x0000000000000000000000000000000000001234';
const blockHash = ethers.id('canonical-test-block');
const request = { to: target, data: '0x12345678' };
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function fixture(t, options = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'liquidhub-governance-nonce-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const state = { nonce: 7, pending: 7, chainId: 42161, autoMine: true, signed: 0, broadcasts: [], requests: [], receipts: new Map(), ...options };
  const signer = {
    address: wallet.address,
    getAddress: async () => wallet.address,
    populateTransaction: async (value) => {
      state.requests.push(value);
      await state.populate?.(value);
      return { ...value, type: 2, gasLimit: 200_000n, maxFeePerGas: 100_000_000n, maxPriorityFeePerGas: 1_000_000n };
    },
    signTransaction: async (value) => {
      state.signed++;
      await state.sign?.(value);
      return await wallet.signTransaction(state.mutateSignature ? state.mutateSignature(value) : value);
    },
  };
  const provider = { send: async (method, args) => {
    await state.rpc?.(method, args);
    if (method === 'eth_chainId') return ethers.toQuantity(state.chainId);
    if (method === 'eth_getTransactionCount') return ethers.toQuantity(args[1] === 'pending' ? state.pending : state.nonce);
    if (method === 'eth_getBlockByNumber') return { number: '0x10', hash: state.blockHash || blockHash };
    if (method === 'eth_getTransactionReceipt') return state.receipts.get(args[0]) || null;
    if (method !== 'eth_sendRawTransaction') throw new Error('Unexpected test RPC method');
    const tx = ethers.Transaction.from(args[0]);
    const hash = ethers.keccak256(args[0]);
    const pendingFile = path.join(dir, `pending-42161-${wallet.address.toLowerCase()}.json`);
    assert.equal(fs.readFileSync(pendingFile, 'utf8').includes(args[0]), true, 'raw transaction must be durable before broadcast');
    assert.equal(fs.statSync(pendingFile).mode & 0o077, 0);
    state.broadcasts.push({ rawTx: args[0], hash, tx });
    await state.broadcast?.(tx);
    if (state.autoMine) {
      state.nonce = Math.max(state.nonce, tx.nonce + 1);
      state.pending = Math.max(state.pending, state.nonce);
      state.receipts.set(hash, { transactionHash: hash, from: tx.from, to: tx.to, blockNumber: '0x10', blockHash,
        status: state.revert ? '0x0' : '0x1', ...state.receiptOverride });
    }
    if (state.broadcastError) throw new Error(state.broadcastError);
    return state.broadcastHash || hash;
  } };
  const sender = new GovernanceTransactions({ provider, signer, chainId: 42161, stateDir: dir,
    lockTimeoutMs: 2_000, receiptTimeoutMs: 4, receiptPollMs: 1, ...options.senderOptions });
  const journalFile = path.join(dir, `pending-42161-${wallet.address.toLowerCase()}.json`);
  const lockFile = path.join(dir, `signer-42161-${wallet.address.toLowerCase()}.lock`);
  return { dir, state, provider, signer, sender, journalFile, lockFile };
}

async function journal(f, overrides = {}) {
  const rawTx = await wallet.signTransaction({ ...request, nonce: 7, chainId: 42161, type: 2, gasLimit: 200_000n,
    maxFeePerGas: 100_000_000n, maxPriorityFeePerGas: 1_000_000n, value: 0n });
  const value = { schemaVersion: 2, rawTx, txHash: ethers.keccak256(rawTx), label: 'governance:execute',
    poolName: JOURNAL_OWNER, signer: wallet.address.toLowerCase(), chainId: '42161', nonce: 7, ...overrides };
  fs.writeFileSync(f.journalFile, JSON.stringify(value), { mode: 0o600 });
  return value;
}

test('runtime send revocation before signing cannot produce a signature or broadcast',async t=>{
 const f=fixture(t,{senderOptions:{authorizeSend(){throw Error('revoked');}}});
 await assert.rejects(f.sender.execute('execute',async()=>request),/revoked/);
 assert.equal(f.state.signed,0);assert.equal(f.state.broadcasts.length,0);
});
test('revocation during offline signing retains signed journal without broadcasting or replaying',async t=>{
 let allowed=true;const authorizeSend=()=>{if(!allowed)throw Error('revoked');};
 const f=fixture(t,{sign:()=>{allowed=false;},senderOptions:{authorizeSend}});
 await assert.rejects(f.sender.execute('execute',async()=>request),/revoked/);
 assert.equal(f.state.signed,1);assert.equal(f.state.broadcasts.length,0);assert.equal(fs.existsSync(f.journalFile),true);
 const bytes=fs.readFileSync(f.journalFile,'utf8');
 await assert.rejects(f.sender.reconcile(),/revoked/);
 assert.equal(fs.readFileSync(f.journalFile,'utf8'),bytes);assert.equal(f.state.broadcasts.length,0);
 allowed=true;await f.sender.reconcile();assert.equal(f.state.broadcasts.length,1);assert.equal(f.state.signed,1);
});

test('canonical chain and signer filenames match the public pool keepers', async (t) => {
  const f = fixture(t);
  assert.equal(await f.sender.reconcile(), null);
  assert.equal(f.sender.lockFile, f.lockFile);
  assert.equal(f.sender.pendingFile, f.journalFile);
  assert.deepEqual(fs.readdirSync(f.dir), []);
  assert.equal(stateDirectory({ KEEPER_STATE_DIR: f.dir }), f.dir);
  assert.equal(stateDirectory({ GOVERNANCE_STATE_DIR: f.dir, KEEPER_STATE_DIR: '/ignored' }), f.dir);
});

test('explicit latest/pending nonce is reread; signed bytes are persisted before sending', async (t) => {
  const f = fixture(t);
  const result = await f.sender.execute('execute', async () => request);
  assert.equal(result.status, 'confirmed');
  assert.equal(f.state.signed, 1);
  assert.equal(f.state.broadcasts.length, 1);
  assert.equal(f.state.broadcasts[0].tx.nonce, 7);
  assert.equal(f.state.requests[0].nonce, 7);
  assert.equal(fs.existsSync(f.journalFile), false);
  assert.equal(fs.existsSync(f.lockFile), false);
});

test('two concurrent governance executors serialize a common signer and refresh its nonce', async (t) => {
  const f = fixture(t);
  let inFlight = 0, peak = 0;
  f.state.populate = async () => { peak = Math.max(peak, ++inFlight); await wait(20); inFlight--; };
  const second = new GovernanceTransactions({ provider: f.provider, signer: f.signer, chainId: 42161, stateDir: f.dir,
    lockTimeoutMs: 2_000, receiptTimeoutMs: 4, receiptPollMs: 1 });
  await Promise.all([f.sender.execute('execute', async () => request), second.execute('finalize', async () => request)]);
  assert.equal(peak, 1);
  assert.deepEqual(f.state.broadcasts.map(({ tx }) => tx.nonce), [7, 8]);
  assert.equal(f.state.signed, 2);
});

test('same wallet on another chain gets a separate canonical lock', async (t) => {
  const f = fixture(t, { chainId: 1 });
  const other = new GovernanceTransactions({ provider: f.provider, signer: f.signer, chainId: 1, stateDir: f.dir });
  await other.reconcile();
  assert.equal(path.basename(other.lockFile), `signer-1-${wallet.address.toLowerCase()}.lock`);
});

test('pending external signer transaction prevents signing another nonce', async (t) => {
  const f = fixture(t, { pending: 8 });
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_SIGNER_PENDING' });
  assert.equal(f.state.signed, 0);
  assert.equal(f.state.broadcasts.length, 0);
});

test('inconsistent latest and pending nonce fails closed', async (t) => {
  const f = fixture(t, { pending: 6 });
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_SIGNER_NONCE_DIVERGENCE' });
  assert.equal(f.state.signed, 0);
});

test('wrong network is rejected before lock or signing', async (t) => {
  const f = fixture(t, { chainId: 1 });
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_SIGNER_CHAIN_MISMATCH' });
  assert.equal(f.state.signed, 0);
  assert.deepEqual(fs.readdirSync(f.dir), []);
});

test('nonce change during population requires fresh actions without signing', async (t) => {
  const f = fixture(t, { populate() { this.nonce++; this.pending++; } });
  // Callback uses the fixture state explicitly rather than a provider cache.
  f.state.populate = () => { f.state.nonce++; f.state.pending++; };
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_STATE_REFRESH_REQUIRED' });
  assert.equal(f.state.signed, 0);
  assert.equal(f.state.broadcasts.length, 0);
});

test('nonce change during offline signature cannot commit or broadcast stale bytes', async (t) => {
  const f = fixture(t);
  f.state.sign = () => { f.state.nonce++; f.state.pending++; };
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_STATE_REFRESH_REQUIRED' });
  assert.equal(f.state.signed, 1);
  assert.equal(f.state.broadcasts.length, 0);
  assert.equal(fs.existsSync(f.journalFile), false);
});

test('preparation becomes a no-op while waiting for the signer: no signature', async (t) => {
  const f = fixture(t);
  assert.equal((await f.sender.execute('execute', async () => null)).skipped, 'No useful transition after signer lock');
  assert.equal(f.state.signed, 0);
  assert.equal(fs.existsSync(f.journalFile), false);
});

for (const mutation of [
  ['target', (value) => ({ ...value, to: wallet.address })],
  ['calldata', (value) => ({ ...value, data: '0xdeadbeef' })],
  ['nonce', (value) => ({ ...value, nonce: value.nonce + 1 })],
  ['chain', (value) => ({ ...value, chainId: 1 })],
  ['value', (value) => ({ ...value, value: 1n })],
]) test(`signature with changed ${mutation[0]} is rejected before journal and broadcast`, async (t) => {
  const f = fixture(t, { mutateSignature: mutation[1] });
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_SIGNER_SIGNATURE_MISMATCH' });
  assert.equal(f.state.broadcasts.length, 0);
  assert.equal(fs.existsSync(f.journalFile), false);
});

test('ambiguous broadcast keeps immutable recovery bytes and never signs again on restart', async (t) => {
  const f = fixture(t, { autoMine: false, broadcastError: 'RPC https://user:secret@rpc.invalid timeout' });
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_TRANSACTION_UNCERTAIN' });
  const initial = fs.readFileSync(f.journalFile, 'utf8');
  const bytes = JSON.parse(initial).rawTx;
  assert.equal(f.state.signed, 1);
  assert.equal(fs.existsSync(f.lockFile), false);
  f.state.autoMine = true;
  const result = await f.sender.reconcile();
  assert.equal(result.status, 'confirmed');
  assert.equal(f.state.signed, 1);
  assert.deepEqual(f.state.broadcasts.map((tx) => tx.rawTx), [bytes, bytes]);
  assert.equal(fs.existsSync(f.journalFile), false);
});

test('recovery encountered during an action forces state refresh instead of signing a stale action', async (t) => {
  const f = fixture(t);
  await journal(f);
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_STATE_REFRESH_REQUIRED' });
  assert.equal(f.state.signed, 0);
  assert.equal(f.state.broadcasts.length, 1);
});

test('nonce-too-low and already-known text cannot erase an unsettled journal', async (t) => {
  const f = fixture(t, { autoMine: false, broadcastError: 'nonce too low: already known' });
  await journal(f);
  await assert.rejects(f.sender.reconcile(), { code: 'GOVERNANCE_TRANSACTION_UNCERTAIN' });
  assert.equal(fs.existsSync(f.journalFile), true);
  assert.equal(f.state.signed, 0);
});

test('confirmed nonce consumption can settle an externally replaced own journal', async (t) => {
  const f = fixture(t, { nonce: 8, pending: 8 });
  await journal(f);
  assert.equal((await f.sender.reconcile()).status, 'replaced');
  assert.equal(fs.existsSync(f.journalFile), false);
  assert.equal(f.state.broadcasts.length, 0);
});

test('canonical failed receipt clears only its own journal and forces refresh', async (t) => {
  const f = fixture(t, { revert: true });
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_STATE_REFRESH_REQUIRED' });
  assert.equal(fs.existsSync(f.journalFile), false);
  assert.equal(f.state.nonce, 8);
});

test('noncanonical or forged receipts never authorize erasing a journal', async (t) => {
  const f = fixture(t, { receiptOverride: { blockHash: ethers.id('other block') } });
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_SIGNER_RECEIPT_INVALID' });
  assert.equal(fs.existsSync(f.journalFile), true);
});

test('a receipt for a different sender is rejected', async (t) => {
  const f = fixture(t, { receiptOverride: { from: target } });
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'GOVERNANCE_SIGNER_RECEIPT_INVALID' });
  assert.equal(fs.existsSync(f.journalFile), true);
});

test('a receipt without confirmed nonce consumption is rejected', async (t) => {
  const f = fixture(t);
  const j = await journal(f);
  f.state.receipts.set(j.txHash, { transactionHash: j.txHash, from: wallet.address, to: target, blockNumber: '0x10', blockHash, status: '0x1' });
  await assert.rejects(f.sender.reconcile(), { code: 'GOVERNANCE_SIGNER_RECEIPT_INVALID' });
  assert.equal(fs.existsSync(f.journalFile), true);
});

test('the single-RPC governance runner never clears or rebroadcasts a pool keeper journal', async (t) => {
  const f = fixture(t);
  await journal(f, { poolName: 'UNI-ARB-WETH-USDC-DN' });
  await assert.rejects(f.sender.reconcile(), { code: 'GOVERNANCE_SIGNER_OTHER_PENDING' });
  assert.equal(fs.existsSync(f.journalFile), true);
  assert.equal(f.state.broadcasts.length, 0);
});

for (const change of [{ nonce: 8 }, { chainId: '1' }, { signer: target }, { txHash: ethers.ZeroHash }, { rawTx: '0x1234' }, { schemaVersion: 1 }]) {
  test(`invalid journal ${Object.keys(change)[0]} cannot be executed or erased`, async (t) => {
    const f = fixture(t);
    await journal(f, change);
    await assert.rejects(f.sender.reconcile(), { code: 'GOVERNANCE_SIGNER_JOURNAL_INVALID' });
    assert.equal(fs.existsSync(f.journalFile), true);
    assert.equal(f.state.broadcasts.length, 0);
  });
}

test('world-readable journal and symlink are refused', async (t) => {
  const f = fixture(t);
  await journal(f);
  fs.chmodSync(f.journalFile, 0o644);
  await assert.rejects(f.sender.reconcile(), { code: 'GOVERNANCE_SIGNER_JOURNAL_INVALID' });
  fs.renameSync(f.journalFile, `${f.journalFile}.original`);
  fs.symlinkSync(`${f.journalFile}.original`, f.journalFile);
  await assert.rejects(f.sender.reconcile(), { code: 'GOVERNANCE_SIGNER_JOURNAL_INVALID' });
});

test('RPC errors expose no credential-bearing message to the executor caller', async (t) => {
  const f = fixture(t, { rpc() { throw new Error('https://user:private@rpc.invalid secret-api-key'); } });
  await assert.rejects(f.sender.reconcile(), (error) => {
    assert.equal(error.code, 'GOVERNANCE_SIGNER_RPC_UNAVAILABLE');
    assert.equal(error.message.includes('private'), false);
    assert.equal(error.message.includes('rpc.invalid'), false);
    return true;
  });
});

test('signer lock loss before signing cannot sign or broadcast under a successor lock', async (t) => {
  const f = fixture(t);
  f.state.populate = () => { fs.unlinkSync(f.lockFile); fs.writeFileSync(f.lockFile, JSON.stringify({ version: 2, pid: process.pid,
    processStartIdentity: 'ps:successor', token: 'other' }), { mode: 0o600 }); };
  await assert.rejects(f.sender.execute('execute', async () => request), { code: 'SIGNER_LOCK_LOST' });
  assert.equal(f.state.signed, 0);
  assert.equal(f.state.broadcasts.length, 0);
  assert.equal(fs.existsSync(f.lockFile), true);
});

test('engine stops its whole cycle after an uncertain transaction instead of allocating subsequent nonces', async (t) => {
  const f = fixture(t, { autoMine: false });
  const { CONTRACT_NAMES } = require('../contract_commands');
  const abis = require('../abi.json');
  const manifest = { chainId: 42161, contracts: Object.fromEntries(Object.entries(CONTRACT_NAMES).map(([key, name], i) => [key,
    { name, address: `0x${(i + 1).toString(16).padStart(40, '0')}` }])) };
  f.provider.call = async () => ethers.AbiCoder.defaultAbiCoder().encode(['uint256'], [16]);
  const actions = Array.from({ length: 2 }, () => ({ command: 'members/observe-batch', args: [[target]] }));
  const results = await executeActions(actions, { manifest, abis, provider: f.provider, signer: f.signer, send: true, transactionSender: f.sender });
  assert.equal(results.length, 1);
  assert.equal(results[0].code, 'GOVERNANCE_TRANSACTION_UNCERTAIN');
  assert.equal(f.state.signed, 1);
  assert.equal(f.state.broadcasts.length, 1);
});

test('engine resimulates a useful action after acquiring the signer lock', async (t) => {
  const f = fixture(t);
  const { CONTRACT_NAMES } = require('../contract_commands');
  const abis = require('../abi.json');
  const manifest = { chainId: 42161, contracts: Object.fromEntries(Object.entries(CONTRACT_NAMES).map(([key, name], i) => [key,
    { name, address: `0x${(i + 1).toString(16).padStart(40, '0')}` }])) };
  let calls = 0;
  f.provider.call = async () => ethers.AbiCoder.defaultAbiCoder().encode(['uint256'], [calls++ === 0 ? 16 : 0]);
  const results = await executeActions([{ command: 'members/observe-batch', args: [[target]] }],
    { manifest, abis, provider: f.provider, signer: f.signer, send: true, transactionSender: f.sender });
  assert.equal(results[0].skipped, 'No useful transition after signer lock');
  assert.equal(f.state.signed, 0);
  assert.equal(calls, 2);
});

test('both explicit-send CLIs share the runner journal and confirmed nonce allocation', async (t) => {
  const f = fixture(t);
  const governance = require('../contract_commands');
  // Each public CLI has its own npm package. Inject this test's installed
  // ethers into the sibling module instead of requiring private root hoisting.
  const factoryFile=[path.resolve(__dirname,'../test-fixtures/factory/contract_commands.js'),path.resolve(__dirname,'../../../factory/ARB/contract_commands.js')].find(file=>fs.existsSync(file));
  assert.ok(factoryFile,'Packaged factory CLI fixture is required');
  const factoryRequire=createRequire(factoryFile),factoryModule={exports:{}};
  const requireFixture=name=>name==='ethers'?ethers:name==='../../governance/ARB/automation/signer-transactions'?require('./signer-transactions'):factoryRequire(name);
  vm.runInNewContext(fs.readFileSync(factoryFile,'utf8'),{module:factoryModule,exports:factoryModule.exports,require:requireFixture,__dirname:path.dirname(factoryFile),process});
  const factory=factoryModule.exports;
  const manifest = {schemaVersion:1,chainId:42161,contracts:{
    ...Object.fromEntries(Object.entries(governance.CONTRACT_NAMES).map(([key,name],i)=>[key,{name,address:`0x${(i+1).toString(16).padStart(40,'0')}`}])),
    ...Object.fromEntries(Object.entries(factory.CONTRACTS).map(([key,name],i)=>[key,{name,address:`0x${(i+100).toString(16).padStart(40,'0')}`}]))}};
  const manifestFile=path.join(f.dir,'manifest.json');fs.writeFileSync(manifestFile,JSON.stringify(manifest));
  f.provider.getNetwork=async()=>({chainId:42161n});f.provider.getCode=async()=> '0x6000';f.provider.call=async()=> '0x';
  f.state.populate=async()=>wait(10);
  const env={GOVERNANCE_MANIFEST:manifestFile,GOVERNANCE_RPC_URL:'http://offline-test.invalid',GOVERNANCE_PRIVATE_KEY:wallet.privateKey,GOVERNANCE_STATE_DIR:f.dir};
  let output='';const dependencies={provider:f.provider,signer:f.signer,write:value=>{output+=value;}};
  await Promise.all([
    governance.run(['finalize','--args','[1]','--send'],env,dependencies),
    factory.run(['finish','--args',JSON.stringify([ethers.id('instance')]),'--send'],env,dependencies),
  ]);
  assert.deepEqual(f.state.broadcasts.map(({tx})=>tx.nonce),[7,8]);
  assert.equal(output.trim().split('\n').length,2);
  assert.equal(fs.existsSync(f.journalFile),false);
  assert.equal(fs.existsSync(f.lockFile),false);
});

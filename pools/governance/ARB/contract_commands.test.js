'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { buildCommand, loadManifest, parseArgs, COMMANDS, CONTRACT_NAMES } = require('./contract_commands');
const abis = require('./abi.json');
const names = CONTRACT_NAMES;
const manifest = { schemaVersion: 1, chainId: 42161, contracts: Object.fromEntries(Object.entries(names).map(([key, name], i) => [key, { name, address: `0x${(i + 1).toString(16).padStart(40, '0')}` }])) };
test('Safe quorum notice and exact cancellation use the journal and default to unsigned data', () => {
  const read = buildCommand('quorum/read', [], manifest, abis);
  assert.equal(read.readOnly, true);
  assert.deepEqual(read.fragment.outputs.map(o => o.name), ['currentBps','pendingBps','effectiveAt','changeId']);
  for (const [command, value, method] of [['quorum/schedule',3300,'scheduleSensitiveQuorum'],
    ['quorum/schedule',5000,'scheduleSensitiveQuorum'],['quorum/cancel','9007199254740993','cancelSensitiveQuorum']]) {
    const tx = buildCommand(command, [value], manifest, abis);
    assert.equal(tx.to, read.to);
    assert.equal(tx.target, 'exposure');
    assert.equal(tx.readOnly, false);
    assert.equal(tx.iface.decodeFunctionData(method,tx.data)[0],BigInt(value));
    assert.equal(parseArgs([command,'--args',JSON.stringify([value])]).send,undefined);
  }
  for (const value of [3299,5001,33,33.5]) assert.throws(()=>buildCommand('quorum/schedule',[value],manifest,abis),/basis points/);
  assert.throws(()=>buildCommand('quorum/cancel',[0],manifest,abis),/pending change ID/);
  assert.throws(()=>buildCommand('quorum/cancel',[Number.MAX_SAFE_INTEGER+1],manifest,abis),/pending change ID/);
  assert.throws(()=>buildCommand('quorum/schedule',[3300],{...manifest,chainId:8453},abis),/Arbitrum/);
});
test('exclusion pages are read-only and the founder cannot select seats to remove', () => {
  const command = buildCommand('members/pending-exclusions', [16], manifest, abis);
  assert.equal(command.target, 'membership');
  assert.equal(command.readOnly, true);
  assert.equal(command.iface.decodeFunctionData('pendingExclusions', command.data)[0], 16n);
  assert.equal(command.fragment.outputs.length, 3);
  assert.ok(!Object.values(COMMANDS).some(([,method]) => method === 'reconcileFactoryThreshold'));
});
test('dependency consent and Safe threshold proof encode distinct signers and targets', () => {
  const presenter=manifest.contracts.governance.address;
  const payload='0x'+'12'.repeat(128), dossier='0x'+'34'.repeat(32);
  const consent=buildCommand('proposal/set-dependency-consent',[presenter,payload,dossier,true],manifest,abis);
  assert.equal(consent.target,'capitalSnapshots');
  const args=consent.iface.decodeFunctionData('setDependencyBallotConsent',consent.data);
  assert.equal(args.presenter.toLowerCase(),presenter.toLowerCase());
  assert.equal(args.payload,payload);
  assert.equal(args.dossierHash,dossier);
  assert.equal(args.allowed,true);
  const ids=Array.from({length:100},(_,i)=>i+2);
  const enable=buildCommand('catalogue/enable-dependency-voting-with-seats',[ids],manifest,abis);
  assert.equal(enable.target,'catalogue');
  assert.deepEqual(Array.from(enable.iface.decodeFunctionData('enableDependencyVotingWithSeats',enable.data)[0],Number),ids);
  assert.equal(parseArgs(['catalogue/enable-dependency-voting-with-seats','--args',JSON.stringify([ids])]).send,undefined);
});
test('a public keeper can prepare the next bounded ballot-order check', () => {
  const cmd = buildCommand('proposal/advance-review-order', [64], manifest, abis);
  assert.equal(cmd.target, 'capitalSnapshots');
  assert.equal(cmd.method, 'advanceReviewOrder');
  assert.equal(cmd.iface.parseTransaction({data:cmd.data}).args[0], 64n);
});
test('public protection witness commands select an exact finalized instance and default to unsigned calldata', () => {
  const model = '0x' + '21'.repeat(32);
  const instance = '0x' + '42'.repeat(32);
  for (const [command, target, method, args, readOnly] of [
    ['protection/witness', 'catalogue', 'protectionWitness', [model], true],
    ['protection/check-witness', 'addressReview', 'assertProtectionWitness', [model, instance], true],
    ['protection/refresh-witness', 'catalogue', 'refreshProtectionWitness', [instance], false],
  ]) {
    const built = buildCommand(command, args, manifest, abis);
    assert.equal(built.target, target);
    assert.equal(built.method, method);
    assert.equal(built.readOnly, readOnly);
    assert.deepEqual(Array.from(built.iface.parseTransaction({ data: built.data }).args), args);
    assert.equal(parseArgs([command, '--args', JSON.stringify(args)]).send, undefined);
  }
});
test('safe default prepares an explicit transaction without sending', () => { assert.equal(parseArgs(['execute', '--args', '[1]']).send, undefined); assert.equal(buildCommand('execute', [1], manifest, abis).readOnly, false); });
test('bootstrap vacancy preparation binds the departed nominee and its replacement', () => {
  const wallets = ['0x' + '11'.repeat(20), '0x' + '22'.repeat(20)];
  const command = buildCommand('bootstrap/replace-departed-nominee', wallets, manifest, abis);
  assert.equal(command.target, 'governance');
  assert.equal(command.method, 'replaceDepartedBootstrapNominee');
  assert.deepEqual(Array.from(command.iface.parseTransaction({ data: command.data }).args), wallets);
  assert.equal(parseArgs(['bootstrap/replace-departed-nominee', '--args', JSON.stringify(wallets)]).send, undefined);
});
test('a remote dependency suspension targets the destination installation book', () => {
  const key = '0x' + '4a'.repeat(32);
  const evidence = '0x' + '56'.repeat(32);
  const row = manifest.contracts.installationBook;
  const remote = {chainId: 8453, contracts: {installationBook: row}};
  const tx = buildCommand('company/suspend-remote-dependency', [key, true, evidence], remote, abis);
  assert.equal(tx.to.toLowerCase(), row.address.toLowerCase());
  assert.deepEqual(Array.from(tx.iface.parseTransaction({data: tx.data}).args), [key, true, evidence]);
  assert.throws(() => buildCommand('company/suspend-remote-dependency', [key, true, evidence],
    {chainId: 8453, contracts: {coordinator: manifest.contracts.coordinator}}, abis), /Missing verified installationBook/);
});
test('Safe dependency approvals are reusable two-field commands with no revocation command',()=>{
  const hash='0x'+'12'.repeat(32),command=buildCommand('catalogue/approve-dependencies',[hash,hash],manifest,abis);
  assert.equal(command.method,'approveDependencies');assert.equal(command.iface.parseTransaction({data:command.data}).args.length,2);
  assert.equal(buildCommand('catalogue/dependency-status',[hash,hash],manifest,abis).readOnly,true);
  assert.equal(COMMANDS['catalogue/revoke-external-addresses'],undefined);
});
test('Safe suspension and route capacity qualification prepare unsigned exact calls',()=>{
  const hash='0x'+'12'.repeat(32),token0='0x0000000000000000000000000000000000000010',token1='0x0000000000000000000000000000000000000020';
  const suspended=buildCommand('catalogue/suspend-dependency',[hash,true,hash],manifest,abis);
  assert.equal(suspended.target,'addressReview');assert.equal(suspended.readOnly,false);
  const qualified=buildCommand('factory/qualify-external-route',[token0,token1,500,'0x1234',5000000,2000000,5000,hash],manifest,abis);
  assert.equal(qualified.target,'validator');assert.equal(qualified.readOnly,false);
  assert.equal(qualified.iface.parseTransaction({data:qualified.data}).args[4],5000000n);
  assert.throws(()=>buildCommand('factory/qualify-external-route',[token0,token1,500,'0x1234',5000000,2000000,5000,hash],{contracts:{}},abis));
  assert.equal(parseArgs(['factory/qualify-external-route','--args','[]']).send,undefined);
});
test('Safe can prepare typed dependency preapprovals without any pool request or sending',()=>{
  const a=n=>`0x${n.toString(16).padStart(40,'0')}`;
  for(const [command,args,method] of [
    ['catalogue/approve-token',[42161,a(10)],'approveToken'],
    ['catalogue/approve-usd-oracle',[42161,a(10),a(20),86400,18],'approveUsdOracle'],
    ['catalogue/approve-velora',[8453,a(30)],'approveVelora'],
    ['catalogue/approve-velora-executor',[8453,a(30),a(40)],'approveVeloraExecutor'],
  ]){
    const built=buildCommand(command,args,manifest,abis);
    assert.equal(built.target,'addressReview');assert.equal(built.method,method);
    assert.equal(built.iface.parseTransaction({data:built.data}).args[0],BigInt(args[0]));
    assert.equal(built.readOnly,false);assert.equal(parseArgs([command,'--args',JSON.stringify(args)]).send,undefined);
  }
});
test('vote encodes individual seat action and public calldata', () => { const cmd = buildCommand('vote', ['1', 3], manifest, abis); assert.equal(cmd.iface.parseTransaction({ data: cmd.data }).args[1], 3n); });
test('founder voting wallet rotation is a separate Safe-only membership action', () => { const wallet=`0x${'12'.repeat(20)}`; const cmd=buildCommand('members/rotate-founder',[wallet],manifest,abis); assert.equal(cmd.target,'membership'); assert.equal(cmd.method,'rotateFounderWallet'); assert.equal(cmd.iface.parseTransaction({data:cmd.data}).args[0],wallet); assert.equal(parseArgs(['members/rotate-founder','--args',JSON.stringify([wallet])]).send,undefined); });
test('author withdrawal prepares only its typed proposal identifier', () => { const cmd = buildCommand('proposal/withdraw', ['12'], manifest, abis); assert.equal(cmd.target, 'governance'); assert.equal(cmd.method, 'withdrawProposal'); assert.equal(cmd.iface.parseTransaction({data:cmd.data}).args[0], 12n); assert.equal(cmd.readOnly,false); assert.equal(parseArgs(['proposal/withdraw','--args','[12]']).send,undefined); });
test('founder factory prerequisite and phase state encode the current governor ABI', () => {
  const word=n=>`0x${n.toString(16).padStart(64,'0')}`;
  const request=[word(1),word(2),word(3),word(4),word(5),word(6),42161,100,word(9)];
  const payload=abis.TechnicalGovernance.find(item=>item.type==='function'&&item.name==='proposeFactoryPrerequisite');
  assert.ok(payload);
  const command=buildCommand('proposal/founder-factory-prerequisite',[16,word(7),word(8),request],manifest,abis);
  const decoded=command.iface.parseTransaction({data:command.data}).args[3];
  assert.equal(decoded.instanceId,word(1));
  assert.equal(decoded.rpcReportDigest,word(9));
  assert.equal(buildCommand('proposal/founder-factory-active',[],manifest,abis).readOnly,true);
  assert.equal(buildCommand('proposal/founder-factory-intent',[word(1)],manifest,abis).readOnly,true);
  assert.equal(parseArgs(['proposal/founder-factory-prerequisite','--args',JSON.stringify([16,word(7),word(8),request])]).send,undefined);
});
test('objective admission targets membership; votes target governance', () => { assert.equal(buildCommand('application/queue', [1], manifest, abis).target, 'membership'); assert.equal(buildCommand('finalize', [1], manifest, abis).target, 'governance'); assert.throws(()=>buildCommand('application/opinion', [1, 2, `0x${'01'.repeat(32)}`], manifest, abis)); });
test('unknown methods, missing addresses and malformed choices are rejected', () => { assert.throws(() => buildCommand('arbitrary-call', [], manifest, abis)); assert.throws(() => buildCommand('vote', [1, 256], manifest, abis)); assert.throws(() => buildCommand('execute', [1], { contracts: {} }, abis)); });
test('all published command methods exist in canonical compiled ABIs', () => { for (const [target, method] of Object.values(COMMANDS)) assert.ok(abis[names[target]].some((item) => item.type === 'function' && item.name === method), method); });
test('remote company model approval uses the real Source coordinator manifest entry', () => {
  const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'liquidhub-source-company-command-'));
  try {
    const filename = path.join(directory, 'manifest.json');
    const coordinator = {name:'RemotePoolCoordinator', address:manifest.contracts.coordinator.address};
    fs.writeFileSync(filename, JSON.stringify({schemaVersion:1,chainId:8453,contracts:{RemotePoolCoordinator:coordinator}}));
    const received = loadManifest(filename);
    assert.deepEqual(received.contracts.coordinator, coordinator);
    assert.deepEqual(COMMANDS['company/approve-remote-model'], ['coordinator','approveCompanyModel']);
    assert.equal(received.contracts.governance, undefined);
  } finally { fs.rmSync(directory, {recursive:true, force:true}); }
});
test('large-catalogue retirement and protection encode an explicit alternative', () => {
  const target=`0x${'11'.repeat(32)}`, alternative=`0x${'22'.repeat(32)}`, subject=`0x${'0'.repeat(24)}${'33'.repeat(20)}`, evidence=`0x${'44'.repeat(32)}`;
  for(const [command,args,method,alternativeIndex] of [['model/retire',[target,alternative],'retireModel',1],['protection/approve',[target,alternative,subject,1,evidence],'approveProtection',1],['protection/process',[target,64,alternative,subject,1,evidence],'processProtection',2]]){
    const prepared=buildCommand(command,args,manifest,abis);
    assert.equal(prepared.method,method);
    assert.equal(prepared.iface.parseTransaction({data:prepared.data}).args[alternativeIndex],alternative);
    assert.equal(prepared.readOnly,false);
  }
});
test('founder network trust roots prepare typed calls without sending', () => {
  for (const [command, args, method] of [
    ['catalogue/register-recovery-authority', [8453, `0x${'12'.repeat(20)}`, `0x${'34'.repeat(32)}`], 'registerRecoveryAuthority'],
    ['catalogue/register-chain-transport', [8453, `0x${'12'.repeat(20)}`, `0x${'34'.repeat(32)}`], 'registerChainTransport'],
    ['catalogue/register-chain-usd-feeds-root', [8453, `0x${'78'.repeat(32)}`], 'registerChainUsdFeedsRoot'],
    ['catalogue/register-chain-native-oracle', [8453, `0x${'11'.repeat(20)}`, `0x${'22'.repeat(20)}`, 3600], 'registerChainNativeOracle'],
    ['catalogue/register-chain-sequencer-feed', [999, `0x${'00'.repeat(20)}`], 'registerChainSequencerFeed'],
    ['catalogue/register-chain-aave-pair', [8453, `0x${'12'.repeat(20)}`, `0x${'34'.repeat(20)}`], 'registerChainAavePair'],
    ['catalogue/register-chain-risk', [8453, `0x${'12'.repeat(20)}`, `0x${'34'.repeat(20)}`, `0x${'56'.repeat(32)}`], 'registerChainRisk'],
    ['catalogue/register-chain-stable-pairs-root', [8453, `0x${'56'.repeat(32)}`], 'registerChainStablePairsRoot'],
  ]) {
    const prepared=buildCommand(command,args,manifest,abis);
    assert.equal(prepared.iface.parseTransaction({data:prepared.data}).name,method);
    assert.equal(prepared.readOnly,false);
    assert.equal(parseArgs([command,'--args',JSON.stringify(args)]).send,undefined);
  }
});
test('future-chain proof and transport commands use the current ABI', () => {
  const adapter = `0x${'12'.repeat(20)}`;
  const codeHash = `0x${'34'.repeat(32)}`;
  const network = `0x${'56'.repeat(32)}`;
  const homePolicy = `0x${'78'.repeat(32)}`;
  const transport = buildCommand('catalogue/register-chain-transport-adapter', [9999999, adapter, codeHash, homePolicy], manifest, abis);
  const proof = buildCommand('catalogue/pin-chain-state-proof-adapter', [9999999, network, adapter, codeHash], manifest, abis);
  assert.equal(transport.iface.parseTransaction({data: transport.data}).name, 'registerChainTransportAdapter');
  assert.equal(proof.iface.parseTransaction({data: proof.data}).name, 'pinAdapter');
  const transportTuple = abis.GovernanceNetworkPolicyBook.find(item => item.type === 'function' && item.name === 'transport').outputs[0].components;
  assert.deepEqual(transportTuple.map(item => item.name), ['router', 'homePolicy', 'adapterCodeHash']);
  assert.equal(parseArgs(['catalogue/pin-chain-state-proof-adapter', '--args', JSON.stringify([9999999, network, adapter, codeHash])]).send, undefined);
});

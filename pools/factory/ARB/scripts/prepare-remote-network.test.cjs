'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { ethers } = require('../contract_commands');
const { merkle, SHARED_ROLES, UNIVERSAL_CREATE2 } = require('./prepare-extension-genesis.cjs');
const { buildTemplate } = require('./build-template');
const { prepareNetwork, prepareDexSuites, inspectGenesis, inspectReadiness, main, UNIVERSAL_RUNTIME } = require('./prepare-remote-network.cjs');
const coder = ethers.AbiCoder.defaultAbiCoder();
const A = n => ethers.getAddress(ethers.zeroPadValue(ethers.toBeHex(n), 20));
const H = n => ethers.zeroPadValue(ethers.toBeHex(n), 32);
const { genesis, input } = require('./fixtures/remote-network.cjs');
const clone = value => structuredClone(value);
test('ordered deterministic package derives every address and exact typed source transaction', () => {
  const g = genesis(), i = input(), p = prepareNetwork({ genesis: g, input: i });
  assert.deepEqual(prepareNetwork({ genesis: g, input: i }), p);
  assert.equal(p.jobs[0].phase, 'portable-libraries');assert.equal(p.jobs[1].id, 'component-deployer');
  assert.equal(p.modelCandidates.length, 3);assert.equal(p.certificates.length, 20);assert.equal(p.networkBroadcast, false);
  const c = new ethers.Interface(g.roles.find(r => r.roleName === 'REMOTE_COORDINATOR').abi);
  const init = p.jobs.find(j => j.id === 'network/initialize');
  const handoff = p.jobs.find(j => j.id === 'finality/admissions');
  const store = new ethers.Interface(g.roles.find(r => r.roleName === 'FINALITY_STORE').abi);
  const [target, callHash] = store.decodeFunctionData('configureRemoteAdmissions', handoff.transaction.data);
  assert.equal(target, p.coordinator);
  assert.equal(callHash, ethers.keccak256(init.transaction.data));
  assert.deepEqual(init.dependsOn, [handoff.id]);
  assert.equal(handoff.transaction.from, i.builder);
  const decoded = c.decodeFunctionData('initialize', init.transaction.data);
  assert.equal(decoded[0].treasury, p.components.treasury);assert.equal(decoded[1].length, 20);
  assert.equal(p.treasuryInstallationGuard, ethers.getCreateAddress({ from: p.coordinator, nonce: 3 }));
  assert.equal(p.jobs.find(j => j.role === 'TREASURY').transaction.to, p.coordinator);
  assert.equal(c.parseTransaction(p.jobs.find(j => j.role === 'TREASURY').transaction).name, 'deployTreasury');
  const treasury = p.jobs.find(j => j.role === 'TREASURY');
  const unit = 10n ** BigInt(i.settlement.decimals);
  const economics = coder.decode(['address','address','uint256','bool','uint256'], treasury.constructorArguments);
  assert.deepEqual([...economics].slice(2), [6n * unit, true, 2n * unit]);
  for (const job of p.jobs.filter(j => j.role === 'V3_VALIDATOR' || j.role === 'V3_FACTORY')) assert.equal(c.parseTransaction(job.transaction).name, 'deploySuiteComponent');
  assert.equal(p.admissionDossier.action, 13);assert.equal(p.admissionDossier.config.companySafe, i.companySafe);
  for (const job of p.jobs) assert.equal(job.transaction.value, '0');
  const admission = g.roles.find(r => r.roleName === 'ADMISSION_GUARD');
  const args = coder.decode(new ethers.Interface(admission.abi).deploy.inputs, p.jobs.find(j => j.role === 'ADMISSION_GUARD').constructorArguments);
  assert.equal(args[3], p.treasuryInstallationGuard);
});
test('the native USD oracle commitment binds the exact wrapper grace supplied to the new chain', () => {
  const g=genesis(), i=input();
  const initial=prepareNetwork({genesis:g,input:i});
  assert.equal(initial.settlement.nativeOracleGrace,3600);
  i.settlement.nativeOracleGrace=7200;
  const changed=prepareNetwork({genesis:g,input:i});
  assert.notEqual(changed.config.nativeOraclePolicyHash,initial.config.nativeOraclePolicyHash);
  const received=changed.certificates.find(c=>c.role===ethers.encodeBytes32String('NATIVE_USD_FEED'));
  assert.equal(coder.decode(['address','address','uint256'],received.arguments)[2],7200n);
  i.settlement.nativeOracleGrace=3599;
  assert.throws(()=>prepareNetwork({genesis:g,input:i}),/wrapper grace/);
});
test('different constructor arguments cannot reuse an old Coordinator, Treasury or suite address', () => {
  const g = genesis(), i = input(), before = prepareNetwork({ genesis: g, input: i });
  i.companySafe = A(303);const after = prepareNetwork({ genesis: g, input: i });
  assert.notEqual(after.coordinator, before.coordinator);assert.notEqual(after.components.treasury, before.components.treasury);
  assert.notEqual(after.suites[0].validator, before.suites[0].validator);
  const builder = input();builder.builder = A(404);
  assert.notEqual(prepareNetwork({ genesis: g, input: builder }).config.finalityStore, before.config.finalityStore);
  const otherFeed = input(); otherFeed.settlement.settlementUsdFeed = A(888);
  const changed = prepareNetwork({ genesis: g, input: otherFeed });
  assert.notEqual(changed.coordinator, before.coordinator);
  assert.notEqual(changed.components.treasury, before.components.treasury);
  assert.equal(changed.config.settlementUsdFeed, changed.components.settlementUsdFeed);
});
test('new DEX preparation preserves the existing sealed package and does not redeploy its network', () => {
  const g = genesis(), p = prepareNetwork({ genesis: g, input: input() });
  const more = prepareDexSuites({ genesis: g, existing: p, input: { builder: A(101), dexes: [{ ...input().dexes[0], protocolId: 'ANOTHER_V3', factory: A(50), positionManager: A(51), swapRouter: A(52) }] } });
  assert.equal(more.coordinator, p.coordinator);assert.equal(more.packageCommitment, p.packageCommitment);
  assert.equal(more.mode, 'add-dex');assert.equal(more.jobs.length, 4);
  assert.equal(more.jobs.some(j => j.id === 'network/initialize' || j.id === 'component-deployer'), false);
  assert.notEqual(more.suites[0].factory, p.suites[0].factory);assert.equal(more.suites[0].bindings.treasury, p.components.treasury);
  assert.deepEqual(more.manifest.suites, [...p.suites, ...more.suites]);
  const third = prepareDexSuites({ genesis: g, existing: more, input: { dexes: [{ ...input().dexes[0], protocolId: 'THIRD_COMPATIBLE' }] } });
  assert.equal(third.config.sourceGovernance, p.config.sourceGovernance);
  assert.deepEqual(third.manifest.suites, [...p.suites, ...more.suites, ...third.suites]);
  const repeat = prepareDexSuites({ genesis: g, existing: third, input: { dexes: input().dexes } });
  assert.deepEqual(repeat.manifest.suites, third.manifest.suites);
  const broken = clone(p);broken.config.companySafe = A(99);
  assert.throws(() => prepareDexSuites({ genesis: g, existing: broken, input: { dexes: input().dexes } }), /commitment mismatch/);
});
test('a pool dossier can reuse the chain Treasury policy before the first pool exists', () => {
  const g=genesis(),i=input(),p=prepareNetwork({genesis:g,input:i});
  assert.equal(p.nativeTreasuryPolicy.maxInput,i.settlement.nativeConversionMaxInput);
  assert.equal(p.nativeTreasuryPolicy.nativeFeed,p.components.nativeUsdFeed);
  assert.equal(p.nativeTreasuryPolicy.settlementFeed,p.components.settlementUsdFeed);
  assert.ok(p.jobs.find(j=>j.id==='component/MARKET_RISK'));
  assert.ok(p.externalCode.includes(i.settlement.settlementUsdFeed));
  for(const invalid of ['0','-1','1.2','340282366920938463463374607431768211456',1e18]) {
    assert.throws(()=>prepareNetwork({genesis:g,input:{...i,settlement:{...i.settlement,nativeConversionMaxInput:invalid}}}),/nativeConversionMaxInput|native Treasury/);
  }
});
test('a future EVM network can be prepared before its company-approved DEX family exists', () => {
  const g=genesis(), i=input();i.chainId=999;i.dexes=[];i.settlement.swapRouter=A(90);i.settlement.sequencerFeed=ethers.ZeroAddress;
  const p=prepareNetwork({genesis:g,input:i});
  assert.equal(p.chainId,999);assert.equal(p.suites.length,0);assert.equal(p.modelCandidates.length,0);
  assert.equal(p.settlement.sequencerFeed,ethers.ZeroAddress);
  assert.equal(p.jobs.some(j=>j.role==='V3_FACTORY'||j.role==='V3_VALIDATOR'),false);
  const more=prepareDexSuites({genesis:g,existing:p,input:{dexes:[{...input().dexes[0],protocolId:'FUTURE_V3'}]}});
  assert.equal(more.coordinator,p.coordinator);assert.equal(more.packageCommitment,p.packageCommitment);
  assert.equal(more.suites.length,2);
  i.settlement.swapRouter=undefined;
  assert.throws(()=>prepareNetwork({genesis:g,input:i}),/Treasury swap router/);
  delete i.settlement.sequencerFeed;
  assert.throws(()=>prepareNetwork({genesis:g,input:i}),/Declare the target-chain sequencer/);
});
test('missing Safe, non EVM, substituted role/root/library and incompatible DN fail closed', () => {
  const g = genesis();
  for (const patch of [{ companySafe: ethers.ZeroAddress }, { evm: false }, { chainId: 42161 }]) assert.throws(() => prepareNetwork({ genesis: g, input: { ...input(), ...patch } }), /Safe|EVM/);
  const bad = clone(g);bad.roles[0].creationCode = '0x600099';assert.throws(() => inspectGenesis(bad), /code\/root/);
  const role = clone(g);role.roles[0].role = ethers.encodeBytes32String('TREASURY');assert.throws(() => inspectGenesis(role), /role/);
  const lib = clone(g);lib.libraries[0].runtime = '0x60026000';assert.throws(() => inspectGenesis(lib), /runtime/);
  const list = clone(g);list.libraries = [];assert.throws(() => inspectGenesis(list), /metadata/);
  const dn = input();dn.dexes[0].aaveProvider = ethers.ZeroAddress;dn.dexes[0].aavePool = ethers.ZeroAddress;dn.dexes[0].profiles = ['DN'];
  assert.throws(() => prepareNetwork({ genesis: g, input: dn }), /DN requires/);
});
test('candidate dossiers encode supplied calibration without inventing deployment or runtime evidence', () => {
  const g = genesis(), i = input();i.dexes[0].configurations = [{ profile: 'EXPOSED', configuration: { modelId: H(100), fee: 3000, commissionBps: 1000, hedgeCriticalBps: 0, hedgeAdjustCooldown: 0 } }];
  const p = prepareNetwork({ genesis: g, input: i }), candidate = p.modelCandidates[0];
  assert.equal(candidate.modelId, H(100));assert.equal(candidate.reads.length, 5);assert.equal(candidate.completeForArbitrumModelPublication, false);
  assert.equal(candidate.factoryCodeHash, undefined);assert.equal(candidate.configuration.configurationHash, ethers.keccak256(candidate.configuration.configuration));
  i.dexes[0].configurations[0].configuration.commissionBps = 0;assert.throws(() => prepareNetwork({ genesis: g, input: i }), /commission/);
});
function providerFor(p, { missingSafe = false, badLibrary = false, completed = false } = {}) {
  const codes = new Map(p.externalCode.map(at => [at.toLowerCase(), '0x60016000']));codes.set(UNIVERSAL_CREATE2.toLowerCase(), UNIVERSAL_RUNTIME);
  const calls = new Map();
  const marketAbi = new ethers.Interface(['function factory() view returns(address)', 'function getPool(address,address,uint24) view returns(address)',
    'function token0() view returns(address)', 'function token1() view returns(address)', 'function fee() view returns(uint24)']);
  const { wrappedNative, settlementUsdc, nativeConversionFee } = p.config;
  const sorted = [wrappedNative, settlementUsdc].sort((a,b) => BigInt(a) < BigInt(b) ? -1 : 1);
  for (const [at, name, args, result] of [[p.settlement.swapRouter, 'factory', [], A(995)],
    [A(995), 'getPool', [wrappedNative, settlementUsdc, nativeConversionFee], A(996)],
    [A(996), 'token0', [], sorted[0]], [A(996), 'token1', [], sorted[1]], [A(996), 'fee', [], nativeConversionFee]]) {
    codes.set(at.toLowerCase(), '0x60016000');
    calls.set(at.toLowerCase() + marketAbi.encodeFunctionData(name, args), marketAbi.encodeFunctionResult(name, [result]));
  }
  if (completed) for (const job of p.jobs) { codes.set(job.completion.codeAddress.toLowerCase(), '0x60016000');for (const r of job.completion.reads) calls.set(r.to.toLowerCase() + r.data, r.expectedReturnData); }
  if (completed) codes.set(p.libraries[0].address.toLowerCase(), '0x60016000');
  if (missingSafe) codes.delete(p.config.companySafe.toLowerCase());
  if (badLibrary) codes.set(p.libraries[0].address.toLowerCase(), '0x60026000');
  return { getNetwork: async () => ({ chainId: BigInt(p.chainId) }), getBlock: async () => ({ number: 1234, hash: H(1234) }),
    getCode: async at => codes.get(at.toLowerCase()) || '0x', getBalance: async () => 1n,
    call: async r => { const out = calls.get(r.to.toLowerCase() + r.data);if (!out) throw Error('unprepared read');return out; },
    sendTransaction: () => { throw Error('broadcast forbidden'); } };
}
test('read-only preflight identifies pending/resumed jobs and blocks missing Safe or wrong existing library', async () => {
  const p = prepareNetwork({ genesis: genesis(), input: input() });
  const first = await inspectReadiness(p, providerFor(p));assert.equal(first.status, 'ready-for-fork-preflight');assert.equal(first.jobs.every(j => j.status === 'pending'), true);
  const resumed = await inspectReadiness(p, providerFor(p, { completed: true }));assert.equal(resumed.status, 'ready-for-fork-preflight');assert.equal(resumed.jobs.every(j => j.status === 'complete'), true);
  const partial = providerFor(p, { completed: true }), call = partial.call;
  const handoff = p.jobs.find(j => j.id === 'finality/admissions');
  partial.call = r => r.data === handoff.completion.reads[1].data ? H(0) : call(r);
  assert.equal((await inspectReadiness(p, partial)).jobs.find(j => j.id === handoff.id).status, 'blocked');
  assert.equal((await inspectReadiness(p, providerFor(p, { missingSafe: true }))).status, 'blocked');
  assert.equal((await inspectReadiness(p, providerFor(p, { badLibrary: true }))).status, 'blocked');
  const wrong = providerFor(p);wrong.getNetwork = async () => ({ chainId: 1n });await assert.rejects(inspectReadiness(p, wrong), /chain mismatch/);
});
test('an existing address cannot self-certify a universal deployer and preflight refuses mixed blocks', async () => {
  const p = prepareNetwork({ genesis: genesis(), input: input() }), fake = providerFor(p), getCode = fake.getCode;
  fake.getCode = async (at, ...rest) => at.toLowerCase() === UNIVERSAL_CREATE2.toLowerCase() ? '0x60016000' : getCode(at, ...rest);
  assert.match((await inspectReadiness(p, fake)).problems[0], /universal CREATE2/);
  const reorg = providerFor(p);let reads = 0;reorg.getBlock = async () => ({ number: 1234, hash: H(++reads) });
  await assert.rejects(inspectReadiness(p, reorg), /reference changed/);
});

test('preflight checks the actual Treasury market independently of the LP family and at one block', async () => {
  const i = input(); i.dexes = []; i.chainId = 56; i.settlement.swapRouter = A(900);
  const p = prepareNetwork({ genesis: genesis(), input: i }), provider = providerFor(p), observed = [];
  const call = provider.call;
  provider.call = async request => { observed.push(request.blockTag); return call(request); };
  const ok = await inspectReadiness(p, provider);
  assert.equal(ok.status, 'ready-for-fork-preflight');
  assert.deepEqual(ok.settlementMarket, { router: A(900), factory: A(995), market: A(996), identity: false });
  assert.ok(observed.length >= 5 && observed.every(n => n === 1234));
  const bad = providerFor(p), feeSelector = ethers.id('fee()').slice(0, 10);
  bad.call = request => request.data === feeSelector ? coder.encode(['uint24'], [10000]) : call(request);
  assert.match((await inspectReadiness(p, bad)).problems.join('\n'), /Treasury settlement router/);
  bad.call = async () => { throw Error('incompatible native router ABI'); };
  assert.equal((await inspectReadiness(p, bad)).status, 'blocked');
  p.settlement.swapRouter = A(992);
  assert.equal((await inspectReadiness(p, provider)).status, 'blocked');
});
test('CLI writes a new public bundle only, refuses overwrite and has no broadcast option', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'liquidhub-remote-prepare-'));
  try {
    const g = path.join(dir, 'genesis.json'), i = path.join(dir, 'network.json'), o = path.join(dir, 'package.json');
    fs.writeFileSync(g, JSON.stringify(genesis()));fs.writeFileSync(i, JSON.stringify(input()));
    const args = ['--genesis', g, '--network', i, '--output', o];
    await main(args, { write: () => {} });assert.equal(JSON.parse(fs.readFileSync(o)).networkBroadcast, false);
    await assert.rejects(main(args, { write: () => {} }), /EEXIST/);
    await assert.rejects(main([...args, '--send'], { write: () => {} }), /Use --genesis/);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('Base prepares only local post-seal Safe backup transactions for the received native and settlement assets',()=>{
  const i=input(), g=genesis();
  i.settlement.usdc='0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913';
  i.settlement.wrappedNative='0x4200000000000000000000000000000000000006';
  const p=prepareNetwork({genesis:g,input:i});
  const decode=new ethers.Interface(['function approveConversionFallback(address,address,address,uint24)']);
  assert.deepEqual(p.treasuryBackupSafeTransactions.map(tx=>decode.parseTransaction(tx).args[0]),[i.settlement.wrappedNative,i.settlement.usdc]);
  assert.ok(p.treasuryBackupSafeTransactions.every(tx=>tx.to===p.components.treasury && tx.value==='0'));
  assert.ok(p.jobs.every(job=>!p.treasuryBackupSafeTransactions.some(tx=>tx.data===job.transaction.data)));
  assert.deepEqual(prepareNetwork({genesis:g,input:input()}).treasuryBackupSafeTransactions,[]);
});

test('independent settlement and per-chain backup manifest work before publishing any LP family', () => {
  const g = genesis();
  const decode = new ethers.Interface(['function approveConversionFallback(address,address,address,uint24)']);
  for (const chainId of [10, 56, 8453, 912345]) {
    // Fixture addresses only, including for the named chains.
    const i = input();
    i.chainId = chainId;
    i.dexes = [];
    i.settlement.swapRouter = A(900);
    const baseline = prepareNetwork({ genesis: g, input: i });
    const token = i.settlement.wrappedNative, usdc = i.settlement.usdc;
    i.settlement.conversionBackups = { chainId, usdc, assets: [
      { token, router: A(901), fee: 100, usdFeed: A(902) },
      { token: usdc, usdFeed: A(903) }, { token: A(904), router: A(905), fee: 500 },
    ] };
    const plan = prepareNetwork({ genesis: g, input: i });
    assert.deepEqual(plan.jobs, baseline.jobs);
    assert.equal(plan.packageCommitment, baseline.packageCommitment);
    assert.equal(plan.config.sourceGovernance, i.source.governance);
    assert.deepEqual(plan.suites, []);
    assert.equal(plan.settlement.swapRouter, A(900));
    assert.deepEqual(plan.treasuryBackupSafeTransactions.map(tx => [...decode.parseTransaction(tx).args]), [
      [token, A(902), A(901), 100n], [usdc, A(903), ethers.ZeroAddress, 0n],
    ]);
    assert.ok(plan.treasuryBackupSafeTransactions.every(tx => tx.to === plan.components.treasury && tx.value === '0'));
    assert.deepEqual(plan.treasuryBackupsAfterAssetSeal.map(row => row.token), [A(904)]);
    const later = prepareDexSuites({ genesis: g, existing: plan, input: { dexes: input().dexes } });
    assert.equal(later.config.sourceGovernance, plan.config.sourceGovernance);
    assert.equal(later.components.treasury, plan.components.treasury);
    assert.equal(later.packageCommitment, plan.packageCommitment);
    assert.deepEqual(later.treasuryBackupSafeTransactions, []);
    assert.deepEqual(later.treasuryBackupsAfterAssetSeal, plan.treasuryBackupsAfterAssetSeal);
  }
});

test('reordering LP venues cannot choose another Treasury router', () => {
  const g = genesis(), i = input();
  const first = i.dexes[0], second = { ...first, protocolId: 'OTHER_COMPATIBLE', swapRouter: A(991) };
  i.dexes = [first, second];
  assert.throws(() => prepareNetwork({ genesis: g, input: i }), /settlement.swapRouter explicitly/);
  i.settlement.swapRouter = A(990);
  const before = prepareNetwork({ genesis: g, input: i });
  i.dexes.reverse();
  const after = prepareNetwork({ genesis: g, input: i });
  assert.equal(before.components.treasury, after.components.treasury);
  assert.equal(before.packageCommitment, after.packageCommitment);
  assert.equal(after.settlement.swapRouter, A(990));
  i.dexes[0] = { ...second, familyKind: 'custom' };
  assert.throws(() => prepareNetwork({ genesis: g, input: i }), /company-approved family/);
});

test('custom Safe instructions are typed, scoped to a chain, and preserve pinned oracle identities', () => {
  const { treasuryBackups } = require('./treasury-conversion-backups.cjs');
  const usdc = A(1), token = A(2), treasury = A(3);
  const assets = [{ token, router: A(4), fee: 300, usdFeed: A(5) }];
  const manifest = { chainId: 10, usdc, assets };
  const rows = m => treasuryBackups(10, treasury, usdc, m);
  assert.throws(() => rows({ ...manifest, chainId: 56 }), /match the target/);
  assert.throws(() => rows({ ...manifest, usdc: A(9) }), /match the target/);
  assert.throws(() => rows({ ...manifest, assets: assets.concat(assets) }), /Duplicate/);
  for (const entry of [{ token }, { token, router: A(4) }, { token, fee: 100 }, { token, router: A(4), fee: 0 },
    { token: usdc, router: A(4), fee: 100 }, { token, usdFeed: ethers.ZeroAddress }, { ...assets[0], data: '0x' }]) {
    assert.throws(() => rows({ ...manifest, assets: [entry] }));
  }
  assert.deepEqual(rows(undefined), []);
  const baseUsdc = '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913';
  const weth = '0x4200000000000000000000000000000000000006';
  const scoped = { chainId: 8453, usdc: baseUsdc, assets: [{ token: weth, router: A(6), fee: 500 }] };
  const updated = treasuryBackups(8453, treasury, baseUsdc, scoped);
  assert.equal(updated[0].router, A(6));
  assert.equal(updated[0].usdFeed, treasuryBackups(8453, treasury, baseUsdc)[0].usdFeed);
  scoped.assets[0].usdFeed = A(9);
  assert.throws(() => treasuryBackups(8453, treasury, baseUsdc, scoped), /canonical feed/);
});

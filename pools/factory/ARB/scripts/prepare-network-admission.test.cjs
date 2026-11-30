'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path');
const { ethers } = require('../contract_commands');
const { prepareNetwork } = require('./prepare-remote-network.cjs');
const { collect, selectRule, boundNodes, ReadCache, fingerprint } = require('./prepare-network-admission.cjs');
const { build } = require('./build-received-code-identity.cjs');
const { genesis, input, A, H, configType, componentsType, certType, bindingsType } = require('./fixtures/remote-network.cjs');
const { TYPES } = require('../../../governance/ARB/scripts/prepare-catalogue-publication.cjs');
const live = JSON.parse(fs.readFileSync(path.resolve(__dirname, '../../../governance/ARB/test/fixtures/base-anchor-live.json')));
const coder = ethers.AbiCoder.defaultAbiCoder(), Z = ethers.ZeroAddress, ZH = ethers.ZeroHash;
const STATE = 'tuple(uint256 chainId,bytes32 network,bytes32 blockHash,address account,bytes32 codeHash,bytes[] accountProof)';
const digest = (types, values) => ethers.keccak256(coder.encode(types, values));
const slot = key => digest(['bytes32', 'uint256'], [key, 0]);
function header() {
  const t = ethers.decodeRlp(live.executionHeader), q = x => x === '0x' ? '0x0' : x;
  return { parentHash: t[0], sha3Uncles: t[1], miner: t[2], stateRoot: t[3], transactionsRoot: t[4], receiptsRoot: t[5], logsBloom: t[6], difficulty: q(t[7]),
    number: t[8], gasLimit: t[9], gasUsed: t[10], timestamp: t[11], extraData: t[12], mixHash: t[13], nonce: t[14], baseFeePerGas: q(t[15]),
    withdrawalsRoot: t[16], blobGasUsed: q(t[17]), excessBlobGas: q(t[18]), parentBeaconBlockRoot: t[19], requestsHash: t[20], hash: live.blockHash };
}
function setup(flags = {}) {
  const g = genesis(), i = input(), generic = '0x60006000', genericHash = ethers.keccak256(generic);
  i.source.commandJournal.codeHash=genericHash;i.source.membershipJournal.codeHash=genericHash;
  if(flags.models)i.dexes[0].configurations=[{profile:'EXPOSED',coreVersion:H(777),configuration:{modelId:H(100),fee:500,commissionBps:1000,hedgeCriticalBps:0,hedgeAdjustCooldown:0}}];
  if(flags.autoCore)delete i.dexes[0].configurations[0].coreVersion;
  const p = prepareNetwork({ genesis: g, input: i }), h = header();
  const runtimes = ['0x600100', '0x600200', '0x600300', '0x600400', '0x600500'];
  g.codeIdentity = build(['factory', 'npm', 'router', 'safeProxy', 'singleton'].map((role, i) => ({ role, code: runtimes[i] })));
  const code = new Map(), singleton = A(1001);
  for (const s of p.suites) { code.set(s.bindings.uniswapFactory.toLowerCase(), runtimes[0]);code.set(s.bindings.positionManager.toLowerCase(), runtimes[1]);code.set(s.bindings.swapRouter.toLowerCase(), runtimes[2]); }
  code.set(p.config.companySafe.toLowerCase(), runtimes[3]);code.set(singleton.toLowerCase(), runtimes[4]);
  const abis = Object.fromEntries(g.roles.filter(r => r.abi).map(r => [r.name, r.abi]));
  abis.GovernanceNetworkAdmissions = [
    `function proveComponent(${STATE} state,${certType} c,bytes[] proof)`, `function proveCode(${STATE} state,bytes runtime,bytes32 rule)`,
    `function proveRuntime(${STATE} state)`, `function proveSuiteHandoff(${STATE} s,address component,address caller,bytes32 protocol,address registry,bytes[] proof)`,
    `function proveSafe(${STATE} p,bytes runtime,bytes32 rule,bytes[] storageProof,${STATE} s,bytes singletonRuntime,bytes32 singletonRule)`,
    `function prepareNetwork(${configType} c,${componentsType} n,address coordinator,${STATE} s,bytes[] proof,${STATE} exporter) returns(bytes32)`,
    `function prepareModel(bytes32 cert,${TYPES[9][0]} model,${bindingsType} b,address program,bytes32 hash) returns(address)`,
  ];
  abis.CanonicalComponentProof=abis.GovernanceNetworkAdmissions.filter(f=>f.startsWith('function prove'));
  abis.CompanyRemoteFamilyPolicy=[`function proveNativePlanFamily(bytes32, ${TYPES[9][0]}, ${bindingsType})`];
  abis.RemoteFamilyMirrorConstructor=['function proveFutureComponent(bytes32,bytes,bytes,bytes32,address,bytes32,bytes32[]) returns(address)',
    'function proveNativeTemplates(bytes32[3],bytes32[])',`function proveNativeDossier(bytes32,uint8,${STATE},bytes[])`];
  abis.GovernanceNetworkAdmissions=abis.GovernanceNetworkAdmissions.filter(f=>!f.startsWith('function prove'));
  const addresses = { networkAdmissions: A(2001), networkPolicies: A(2010), stateVerifier: A(2002), finalityStore: A(2003), componentProof: A(2004), codeIdentity: A(2005), admissions: A(2006),
    mirrorDeployer:A(2007),commandJournal:p.config.sourceCommandJournal,checkpointJournal:p.config.sourceMembershipJournal,
    governance:p.config.sourceGovernance,catalogue:p.config.sourceCatalogue,gateway:p.config.sourceGateway };
  const names = { networkAdmissions: 'GovernanceNetworkAdmissions', networkPolicies: 'GovernanceNetworkPolicyBook', stateVerifier: 'FinalizedStateProofVerifier', finalityStore: 'CanonicalFinalityStore', componentProof: 'CanonicalComponentProof', codeIdentity: 'ReceivedCodeIdentity', admissions: 'GovernanceAdmissionRegistry',
    mirrorDeployer:'RemoteMirrorDeployer',commandJournal:'GovernanceCommandJournal',checkpointJournal:'GovernanceCheckpointJournal',governance:'TechnicalGovernance',catalogue:'PoolCatalogue',gateway:'GovernanceChainGateway' };
  const manifest = { schemaVersion: 1, chainId: 42161, deploymentBlock: 1, contracts: Object.fromEntries(Object.keys(addresses).map(k => [k, { name: names[k], address: addresses[k], codeHash: genericHash }])) };
  const values = new Map(), certs = new Map();
  for (const c of p.certificates.concat(p.suites.flatMap(s => Object.values(s.certificates)))) {
    if (['PORTABLE_LIBRARIES', 'PROTECTED_TEMPLATES'].some(r => c.role === ethers.encodeBytes32String(r))) continue;
    certs.set(c.component.toLowerCase(), c);
    values.set(p.config.componentDeployer.toLowerCase() + '/' + slot(ethers.zeroPadValue(c.component, 32)), BigInt(digest(['bytes32', 'address', 'bytes32', 'bytes32'], [c.role, c.component, c.prefixHash, ethers.keccak256(c.arguments)])));
  }
  const handoffs = new Map();
  for (const s of p.suites) for (const c of [s.certificates.factory, s.certificates.validator]) {
    handoffs.set(c.component.toLowerCase(), s);
    values.set(p.config.componentDeployer.toLowerCase() + '/' + slot(digest(['string', 'address'], ['HANDOFF_V1', c.component])), BigInt(digest(['bytes32', 'address', 'bytes32', 'address'], [c.role, p.coordinator, s.protocolId, p.coordinator])));
  }
  values.set(p.coordinator.toLowerCase() + '/' + slot(p.networkKey), BigInt(p.packageCommitment));
  values.set(p.config.companySafe.toLowerCase() + '/' + H(0), BigInt(singleton));
  const counts = { accounts: 0, slots: 0, sends: 0, proofs: 0, simulations: 0 }, contracts = new Map();
  const method = name => ({ staticCall: async () => { counts.simulations++;if (flags.rejectModule) throw Error('module rejected');return true; } });
  const module = {
    verifier: async () => addresses.stateVerifier, finalityStore: async () => addresses.finalityStore, componentProof: async () => addresses.componentProof,
    codeIdentity: async () => addresses.codeIdentity, admissions: async () => addresses.admissions, catalogue: async () => p.config.sourceCatalogue,
    commandJournal: async () => p.config.sourceCommandJournal, membershipJournal: async () => p.config.sourceMembershipJournal, homeNetwork: async () => p.config.sourceNetwork,
    mirrorDeployer:async()=>addresses.mirrorDeployer,policyBook:async()=>addresses.networkPolicies,
    transports: async () => [p.config.ccipRouter,p.config.homeConsensusPolicyHash],resourcePolicies:async()=>!flags.noPolicy&&!flags.noResources,
    component: async (_chain, at) => { const c = certs.get(at.toLowerCase());return flags.received && c ? [c.role, c.prefixHash, c.arguments, h.hash, p.config.componentDeployer] : [ZH, ZH, '0x', ZH, Z]; },
    receivedCode: async (_chain, at) => {
      const role = p.suites.some(s => s.bindings.uniswapFactory === at) ? 1 : p.suites.some(s => s.bindings.positionManager === at) ? 2 : 3;
      return flags.received ? [role, ethers.keccak256(code.get(at.toLowerCase())), h.hash] : [0, ZH, ZH];
    },
    receivedSafe: async () => flags.received ? [4, ethers.keccak256(runtimes[3]), h.hash] : [0, ZH, ZH],
    receivedRuntime: async (_chain, at) => flags.received ? [1, ethers.keccak256(code.get(at.toLowerCase()) || generic), h.hash] : [0, ZH, ZH],
    suiteHandoffs: async (_chain, at) => flags.received ? [handoffs.get(at.toLowerCase()).protocolId, p.coordinator, h.hash] : [ZH, Z, ZH],
    network: async () => flags.received ? [p.config, p.components, p.coordinator, genericHash, genericHash, h.hash, true] : [p.config, p.components, Z, ZH, ZH, ZH, false],
    assertNetworkCandidate: async () => true,
  };
  for (const name of ['proveComponent', 'proveCode', 'proveRuntime', 'proveSafe', 'proveSuiteHandoff', 'prepareNetwork', 'prepareModel']) module[name] = method(name);
  contracts.set(addresses.networkAdmissions, module);
  contracts.set(addresses.stateVerifier, {
    roots: async () => addresses.finalityStore,
    account: async s => { counts.accounts++;assert.equal(s.blockHash, h.hash);if (flags.rejectProof) throw Error('real verifier rejects account witness');return [H(0x999), BigInt(h.timestamp)]; },
    storageValue: async (s, key) => { counts.slots++;return [values.get(s.account.toLowerCase() + '/' + key) || 0n, BigInt(h.timestamp)]; },
  });
  contracts.set(addresses.finalityStore, { ethereumOracle: async () => p.config.ethereumStateOracle, policies: async () => flags.noPolicy ? ZH : H(99),
    pinnedClients:async()=>[flags.noClient?Z:A(940),H(941),p.config.network],assertVerifierPolicy:async()=>true,
    IRREVOCABLE_CLIENT_INTERFACE_VERSION:async()=>H(942),finalizedStateRoot: async () => [flags.noRoot ? ZH : h.stateRoot, BigInt(h.timestamp)] });
  const ledger={parent:async()=>addresses.networkAdmissions,admissions:async()=>addresses.admissions,codeIdentity:async()=>addresses.codeIdentity,
    verifier: async () => addresses.stateVerifier, creationRoot: async () => flags.badRoot ? H(123) : g.creationRoot, deployerCodeHash: async () => genericHash};
  for(const name of ['proveComponent','proveCode','proveRuntime','proveSafe','proveSuiteHandoff','component','receivedCode','receivedSafe','receivedRuntime','suiteHandoffs']){
    ledger[name]=module[name];delete module[name];
  }
  contracts.set(addresses.componentProof,ledger);
  contracts.set(addresses.codeIdentity, {
    constitution: async () => flags.badMasks ? H(321) : digest(['bytes32[]', 'tuple(bytes32 normalizedHash,uint32 size,uint32[] offsets,uint8[] lengths,uint8 role)[]'], [g.codeIdentity.ids, g.codeIdentity.rules]),
    assertRawIdentity: async (_runtime, id) => g.codeIdentity.rules[g.codeIdentity.ids.indexOf(id)].role,
  });
  contracts.set(addresses.admissions, { founder: async () => p.config.founder, chains: async () => [flags.noSafe ? Z : p.config.companySafe, p.components.treasury, p.config.network, addresses.stateVerifier, genericHash],
    cores:async()=>flags.autoCore?[0,0,ZH,ZH,ZH]:[8453,0,p.modelCandidates[0].templateRoot,H(999),H(998)],retiredCores:async()=>Boolean(flags.retiredCore),assertPublication:async()=>true});
  contracts.set(addresses.networkPolicies, { parent:async()=>addresses.networkAdmissions,poolConfigurationVerifier:async()=>flags.wrongPoolChecker?A(905):A(904),trustedUsdFeedsRoots: async () => !flags.noFeedRoot, trustedAavePairs: async () => !flags.noAavePair,
    nativeOraclePolicyHash: async () => flags.noNativePolicy ? ethers.ZeroHash : flags.wrongNativePolicy ? ethers.id("different feed") : p.config.nativeOraclePolicyHash,
    sequencerPolicies: async () => [flags.wrongSequencer ? A(8765) : p.settlement.sequencerFeed, !flags.noSequencerPolicy],
    transport: async () => [p.config.ccipRouter, p.config.homeConsensusPolicyHash,
      flags.transportAdapter ? flags.badTransportHash ? H(999) : genericHash : ZH] });
  let mirrorAddress;
  let expectedMirrorKey;
  contracts.set(A(904),{installerPorts:async()=>[flags.port?A(944):Z,flags.port?genericHash:ZH]});
  contracts.set(A(905),{nativeTemplates:async profile=>flags.wrongTemplates?H(432):flags.noTemplates?ZH:g.templates[profile].templateRoot,
    proveNativeTemplates:method('proveNativeTemplates'),nativeDossierProved:async()=>Boolean(flags.dossierReceived),
    proveNativeDossier:method('proveNativeDossier')});
  const mirrorDeployer={companyPolicy:async()=>A(904),mirrorConstructor:async()=>A(905),owner:async()=>addresses.networkAdmissions,admissions:async()=>addresses.admissions,
    mirrors:async key=>{assert.equal(key,expectedMirrorKey);return flags.modelReceived?A(7777):Z;}};
  contracts.set(addresses.mirrorDeployer,mirrorDeployer);contracts.set(addresses.commandJournal,{});contracts.set(addresses.checkpointJournal,{});
  contracts.set(addresses.catalogue,{model:async()=>[{modelId:ZH},false,0],factories:async()=>flags.noFactory?[ZH,0,false,false,false]:[genericHash,1,true,true,false],governedFactories:async()=>true});
  if(flags.models){
    const candidate=p.modelCandidates[0];
    if(!flags.noDossier)values.set(candidate.validator.toLowerCase()+'/'+candidate.nativeDossier.slot,1n);
    contracts.set(candidate.factory,{familyVersion:async()=>ethers.id('LIQUIDHUB_NATIVE_V3_FACTORY_V1')});
    contracts.set(candidate.validator,{economicHash:async()=>H(600),configurationDomain:async()=>H(601)});
    const model={modelId:candidate.modelId,chainId:8453,protocolId:candidate.protocolId,factory:candidate.factory,factoryCodeHash:genericHash,
      validator:candidate.validator,validatorCodeHash:genericHash,templateRoot:candidate.templateRoot,economicHash:H(600),configurationDomain:H(601),technicalFingerprint:ZH,auditDigest:ZH,profile:0};
    model.technicalFingerprint=fingerprint(model);mirrorAddress=A(7777);
    const certificate=digest([configType,componentsType,'address','bytes32','bytes32'],[p.config,p.components,p.coordinator,genericHash,genericHash]);
    expectedMirrorKey=digest(['address','address','address','address','bytes32',TYPES[9][0],bindingsType,'address','bytes32','address','bytes32'],
      [p.config.sourceGovernance,p.config.founder,p.config.sourceCatalogue,p.coordinator,certificate,model,candidate.chainBindings,Z,ZH,flags.port?A(944):Z,flags.port?genericHash:ZH]);
    contracts.set(mirrorAddress,{remoteModelHash:async()=>flags.badMirror?ZH:digest([TYPES[9][0]],[model]),remoteCoordinator:async()=>p.coordinator,networkCertificate:async()=>certificate});
    module.mirrors=async address=>Boolean(flags.modelReceived)&&address===mirrorAddress;
  }
  const source = { getNetwork: async () => ({ chainId: 8453n }), getCode: async at => code.get(at.toLowerCase()) || generic,
    getStorage: async (validator,slot,tag)=>{assert.equal(tag,ethers.toQuantity(h.number));return values.get(validator.toLowerCase()+'/'+slot)||0n;},
    send: async (name, args) => {
      if (name === 'eth_getBlockByHash') return flags.badHeader ? { ...h, stateRoot: H(501) } : h;
      if (name === 'eth_getBlockByNumber') return flags.reorg ? { ...h, hash: H(500) } : h;
      assert.equal(name, 'eth_getProof');counts.proofs++;assert.equal(args[2], ethers.toQuantity(h.number));
      const at = args[0].toLowerCase(), runtime = code.get(at) || generic;
      return { address: args[0], codeHash: ethers.keccak256(runtime), accountProof: ['0xc0'], storageProof: args[1].map(key => ({ key,
        value: ethers.toQuantity(flags.badSlot ? 0n : values.get(at + '/' + ethers.zeroPadValue(key, 32)) || 0n), proof: ['0xc0'] })) };
    }, sendTransaction: () => { counts.sends++;throw Error('forbidden broadcast'); } };
  const destination = { getNetwork: async () => ({ chainId: 42161n }), getBlock: async () => ({ number: 1000, hash: H(1000) }),
    getCode: async () => flags.badManifestCode ? '0x60016000' : generic, sendTransaction: () => { counts.sends++;throw Error('forbidden broadcast'); } };
  const request = { genesis: g, package: p, manifest, blockHash: h.hash };
  if(flags.modelReceived)request.mirrors={[H(100)]:mirrorAddress};
  return { request, deps: { source, destination, abis, contract: at => { const value = contracts.get(ethers.getAddress(at));if (!value) throw Error('unexpected contract ' + at);return value; } }, counts, values, contracts, module, h, addresses };
}
test('collects fixed-block MPT witnesses, verifies every value on Arbitrum and prepares typed reception only', async () => {
  const f = setup(), r = await collect(f.request, f.deps);
  assert.equal(r.status, 'prepared-proofs-verified');assert.equal(r.transactionExecution, 'not-submitted');assert.equal(r.networkBroadcast, false);
  assert.equal(r.sourceBlockHash, f.h.hash);assert.equal(r.sourceExecutionHeader, live.executionHeader);
  assert(r.jobs.some(j => j.method === 'proveSafe'));assert(r.jobs.some(j => j.method === 'proveSuiteHandoff'));
  assert(r.jobs.filter(j=>j.method.startsWith('prove')).every(j=>j.transaction.to===f.addresses.componentProof));
  assert(r.jobs.some(j => j.method === 'prepareNetwork' && j.simulation === 'not-run-dependent-state'));
  assert.equal(r.network.publication.action, 13);assert(f.counts.accounts > 8);assert(f.counts.slots > 15);assert(f.counts.simulations > 15);assert.equal(f.counts.sends, 0);
  assert(f.counts.proofs < 20, 'proofs are batched and cached rather than fetched per constructor slot');
});
test('reception already persisted is reported separately and causes no additional proof transaction to be required', async () => {
  const f = setup({ received: true }), r = await collect(f.request, f.deps);
  assert.equal(r.status, 'received');assert.equal(r.network.status, 'received-and-installed');assert.equal(r.network.publication, null);
  assert(r.jobs.every(j => j.status === 'received'));assert.equal(f.counts.simulations, 0);assert.equal(f.counts.sends, 0);
});
test('future transport adapter needs a matching finalized runtime proof before network reception', async () => {
  const f = setup({ transportAdapter: true }), r = await collect(f.request, f.deps);
  assert(r.jobs.some(j => j.id.startsWith('runtime/transport/') && j.method === 'proveRuntime'));
  assert.equal(f.counts.sends, 0);
  const bad = setup({ transportAdapter: true, badTransportHash: true });
  await assert.rejects(collect(bad.request, bad.deps), /Safe-pinned adapter/);
  assert.equal(bad.counts.sends, 0);
});
test('the first proof client uses counterfactual components before any remote root or mirror', async () => {
  let f = setup({ noSafe: true }), r = await collect(f.request, f.deps);
  assert.equal(r.status, 'awaiting-initial-safe-registration');assert.equal(f.counts.proofs, 0);
  f = setup({ noPolicy: true,noTemplates:true });r = await collect({...f.request,blockHash:undefined},{...f.deps,source:undefined});assert.equal(r.status, 'awaiting-governed-network-policy');
  assert.equal(r.publications.length,1);assert.equal(r.publications[0].action,19);assert.equal(f.counts.proofs,0);
  assert.equal(r.futureConstruction.certificate,ethers.keccak256(r.futureConstruction.configuration));
  assert.equal(r.futureConstruction.templateReception.status,'prepared');
  const templateInterface=new ethers.Interface(f.deps.abis.RemoteFamilyMirrorConstructor);
  const [recorded]=templateInterface.decodeFunctionData('proveNativeTemplates',r.futureConstruction.templateReception.transaction.data);
  assert.deepEqual([...recorded],f.request.genesis.templates.map(t=>t.templateRoot));
  assert.equal(r.futureConstruction.receiver.action,13);
  const roles=new Set(r.futureConstruction.components.map(j=>ethers.decodeBytes32String(templateInterface.decodeFunctionData('proveFutureComponent',j.data)[0])));
  assert.deepEqual(roles,new Set(['REMOTE_COORDINATOR','STATE_VERIFIER','CHECKPOINT_JOURNAL','V3_FACTORY','V3_VALIDATOR']));
  assert(r.futureConstruction.components.every(c=>c.to===A(905)));
  f=setup({noPolicy:true,noClient:true});r=await collect(f.request,f.deps);
  assert.equal(r.futureConstruction,undefined);assert.equal(r.publications.length,0);
});
test('native dossier prepares an unsigned source readback, then an irrevocable exact proof for Arbitrum',async()=>{
  let f=setup({received:true,models:true,noDossier:true}),r=await collect(f.request,f.deps);
  const candidate=f.request.package.modelCandidates[0];
  assert.deepEqual(r.models[0].nativeDossier,{status:'awaiting-finalized-source-dossier',source:candidate.nativeDossier});
  const abi=new ethers.Interface(['function recordDossier(bytes,uint8)']);
  const [raw,profile]=abi.decodeFunctionData('recordDossier',candidate.nativeDossier.transaction.data);
  assert.equal(raw,candidate.configuration.configuration);assert.equal(profile,0n);
  assert.equal(f.counts.sends,0);
  f=setup({received:true,models:true});r=await collect(f.request,f.deps);
  const readback=r.models[0].nativeDossier;
  assert.equal(readback.status,'prepared');assert.equal(readback.transaction.to,A(905));
  assert.equal(r.jobs[0].method,'proveNativeDossier');assert.deepEqual(r.jobs[0].dependsOn,[]);
  const proofInterface=new ethers.Interface(f.deps.abis.RemoteFamilyMirrorConstructor);
  const [hash,kind,state]=proofInterface.decodeFunctionData('proveNativeDossier',readback.transaction.data);
  assert.equal(hash,candidate.configuration.configurationHash);assert.equal(kind,0n);
  assert.equal(state.account,candidate.validator);assert.equal(state.blockHash,f.h.hash);assert.equal(f.counts.sends,0);
  f=setup({received:true,models:true,dossierReceived:true});r=await collect(f.request,f.deps);
  assert.equal(r.models[0].nativeDossier.status,'received');assert.equal(r.models[0].nativeDossier.transaction,undefined);
  f=setup({wrongTemplates:true});await assert.rejects(collect(f.request,f.deps),/native profile roots differ/);
});
test('a later native pool under an existing model can collect its own configuration receipt',async()=>{
  const f=setup({received:true,models:true,modelReceived:true,dossierReceived:true});
  const candidate=f.request.package.modelCandidates[0],vi=new ethers.Interface(f.deps.abis.UniswapV3SuiteValidator);
  const tuple=vi.getFunction('economicHash').inputs[0],old=coder.decode([tuple],candidate.configuration.configuration)[0].toArray();
  old[1]=1000;
  const configuration=coder.encode([tuple],[old]),configurationHash=ethers.keccak256(configuration);
  f.request.dossiers=[{factory:candidate.factory,validator:candidate.validator,configuration,
    request:{chainId:8453,modelId:candidate.modelId,configurationHash,economicHash:H(600)}}];
  const r=await collect(f.request,f.deps);
  assert.notEqual(configurationHash,candidate.configuration.configurationHash);
  assert.equal(r.models[0].additionalDossiers[0].configurationHash,configurationHash);
  f.request.dossiers[0].validator=A(999);
  await assert.rejects(collect(f.request,f.deps),/differs from the exact native model/);
  assert.equal(f.counts.sends,0);
});
test('a missing resource policy still collects the independent destination family proof',async()=>{
  const f=setup({noResources:true,received:true,models:true}),r=await collect(f.request,f.deps);
  assert(r.publications.some(p=>p.action===20));assert(r.models[0].planFamilyProof);
  assert.equal(r.jobs.find(j=>j.method==='prepareModel').simulation,'not-run-dependent-state');
});
test('preparation requires the planning verifier of the received mirror deployer', async () => {
  const f=setup({wrongPoolChecker:true});
  await assert.rejects(collect(f.request,f.deps),/bindings/);
  assert.equal(f.counts.proofs,0);
});
test('unapproved remote oracle mode, USD feeds and Aave custody stop preparation before proof RPCs', async () => {
  for (const flag of ['noSequencerPolicy', 'noNativePolicy', 'noFeedRoot', 'noAavePair']) {
    const f = setup({ [flag]: true }), r = await collect(f.request, f.deps);
    assert.equal(r.status, 'awaiting-independent-resource-registration');
    assert.equal(r.jobs.length, 0);assert.equal(f.counts.proofs, 0);assert.equal(f.counts.sends, 0);
    assert(r.prerequisites.some(x => x.includes(flag === 'noFeedRoot' ? 'USD feed root' : flag === 'noAavePair' ? 'Aave custody pair' : flag === 'noNativePolicy' ? 'native/USD feed' : 'sequencer feed policy')));
  }
  const wrongNative = setup({wrongNativePolicy:true});
  await assert.rejects(collect(wrongNative.request,wrongNative.deps),/Safe-pinned native oracle/);
  assert.equal(wrongNative.counts.proofs,0);
  const wrong=setup({wrongSequencer:true});
  await assert.rejects(collect(wrong.request,wrong.deps),/Safe-pinned chain policy/);
  assert.equal(wrong.counts.proofs,0);
});
test('unknown finality, wrong root/masks/header, RPC proof lies and verifier rejection fail closed', async () => {
  for (const [flag, pattern] of [['noRoot', /finalized source root/], ['badRoot', /creation-root/], ['badMasks', /code masks/], ['badHeader', /execution header/],
    ['badSlot', /committed storage value/], ['rejectProof', /rejects account/], ['badManifestCode', /runtime mismatch/], ['reorg', /reference changed/]]) {
    const f = setup({ [flag]: true });await assert.rejects(collect(f.request, f.deps), pattern, flag);
  }
});
test('only genesis compiler masks choose identities; candidate masks and unreceived runtimes are not accepted', () => {
  const ids = build(['factory', 'npm', 'router', 'safeProxy', 'singleton'].map((role, i) => ({ role, code: '0x60' + (i + 1).toString(16).padStart(2, '0') + '00' })));
  assert.equal(selectRule('0x600100', 1, ids), ids.ids[0]);assert.throws(() => selectRule('0x600900', 1, ids), /does not match/);
  assert.throws(() => boundNodes([]), /MPT proof/);assert.throws(() => boundNodes(Array(65).fill('0xc0')), /MPT proof/);
});
test('proof cache is bounded and deduplicates identical immutable reads', async () => {
  const c = new ReadCache(1, 100);let called = 0;
  assert.equal(await c.get('same', async () => ++called), 1);assert.equal(await c.get('same', async () => ++called), 1);assert.equal(called, 1);
  await assert.rejects(c.get('other', async () => 2), /request limit/);
});
test('source model preparation never guesses a Mirror address from a nonpersistent eth_call',async()=>{
  const f=setup({received:true,models:true}),r=await collect(f.request,f.deps);
  assert.equal(r.models[0].status,'prepared-awaiting-model-receipt');
  assert.equal(r.models[0].publication,undefined);assert.equal(r.models[0].mirror,undefined);
  assert.equal(r.models[0].planFamilyProof.to,A(904));
  assert.equal(r.models[0].planFamilyProof.data.slice(0,10),new ethers.Interface(f.deps.abis.CompanyRemoteFamilyPolicy).getFunction('proveNativePlanFamily').selector);
  assert(r.jobs.some(j=>j.method==='prepareModel'&&j.status==='prepared'&&j.simulation==='eth-call-accepted'));
});
test('a received Mirror prepares company Safe publication and never a model ballot',async()=>{
  const f=setup({received:true,models:true,modelReceived:true,port:true});delete f.request.mirrors;
  const r=await collect(f.request,f.deps);
  assert.equal(r.models[0].status,'company-model-approval-required');assert.equal(r.models[0].companyTransactions.length,1);
  assert.equal(r.models[0].wrappedModel.factory,r.models[0].mirror);assert.equal(r.models[0].wrappedModel.validator,r.models[0].mirror);
  assert(r.jobs.some(j=>j.method==='prepareModel'&&j.status==='received'));assert.equal(f.counts.sends,0);
  f.contracts.get(f.addresses.catalogue).model=async()=>[r.models[0].wrappedModel,true,1];
  const again=await collect(f.request,f.deps);assert.equal(again.models[0].status,'model-already-admitted');assert.equal(again.models[0].publication,null);
  for(const flag of ['badMirror']){const bad=setup({received:true,models:true,modelReceived:true,[flag]:true});await assert.rejects(collect(bad.request,bad.deps),/mirror/);}
});
test('company model publication does not require a core vote',async()=>{
  const f=setup({received:true,models:true,modelReceived:true,autoCore:true}),r=await collect(f.request,f.deps);
  assert.equal(r.models[0].status,'company-model-approval-required');assert.equal(r.models[0].companyTransactions.length,1);
  assert.equal(r.models[0].publication,undefined);assert.equal(r.models[0].corePublication,undefined);
});
test('missing factory publication is prepared for Safe before the model publication',async()=>{
  const f=setup({received:true,models:true,modelReceived:true,noFactory:true}),r=await collect(f.request,f.deps);
  assert.equal(r.models[0].status,'company-model-approval-required');assert.equal(r.models[0].companyTransactions.length,2);
  assert.equal(r.models[0].publication,undefined);assert.equal(r.models[0].factoryPublication,undefined);
});

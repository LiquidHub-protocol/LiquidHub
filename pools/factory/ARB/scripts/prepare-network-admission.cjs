#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { ethers, commissionBps } = require('../contract_commands');
const { inspectGenesis, SCHEMA, genericPrediction, saltFor } = require('./prepare-remote-network.cjs');
const { prepareSourceDossier, prepareNativeTemplates, prepareDossierProof } = require('./prepare-native-dossier.cjs');
const { executionRlp } = require('../../../governance/ARB/scripts/prepare-ethereum-finality.cjs');
const { preparePublication, TYPES } = require('../../../governance/ARB/scripts/prepare-catalogue-publication.cjs');
const coder = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress, ZH = ethers.ZeroHash;
const RULE = 'tuple(bytes32 normalizedHash,uint32 size,uint32[] offsets,uint8[] lengths,uint8 role)';
const json = v => JSON.parse(JSON.stringify(v, (_, x) => typeof x === 'bigint' ? x.toString() : x));
const eq = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();
const digest = (types, values) => ethers.keccak256(coder.encode(types, values));
const address = (x, label) => { if (!ethers.isAddress(x) || eq(x, ZERO)) throw Error(`Invalid ${label}`);return ethers.getAddress(x); };
const hash = (x, label) => { if (!ethers.isHexString(x, 32) || x === ZH) throw Error(`Invalid ${label}`);return x.toLowerCase(); };
const word = x => ethers.zeroPadValue(ethers.toBeHex(BigInt(x)), 32);
const field = (row, name, index) => row?.[name] ?? row?.[index];

function loadAbis(genesis, supplied = {}) {
  const result = {};
  for (const file of [path.resolve(__dirname, '../abi.json'), path.resolve(__dirname, '../../../governance/ARB/abi.json')]) {
    if (fs.existsSync(file)) Object.assign(result, JSON.parse(fs.readFileSync(file, 'utf8')));
  }
  for (const r of genesis.roles || []) if (r.name && r.abi) result[r.name] = r.abi;
  Object.assign(result, supplied);
  for (const name of ['GovernanceNetworkAdmissions', 'CanonicalComponentProof', 'ReceivedCodeIdentity', 'FinalizedStateProofVerifier',
    'CanonicalFinalityStore', 'GovernanceAdmissionRegistry', 'GovernanceRemoteFamilyMirror', 'RemoteFamilyMirrorConstructor', 'CompanyRemoteFamilyPolicy', 'PoolCatalogue', 'RemoteMirrorDeployer', 'GovernanceCommandJournal']) {
    if (result[name]) continue;
    for (const base of [path.resolve(__dirname, '../out'), path.resolve(__dirname, '../../../governance/ARB/out')]) {
      const file = path.join(base, `${name}.sol`, `${name}.json`);
      if (fs.existsSync(file)) { result[name] = JSON.parse(fs.readFileSync(file, 'utf8')).abi;break; }
    }
  }
  return result;
}
function normalizeRule(rule) {
  return { normalizedHash: hash(rule.normalizedHash, 'received normalized code hash'), size: Number(rule.size),
    offsets: rule.offsets.map(Number), lengths: rule.lengths.map(Number), role: Number(rule.role) };
}
function selectRule(runtime, role, identity) {
  if (!ethers.isHexString(runtime) || runtime === '0x' || !identity?.ids?.length || identity.ids.length !== identity.rules?.length) throw Error('Independent genesis code identities required');
  const matched = [];
  identity.rules.forEach((raw, i) => {
    const r = normalizeRule(raw);
    if (r.role !== role || ethers.dataLength(runtime) !== r.size || r.offsets.length !== r.lengths.length) return;
    const bytes = Uint8Array.from(ethers.getBytes(runtime));let end = 0;
    for (let j = 0; j < r.offsets.length; j++) {
      const start = r.offsets[j], length = r.lengths[j];
      if (!Number.isSafeInteger(start) || !Number.isSafeInteger(length) || start < end || length < 1 || length > 32 || start + length > bytes.length) throw Error('Invalid received compiler code mask');
      bytes.fill(0, start, start + length);end = start + length;
    }
    if (ethers.keccak256(bytes) === r.normalizedHash) {
      const expected = digest(['uint8', 'bytes32', 'uint32', 'uint32[]', 'uint8[]'], [r.role, r.normalizedHash, r.size, r.offsets, r.lengths]);
      if (identity.ids[i] !== expected) throw Error('Received code identity ID mismatch');matched.push(expected);
    }
  });
  if (!matched.length) throw Error(`Source runtime does not match a received genesis code family for role ${role}`);
  return matched.sort()[0];
}
function boundNodes(nodes) {
  if (!Array.isArray(nodes) || nodes.length === 0 || nodes.length > 64) throw Error('Missing or oversized MPT proof');
  let bytes = 0;
  for (const item of nodes) { if (!ethers.isHexString(item) || ethers.dataLength(item) > 65536) throw Error('Invalid MPT node');bytes += ethers.dataLength(item); }
  if (bytes > 131072) throw Error('MPT proof exceeds the on-chain verifier bound');
  return nodes;
}
class ReadCache {
  constructor(limit = 512, maxBytes = 16 * 1024 * 1024) { this.limit = limit;this.maxBytes = maxBytes;this.bytes = 0;this.items = new Map();this.requests = 0;this.hits = 0; }
  async get(key, work) {
    if (this.items.has(key)) { this.hits++;return this.items.get(key); }
    if (this.items.size >= this.limit) throw Error('Bounded proof request limit reached');
    this.requests++;const value = await work(), size = Buffer.byteLength(JSON.stringify(json(value)));
    if (size > 4 * 1024 * 1024 || this.bytes + size > this.maxBytes) throw Error('Bounded proof cache size exceeded');
    this.bytes += size;this.items.set(key, value);return value;
  }
}
function validatePackage(genesis, sourcePackage, g) {
  if (sourcePackage?.schema !== SCHEMA || !sourcePackage.config || !sourcePackage.components || !Array.isArray(sourcePackage.certificates)) throw Error('Use the complete public source package');
  const cfg = sourcePackage.config, row = g.roles.get('REMOTE_COORDINATOR'), ci = new ethers.Interface(row.abi);
  if (!eq(cfg.settlementUsdFeed, sourcePackage.components.settlementUsdFeed) || !ethers.isAddress(cfg.settlementUsdFeed)
    || eq(cfg.settlementUsdFeed, ZERO)) throw Error('Settlement/USD wrapper differs from the coordinator configuration');
  if (Number(cfg.chainId) === 42161 || Number(cfg.sourceChainId) !== 42161 || cfg.creationRoot !== g.root) throw Error('Source package/creation root mismatch');
  const value = digest([ci.deploy.inputs[0], ci.getFunction('initialize').inputs[0]], [cfg, sourcePackage.components]);
  if (value !== sourcePackage.packageCommitment) throw Error('Source package commitment mismatch');
  if (genericPrediction(cfg.componentDeployer, row, ci.encodeDeploy([cfg]), saltFor('REMOTE_COORDINATOR')).address !== sourcePackage.coordinator) throw Error('Source Coordinator address/constructor mismatch');
  const key = digest(['bytes32', 'uint256', 'bytes32', 'address'], [ethers.id('LIQUIDHUB_REMOTE_NETWORK_V1'), cfg.chainId, cfg.network, sourcePackage.coordinator]);
  if (key !== sourcePackage.networkKey) throw Error('Source package storage key mismatch');
  return { ci, value, key };
}
function fingerprint(p) {
  return digest(['uint256', 'bytes32', 'bytes32', 'bytes32', 'bytes32', 'bytes32', 'bytes32', 'uint8'],
    [p.chainId, p.protocolId, p.factoryCodeHash, p.validatorCodeHash, p.templateRoot, p.economicHash, p.configurationDomain, p.profile]);
}

async function collect(config, dependencies) {
  const { source, destination } = dependencies;
  if (!destination) throw Error('A read-only Arbitrum provider is required');
  const { genesis, manifest } = config, sourcePackage = config.package;
  const g = inspectGenesis(genesis), pkg = validatePackage(genesis, sourcePackage, g), cfg = sourcePackage.config;
  if (manifest?.schemaVersion !== 1 || manifest.chainId !== 42161) throw Error('A received Arbitrum governance manifest is required');
  if ((await destination.getNetwork()).chainId !== 42161n) throw Error('Source or destination chain mismatch');
  const abis = loadAbis(genesis, dependencies.abis), contract = dependencies.contract || ((at, name, provider) => {
    if (!abis[name]) throw Error(`Current compiled ABI missing: ${name}`);return new ethers.Contract(at, abis[name], provider);
  });
  const ref = await destination.getBlock('latest');
  if (!ref?.hash || !Number.isSafeInteger(ref.number)) throw Error('Canonical Arbitrum reference block missing');
  const at = { blockTag: ref.number }, cache = new ReadCache(), jobs = [], reads = [], blocked = [];
  const interfaces = new Map();
  const iface = name => { if (!interfaces.has(name)) { if (!abis[name]) throw Error(`Current compiled ABI missing: ${name}`);interfaces.set(name, new ethers.Interface(abis[name])); }return interfaces.get(name); };
  async function entry(key, name) {
    const e = manifest.contracts?.[key];
    if (e?.name !== name || !ethers.isAddress(e.address) || !ethers.isHexString(e.codeHash, 32)) throw Error(`Received manifest lacks ${key}`);
    const code = await cache.get(`arb-code/${e.address}`, () => destination.getCode(e.address, ref.number));
    if (code === '0x' || !eq(ethers.keccak256(code), e.codeHash)) throw Error(`Received Arbitrum runtime mismatch: ${key}`);
    return contract(e.address, name, destination);
  }
  const module = await entry('networkAdmissions', 'GovernanceNetworkAdmissions');
  const verifier = await entry('stateVerifier', 'FinalizedStateProofVerifier');
  const roots = await entry('finalityStore', 'CanonicalFinalityStore');
  const componentProof = await entry('componentProof', 'CanonicalComponentProof');
  const identity = await entry('codeIdentity', 'ReceivedCodeIdentity');
  const admissions = await entry('admissions', 'GovernanceAdmissionRegistry');
  const policies = await entry('networkPolicies', 'GovernanceNetworkPolicyBook');
  const catalogue = await entry('catalogue', 'PoolCatalogue');
  const mirrorDeployer = await entry('mirrorDeployer', 'RemoteMirrorDeployer');
  await entry('commandJournal', 'GovernanceCommandJournal');
  await entry('checkpointJournal', 'GovernanceCheckpointJournal');
  const moduleAddress = address(manifest.contracts.networkAdmissions.address, 'network admissions');
  const bindings = [
    [await module.verifier(at), manifest.contracts.stateVerifier.address], [await module.finalityStore(at), manifest.contracts.finalityStore.address],
    [await module.policyBook(at), manifest.contracts.networkPolicies.address],
    [await policies.parent(at), moduleAddress], [await policies.poolConfigurationVerifier(at), await mirrorDeployer.companyPolicy(at)],
    [await module.componentProof(at), manifest.contracts.componentProof.address], [await module.codeIdentity(at), manifest.contracts.codeIdentity.address],
    [await module.admissions(at), manifest.contracts.admissions.address], [await module.catalogue(at), cfg.sourceCatalogue],
    [await module.commandJournal(at), cfg.sourceCommandJournal], [await module.membershipJournal(at), cfg.sourceMembershipJournal],
    [await verifier.roots(at), manifest.contracts.finalityStore.address], [await componentProof.verifier(at), manifest.contracts.stateVerifier.address],
    [await roots.ethereumOracle(at), cfg.ethereumStateOracle], [await admissions.founder(at), cfg.founder],
    [await componentProof.parent(at), moduleAddress], [await componentProof.admissions(at), manifest.contracts.admissions.address],
    [await componentProof.codeIdentity(at), manifest.contracts.codeIdentity.address],
    [await module.mirrorDeployer(at), manifest.contracts.mirrorDeployer.address], [await mirrorDeployer.owner(at), moduleAddress],
    [await mirrorDeployer.admissions(at), manifest.contracts.admissions.address],
  ];
  if (bindings.some(([x, y]) => !eq(x, y)) || await componentProof.creationRoot(at) !== g.root || await module.homeNetwork(at) !== cfg.sourceNetwork) throw Error('Manifest governance/module/creation-root bindings mismatch');
  if (!eq(manifest.contracts.commandJournal.address, cfg.sourceCommandJournal) || !eq(manifest.contracts.commandJournal.codeHash, cfg.sourceCommandJournalCodeHash)
    || !eq(manifest.contracts.checkpointJournal.address, cfg.sourceMembershipJournal) || !eq(manifest.contracts.checkpointJournal.codeHash, cfg.sourceMembershipJournalCodeHash)
    || !eq(manifest.contracts.governance?.address, cfg.sourceGovernance) || !eq(manifest.contracts.catalogue?.address, cfg.sourceCatalogue)
    || !eq(manifest.contracts.gateway?.address, cfg.sourceGateway)) throw Error('Source configuration differs from received Arbitrum command/governance bindings');
  if (!genesis.codeIdentity?.ids?.length || genesis.codeIdentity.ids.length !== genesis.codeIdentity.rules?.length) throw Error('Independent genesis code identities required');
  const constitution = digest(['bytes32[]', RULE + '[]'], [genesis.codeIdentity.ids, genesis.codeIdentity.rules.map(normalizeRule)]);
  if (await identity.constitution(at) !== constitution) throw Error('Genesis code masks differ from the independently received Arbitrum constitution');
  const chain = await admissions.chains(cfg.chainId, at);
  if (eq(field(chain, 'companySafe', 0), ZERO)) {
    return json({ schema: 'liquidhub.network-admission.v1', chainId: 42161, status: 'awaiting-initial-safe-registration', networkBroadcast: false,
      prerequisites: ['The founder registers this chain’s economic Safe once. No per-pool company approval is required.'], jobs: [] });
  }
  if (!eq(field(chain, 'companySafe', 0), cfg.companySafe) || !eq(field(chain, 'treasury', 1), sourcePackage.components.treasury)
    || field(chain, 'network', 2) !== cfg.network || !eq(field(chain, 'stateVerifier', 3), manifest.contracts.stateVerifier.address)) throw Error('Package differs from the registered company Safe/network');
  const independentTrust = new Set();
  const oracleMode = await policies.sequencerPolicies(cfg.chainId, at);
  if (!field(oracleMode, 'recorded', 1)) independentTrust.add('Safe registration of the target-chain sequencer feed policy (zero only for a chain without a sequencer)');
  else if (!eq(field(oracleMode, 'feed', 0), sourcePackage.settlement.sequencerFeed)) throw Error('Received native/USD sequencer differs from the Safe-pinned chain policy');
  const pinnedNative = await policies.nativeOraclePolicyHash(cfg.chainId, at);
  const expectedNative = digest(['address','address','address','uint256'], [cfg.wrappedNative, sourcePackage.settlement.nativeUsdFeed, sourcePackage.settlement.sequencerFeed, sourcePackage.settlement.nativeOracleGrace]);
  if (expectedNative !== cfg.nativeOraclePolicyHash) throw Error('Native/USD wrapper inputs differ from the proposed network configuration');
  if (pinnedNative === ethers.ZeroHash) independentTrust.add(`Safe registration of native/USD feed ${sourcePackage.settlement.nativeUsdFeed} for ${cfg.wrappedNative} with ${sourcePackage.settlement.nativeOracleGrace} seconds grace`);
  else if (pinnedNative !== expectedNative) throw Error('Native/USD wrapper differs from the Safe-pinned native oracle policy');
  if (!eq(cfg.wrappedNative, cfg.settlementUsdc)) {
    const settlementLeaf = digest(['uint256','address','address','uint32','bytes32'],
      [cfg.chainId,cfg.settlementUsdc,sourcePackage.components.settlementUsdFeed,172800,ethers.encodeBytes32String('USD')]);
    if (!await policies.trustedUsdFeedsRoots(cfg.chainId, settlementLeaf, at)) {
      independentTrust.add(`Safe registration of the settlement/USD wrapper for the Treasury as a USD-feed root ${settlementLeaf}`);
    }
  }
  for (const suite of sourcePackage.suites || []) {
    const a = suite.validatorArguments;
    if (!await policies.trustedUsdFeedsRoots(cfg.chainId, a.usdFeedsRoot, at)) independentTrust.add(`Safe registration of USD feed root ${a.usdFeedsRoot}`);
    if (!eq(a.aaveProvider, ZERO) && !await policies.trustedAavePairs(cfg.chainId,
      digest(['address', 'address'], [a.aaveProvider, a.aavePool]), at)) {
      independentTrust.add(`Safe registration of Aave custody pair ${a.aaveProvider}/${a.aavePool}`);
    }
  }
  if (independentTrust.size) return json({ schema: 'liquidhub.network-admission.v1', chainId: 42161,
    status: 'awaiting-independent-resource-registration', networkBroadcast: false,
    prerequisites: [...independentTrust], jobs: [] });
  const context = await networkPolicies({ module, roots, admissions, cfg, sourcePackage, config, manifest, at, abis });
  const readerAddress=await mirrorDeployer.mirrorConstructor(at);
  const reader=contract(readerAddress,'RemoteFamilyMirrorConstructor',destination);
  const readerInterface=iface('RemoteFamilyMirrorConstructor');
  const templateReception=await prepareNativeTemplates(g.roles.get('PROTECTED_TEMPLATES'),reader,readerAddress,readerInterface,at);
  if (!context.canProve) {
    let futureConstruction;
    if(context.publications.some(p=>p.action===19)){
      const prepare=iface('GovernanceNetworkAdmissions').getFunction('prepareNetwork');
      const preimage=coder.encode(['bytes32',prepare.inputs[0],prepare.inputs[1],'address'],
        [ethers.id('LIQUIDHUB_FUTURE_NETWORK_V2'),cfg,sourcePackage.components,sourcePackage.coordinator]);
      const certificate=ethers.keccak256(preimage),constructorAddress=await mirrorDeployer.mirrorConstructor(at);
      const preparation=[];
      const expected=new Map([['REMOTE_COORDINATOR',sourcePackage.coordinator],['STATE_VERIFIER',cfg.commandVerifier],['CHECKPOINT_JOURNAL',sourcePackage.components.checkpointJournal]]
        .map(([role,account])=>[account.toLowerCase(),role]));
      for(const suite of sourcePackage.suites||[]){
        expected.set(suite.factory.toLowerCase(),'V3_FACTORY');expected.set(suite.validator.toLowerCase(),'V3_VALIDATOR');
      }
      for(const job of sourcePackage.jobs||[]){
        const account=job.expectedAddress?.toLowerCase();
        if(!account||!expected.has(account)||expected.get(account)!==job.role)continue;
        const row=g.roles.get(job.role);
        const suite=(sourcePackage.suites||[]).find(s=>eq(s.factory,job.expectedAddress)||eq(s.validator,job.expectedAddress));
        const call=!suite?g.deployer.parseTransaction(job.transaction):
          new ethers.Interface(g.roles.get('REMOTE_COORDINATOR').abi).parseTransaction(job.transaction);
        const salt=call.args[suite?2:3];
        const scopedSalt=suite?digest(['bytes32','address','bytes32','address','bytes32'],
          [row.role,sourcePackage.coordinator,suite.protocolId,sourcePackage.coordinator,salt]):salt;
        if(!eq(genericPrediction(cfg.componentDeployer,row,job.constructorArguments,scopedSalt).address,account))throw Error('Prospective component construction differs from its committed address');
        expected.delete(account);
        const args=[row.role,row.creationCode,job.constructorArguments,salt,suite?sourcePackage.coordinator:ZERO,suite?suite.protocolId:ZH,row.proof];
        preparation.push({component:job.expectedAddress,to:constructorAddress,value:'0',data:iface('RemoteFamilyMirrorConstructor').encodeFunctionData('proveFutureComponent',args)});
      }
      if(expected.size)throw Error('Missing prospective construction for '+[...expected.values()].join(', '));
      futureConstruction={certificate,configuration:preimage,publication:{to:cfg.sourceCatalogue,value:'0',
        data:iface('PoolCatalogue').encodeFunctionData('publishConfiguration',[preimage])},templateReception,components:preparation,
        receiver:preparePublication({chainId:42161,registry:manifest.contracts.admissions.address,action:13,data:coder.encode(['bytes32'],[certificate])})};
    }
    return json({ schema: 'liquidhub.network-admission.v1', chainId: 42161, status: 'awaiting-governed-network-policy', networkBroadcast: false,
      prerequisites: context.missing, publications: context.publications, futureConstruction,templateReception,jobs: [] });
  }
  if(templateReception.status==='prepared')jobs.push({id:'native-templates/'+g.root,method:'proveNativeTemplates',targetContract:'RemoteFamilyMirrorConstructor',
    status:'prepared',simulation:'eth-call-accepted',dependsOn:[],transaction:templateReception.transaction});
  const blockHash = hash(config.blockHash, 'independently finalized source block hash');
  if (!source) throw Error('A read-only destination-chain RPC is required to collect the finalized source proofs');
  if ((await source.getNetwork()).chainId !== BigInt(cfg.chainId)) throw Error('Source or destination chain mismatch');
  const [stateRoot, finalizedAt] = await roots.finalizedStateRoot(cfg.chainId, cfg.network, blockHash, at);
  if (stateRoot === ZH || BigInt(finalizedAt) === 0n) throw Error('Independent finalized source root unavailable; publish/relay finality first');
  const header = await cache.get('source-header', () => source.send('eth_getBlockByHash', [blockHash, false]));
  if (!header || !eq(header.hash, blockHash) || !eq(header.stateRoot, stateRoot) || !eq(ethers.keccak256(executionRlp(header)), blockHash)
    || BigInt(header.timestamp) !== BigInt(finalizedAt)) throw Error('Source execution header/hash/root differs from independent Arbitrum finality');
  const tag = ethers.toQuantity(header.number);
  async function sourceCode(account) {
    const code = await cache.get(`source-code/${account.toLowerCase()}`, () => source.getCode(account, tag));
    if (!ethers.isHexString(code) || code === '0x') throw Error(`Source contract not deployed at the finalized block: ${account}`);
    return code;
  }
  const accountCache = new Map(), verifiedAccounts = new Set();
  async function account(account, slots = []) {
    account = address(account, 'proof account');const key = account.toLowerCase();
    const known = accountCache.get(key);
    if (known && slots.every(slot => known.proofs.has(word(slot)))) return known;
    const raw = await cache.get(`proof/${key}/${slots.join(',')}`, () => source.send('eth_getProof', [account, slots, tag]));
    if (!raw || !eq(raw.address, account) || !ethers.isHexString(raw.codeHash, 32)) throw Error('RPC proof account mismatch');
    const runtime = await sourceCode(account), codeHash = ethers.keccak256(runtime);
    if (!eq(raw.codeHash, codeHash)) throw Error('RPC proof and source runtime disagree');
    const state = { chainId: String(cfg.chainId), network: cfg.network, blockHash, account, codeHash, accountProof: boundNodes(raw.accountProof) };
    if (!verifiedAccounts.has(key)) { await verifier.account(state, at);verifiedAccounts.add(key); }
    const proofs = new Map();
    for (const row of raw.storageProof || []) {
      const slot = word(row.key);if (proofs.has(slot)) throw Error('Duplicate RPC storage proof');
      proofs.set(slot, { proof: boundNodes(row.proof), value: BigInt(row.value) });
    }
    for (const slot of slots) if (!proofs.has(word(slot))) throw Error('Requested MPT storage proof missing');
    const out = { state, proofs, runtime };accountCache.set(key, out);return out;
  }
  async function storage(proof, slot, expected) {
    const raw = proof.proofs.get(word(slot));if (!raw) throw Error('MPT slot proof missing');
    const [value] = await verifier.storageValue(proof.state, word(slot), raw.proof, at);
    if (BigInt(value) !== raw.value || expected !== undefined && BigInt(value) !== BigInt(expected)) throw Error('Destination verifier rejects the committed storage value');
    return { value: BigInt(value), proof: raw.proof };
  }
  async function addJob(id, method, args, received, canSimulate = true) {
    const proofJob = method.startsWith('prove');
    const target = proofJob ? componentProof : module;
    const targetAddress = proofJob ? manifest.contracts.componentProof.address : moduleAddress;
    const targetName = proofJob ? 'CanonicalComponentProof' : 'GovernanceNetworkAdmissions';
    let simulation = 'not-run-dependent-state';
    if (!received && canSimulate) { await target[method].staticCall(...args, at);simulation = 'eth-call-accepted'; }
    const row = { id, command: (proofJob ? 'component-proofs/' : 'network/') + method, targetContract: targetName, method, args, status: received ? 'received' : 'prepared', simulation,
      dependsOn: jobs.filter(j => j.status !== 'received').map(j => j.id),
      transaction: { to: targetAddress, data: iface(targetName).encodeFunctionData(method, args), value: '0' } };
    jobs.push(row);return row;
  }
  const allCertificates = [...sourcePackage.certificates];
  for (const suite of sourcePackage.suites || []) allCertificates.push(...Object.values(suite.certificates || {}));
  const certificates = new Map();
  for (const c of allCertificates) {
    if (['PORTABLE_LIBRARIES', 'PROTECTED_TEMPLATES'].some(r => c.role === ethers.encodeBytes32String(r))) continue;
    const name = ethers.decodeBytes32String(c.role), row = g.roles.get(name);
    if (!row || row.prefixHash !== c.prefixHash || !ethers.isHexString(c.arguments) || ethers.dataLength(c.arguments) > 16384) throw Error('Source certificate differs from received constructor role');
    address(c.component, 'source component');const old = certificates.get(c.component.toLowerCase());
    if (old && JSON.stringify(old) !== JSON.stringify(c)) throw Error('Conflicting constructor certificates');certificates.set(c.component.toLowerCase(), c);
  }
  for (const [role, expected] of [['REMOTE_COORDINATOR', sourcePackage.coordinator], ['STATE_VERIFIER', cfg.commandVerifier], ['CHECKPOINT_JOURNAL', sourcePackage.components.checkpointJournal]]) {
    if (certificates.get(expected.toLowerCase())?.role !== ethers.encodeBytes32String(role)) throw Error(`Missing mandatory ${role} certificate`);
  }
  const slotForComponent = c => digest(['bytes32', 'uint256'], [ethers.zeroPadValue(c.component, 32), 0]);
  const handoffs = new Map();
  for (const suite of sourcePackage.suites || []) for (const c of [suite.certificates.factory, suite.certificates.validator]) {
    const key = digest(['string', 'address'], ['HANDOFF_V1', c.component]);
    handoffs.set(c.component.toLowerCase(), { certificate: c, suite, slot: digest(['bytes32', 'uint256'], [key, 0]) });
  }
  const deployerSlots = [...new Set([...certificates.values()].map(slotForComponent).concat([...handoffs.values()].map(h => h.slot)))];
  if (deployerSlots.length > 64) throw Error('Too many constructor proofs in one package; split DEX additions');
  const deployed = await account(cfg.componentDeployer, deployerSlots);
  if (deployed.state.codeHash !== await componentProof.deployerCodeHash(at)) throw Error('Source canonical deployer runtime is not the independent Arbitrum reference');
  const receivedComponents = new Set();
  for (const c of certificates.values()) {
    const slot = slotForComponent(c), expected = digest(['bytes32', 'address', 'bytes32', 'bytes32'], [c.role, c.component, c.prefixHash, ethers.keccak256(c.arguments)]);
    const p = await storage(deployed, slot, expected), old = await componentProof.component(cfg.chainId, c.component, at);
    const received = field(old, 'role', 0) === c.role && field(old, 'prefixHash', 1) === c.prefixHash && eq(field(old, 'arguments', 2), c.arguments)
      && field(old, 'blockHash', 3) === blockHash && eq(field(old, 'deployer', 4), cfg.componentDeployer);
    if (received) receivedComponents.add(c.component.toLowerCase());
    await addJob('component/' + c.component, 'proveComponent', [deployed.state, c, p.proof], received);
  }
  const codeReceived = new Set();
  for (const suite of sourcePackage.suites || []) for (const [account_, role] of [[suite.bindings.uniswapFactory, 1], [suite.bindings.positionManager, 2], [suite.bindings.swapRouter, 3]]) {
    const key = `${role}/${account_.toLowerCase()}`;if (codeReceived.has(key)) continue;codeReceived.add(key);
    const p = await account(account_), rule = selectRule(p.runtime, role, genesis.codeIdentity);
    if (Number(await identity.assertRawIdentity(p.runtime, rule, at)) !== role) throw Error('Independent received code role mismatch');
    const old = await componentProof.receivedCode(cfg.chainId, account_, at);
    await addJob('code/' + key, 'proveCode', [p.state, p.runtime, rule], Number(field(old, 'role', 0)) === role && field(old, 'codeHash', 1) === p.state.codeHash && field(old, 'blockHash', 2) === blockHash);
  }
  const safe = await account(cfg.companySafe, [word(0)]), singletonSlot = await storage(safe, word(0));
  if (singletonSlot.value === 0n || singletonSlot.value > (1n << 160n) - 1n) throw Error('Invalid Safe singleton slot');
  const singletonAddress = ethers.getAddress(ethers.zeroPadValue(ethers.toBeHex(singletonSlot.value), 20)), singleton = await account(singletonAddress);
  const proxyRule = selectRule(safe.runtime, 4, genesis.codeIdentity), singletonRule = selectRule(singleton.runtime, 5, genesis.codeIdentity);
  const oldSafe = await componentProof.receivedSafe(cfg.chainId, cfg.companySafe, at);
  await addJob('safe/' + cfg.companySafe, 'proveSafe', [safe.state, safe.runtime, proxyRule, singletonSlot.proof, singleton.state, singleton.runtime, singletonRule],
    Number(field(oldSafe, 'role', 0)) === 4 && field(oldSafe, 'codeHash', 1) === safe.state.codeHash && field(oldSafe, 'blockHash', 2) === blockHash);
  const runtimeAccounts = new Set();
  const transport = await policies.transport(cfg.chainId, at);
  const pinnedTransportHash = field(transport, 'adapterCodeHash', 2) || ZH;
  let transportReceived = true;
  if (!eq(pinnedTransportHash, ZH)) {
    const p = await account(cfg.ccipRouter);
    if (!eq(p.state.codeHash, pinnedTransportHash)) throw Error('Remote transport runtime differs from the Safe-pinned adapter');
    const old = await componentProof.receivedRuntime(cfg.chainId, cfg.ccipRouter, at);
    transportReceived = field(old, 'codeHash', 1) === p.state.codeHash && field(old, 'blockHash', 2) === blockHash;
    await addJob('runtime/transport/' + cfg.ccipRouter, 'proveRuntime', [p.state], transportReceived);
  }
  for (const suite of sourcePackage.suites || []) for (const at_ of [suite.factory, suite.validator, suite.marketRisk]) runtimeAccounts.add(at_);
  for (const candidate of sourcePackage.modelCandidates || []) if (candidate.program && !eq(candidate.program, ZERO)) runtimeAccounts.add(candidate.program);
  for (const at_ of runtimeAccounts) {
    const p = await account(at_), old = await componentProof.receivedRuntime(cfg.chainId, at_, at);
    await addJob('runtime/' + at_, 'proveRuntime', [p.state], field(old, 'codeHash', 1) === p.state.codeHash && field(old, 'blockHash', 2) === blockHash);
  }
  for (const [key, h] of handoffs) {
    const c = h.certificate, expected = digest(['bytes32', 'address', 'bytes32', 'address'], [c.role, sourcePackage.coordinator, h.suite.protocolId, sourcePackage.coordinator]);
    const p = await storage(deployed, h.slot, expected), old = await componentProof.suiteHandoffs(cfg.chainId, c.component, at);
    const received = field(old, 'protocol', 0) === h.suite.protocolId && eq(field(old, 'dependencyRegistry', 1), sourcePackage.coordinator) && field(old, 'blockHash', 2) === blockHash;
    await addJob('handoff/' + key, 'proveSuiteHandoff', [deployed.state, c.component, sourcePackage.coordinator, h.suite.protocolId, sourcePackage.coordinator, p.proof], received, receivedComponents.has(key));
  }
  const coordinatorSlot = digest(['bytes32', 'uint256'], [pkg.key, 0]);
  const coordinator = await account(sourcePackage.coordinator, [coordinatorSlot]), exporter = await account(sourcePackage.components.checkpointJournal);
  const networkProof = await storage(coordinator, coordinatorSlot, pkg.value);
  const prepareFunction = iface('GovernanceNetworkAdmissions').getFunction('prepareNetwork');
  const certificate = digest([prepareFunction.inputs[0], prepareFunction.inputs[1], 'address', 'bytes32', 'bytes32'],
    [cfg, sourcePackage.components, sourcePackage.coordinator, coordinator.state.codeHash, exporter.state.codeHash]);
  const previous = await module.network(certificate, at), present = !eq(field(previous, 'coordinator', 2) || ZERO, ZERO);
  const installed = Boolean(field(previous, 'installed', 6));
  const unchanged = present && field(previous, 'blockHash', 5) === blockHash;
  await addJob('network/' + certificate, 'prepareNetwork', [cfg, sourcePackage.components, sourcePackage.coordinator, coordinator.state, networkProof.proof, exporter.state], unchanged,
    transportReceived && [...certificates.values()].every(c => receivedComponents.has(c.component.toLowerCase())));
  const prospectiveCertificate=digest(['bytes32',prepareFunction.inputs[0],prepareFunction.inputs[1],'address'],
    [ethers.id('LIQUIDHUB_FUTURE_NETWORK_V2'),cfg,sourcePackage.components,sourcePackage.coordinator]);
  const publication = installed ? null : preparePublication({ chainId: 42161, registry: manifest.contracts.admissions.address, action: 13, data: coder.encode(['bytes32'], [prospectiveCertificate]) });
  let publicationStatus = installed ? 'received-and-installed' : present ? 'received-awaiting-vote' : 'prepared-awaiting-network-receipt';
  if (present && !installed) { await module.assertNetworkCandidate(coder.encode(['bytes32'], [prospectiveCertificate]), at);publicationStatus = 'simulated-ready-for-publication'; }
  const modelResult = await collectModels({ config, sourcePackage, module, certificate, installed, resourcesReady:context.publications.length===0&&templateReception.status==='received',abis, contract, source, destination,
    iface, account, sourceCode, at, tag, blockHash, manifest, addJob, receivedComponents, jobs, mirrorDeployer, catalogue });
  const additionalDossiers=config.dossiers??[];
  if(!Array.isArray(additionalDossiers))throw Error('Supply additional instance dossiers as an array');
  if(additionalDossiers.some(d=>!modelResult.some(row=>row.model&&eq(d?.request?.modelId,row.model.modelId))))throw Error('Additional dossier has no received source suite');
  // The first pool can receive this permissionless proof before voting its receiver and resources.
  for (const row of modelResult) if (row.model) {
    const candidate=sourcePackage.modelCandidates.find(c=>eq(c.modelId,row.model.modelId));
    const dossier=prepareSourceDossier(cfg.chainId,row.model.validator,candidate.configuration.configuration,row.model.profile);
    const collectDossier=spec=>prepareDossierProof(spec,row.model,reader,readerAddress,readerInterface,at,
      (validator,slot)=>source.getStorage(validator,slot,tag),account,storage);
    row.nativeDossier=await collectDossier(dossier);
    for(const d of additionalDossiers.filter(d=>eq(d.request.modelId,row.model.modelId))){
      const raw=d.configuration,request=d.request,tuple=iface('UniswapV3SuiteValidator').getFunction('economicHash').inputs[0];
      const values=coder.decode([tuple],raw)[0];
      if(!eq(ethers.keccak256(raw),request.configurationHash)||!eq(coder.encode([tuple],[values]),raw)||!eq(values.modelId,row.model.modelId)
        ||!eq(d.factory,row.model.factory)||!eq(d.validator,row.model.validator)||Number(request.chainId)!==Number(row.model.chainId)
        ||!eq(request.economicHash,row.model.economicHash)||!eq(await contract(row.model.validator,'UniswapV3SuiteValidator',source).economicHash(values,{blockTag:tag}),row.model.economicHash))
        throw Error('Additional dossier differs from the exact native model or configuration');
      const spec=prepareSourceDossier(cfg.chainId,row.model.validator,raw,row.model.profile);
      (row.additionalDossiers??=[]).push(await collectDossier(spec));
    }
    const target=await mirrorDeployer.companyPolicy(at);
    row.planFamilyProof={to:target,value:'0',data:iface('CompanyRemoteFamilyPolicy').encodeFunctionData('proveNativePlanFamily',
      [certificate,row.model,candidate.chainBindings])};
  }
  const again = await source.send('eth_getBlockByNumber', [tag, false]);
  if (!again || !eq(again.hash, blockHash) || (await destination.getBlock(ref.number))?.hash !== ref.hash) throw Error('Canonical source or Arbitrum reference changed during collection');
  const dossierStates=modelResult.flatMap(row=>[row.nativeDossier,...(row.additionalDossiers||[])]).filter(Boolean).map(d=>d.status);
  // A validator receipt can be submitted before the receiver vote or mirror deployment.
  const receiptJobs=new Map();
  for(const row of modelResult)for(const d of [row.nativeDossier,...(row.additionalDossiers||[])]){
    if(d?.status!=='prepared')continue;
    const id=['native-dossier',row.model.validator,d.profile,d.configurationHash].join('/');
    receiptJobs.set(id,{id,method:'proveNativeDossier',targetContract:'RemoteFamilyMirrorConstructor',status:'prepared',
      simulation:'eth-call-accepted',dependsOn:[],transaction:d.transaction});
  }
  jobs.unshift(...receiptJobs.values());
  const packageReceived=jobs.every(j=>j.status==='received')&&templateReception.status==='received'&&dossierStates.every(s=>s==='received');
  return json({ schema: 'liquidhub.network-admission.v1', chainId: 42161, sourceChainId: cfg.chainId, sourceNetwork: cfg.network,
    sourceBlockHash: blockHash, sourceBlockNumber: String(BigInt(header.number)), sourceExecutionHeader: executionRlp(header),
    sourceStateRoot: stateRoot, arbitrumBlockNumber: ref.number, arbitrumBlockHash: ref.hash,
    status: packageReceived?'received':dossierStates.includes('awaiting-finalized-source-dossier')?'awaiting-finalized-source-dossier':'prepared-proofs-verified',
    proofVerification: 'Every account and storage value was accepted by the received Arbitrum FinalizedStateProofVerifier through eth_call at the recorded block.',
    transactionExecution: 'not-submitted', networkBroadcast: false, publications:context.publications,jobs,
    network: { certificate,prospectiveCertificate,status: publicationStatus, publication }, templateReception,models: modelResult,
    requests: { cachedEntries: cache.items.size, cachedSourceReadRequests: [...cache.items.keys()].filter(k => k.startsWith('source-') || k.startsWith('proof/')).length,
      cacheHits: cache.hits, cacheBytes: cache.bytes, scope: 'Cached reads only; destination contract/verifier eth_call requests are additional.' },
    notes: ['Prepared/simulated jobs are not persistent receipts.', 'Publications and votes are separate from proof reception.', 'No private key, operator DB or candidate-selected finality root is used.'],
  });
}

async function networkPolicies({ module, roots, cfg, sourcePackage, config, manifest, at, abis }) {
  const transport = await module.transports(cfg.chainId, at), router = field(transport, 'router', 0), homePolicy = field(transport, 'homePolicy', 1);
  if (!eq(router, ZERO) && (!eq(router, cfg.ccipRouter) || homePolicy !== cfg.homeConsensusPolicyHash)) throw Error('An already received transport cannot be replaced');
  const targetPolicy = await roots.policies(cfg.chainId, cfg.network, at);
  const resources = new Map();
  for (const suite of sourcePackage.suites || []) {
    const a = suite.validatorArguments, routing = digest(['bytes32[]'], [a.venueLeaves || []]);
    const key = digest(['address', 'address', 'bytes32'], [a.aaveProvider, a.aavePool, routing]);
    resources.set(key, { provider: a.aaveProvider, pool: a.aavePool, routing });
  }
  const publications = [], missing = [];
  if(eq(router,ZERO))missing.push('Register the initial chain transport and home consensus policy.');
  if(targetPolicy===ZH){
    const client=await roots.pinnedClients(cfg.chainId,at);
    const verifier=field(client,'verifier',0),codeHash=field(client,'codeHash',1);
    if(eq(verifier,ZERO))missing.push('Register the initial source consensus or pin its irrevocable finality client.');
    else{
      const version=await roots.IRREVOCABLE_CLIENT_INTERFACE_VERSION(at);
      await roots.assertVerifierPolicy(cfg.chainId,cfg.network,verifier,codeHash,version,at);
      const data=coder.encode(TYPES[19],[cfg.chainId,cfg.network,verifier,codeHash,version]);
      publications.push(preparePublication({chainId:42161,registry:manifest.contracts.admissions.address,action:19,data}));
    }
    return{publications,missing,canProve:false};
  }
  for (const [key, r] of resources) {
    let admitted = false;
    if (typeof module.resourcePolicies === 'function') admitted = await module.resourcePolicies(cfg.chainId, key, at);
    else {
      const old = await module.risks(cfg.chainId, at);
      admitted = Boolean(field(old, 'recorded', 3)) && eq(field(old, 'provider', 0), r.provider) && eq(field(old, 'pool', 1), r.pool) && field(old, 'routingPolicy', 2) === r.routing;
    }
    if (!eq(router, ZERO) && targetPolicy !== ZH && admitted) continue;
    const consensus = { chain: 0, network: ZH, kind: 0, anchor: ZERO, codeHash: ZH };
    if (!TYPES[20]) throw Error('Current network-policy publication ABI is missing');
    const data = coder.encode(TYPES[20], [cfg.chainId, cfg.network, cfg.ccipRouter, cfg.homeConsensusPolicyHash, r.provider, r.pool, r.routing, consensus]);
    publications.push(preparePublication({ chainId: 42161, registry: manifest.contracts.admissions.address, action: 20, data }));
  }
  return { publications, missing,canProve:missing.length===0 };
}

async function collectModels(ctx) {
  const { config, sourcePackage, module, certificate, installed, resourcesReady,iface, account, sourceCode, contract, source, destination, at, tag,
    blockHash, manifest, addJob, receivedComponents, jobs, mirrorDeployer, catalogue } = ctx;
  const result = [], vi = iface('UniswapV3SuiteValidator');
  for (const candidate of sourcePackage.modelCandidates || []) {
    if (!candidate.configuration?.configuration || !candidate.modelId) {
      result.push({ profile: candidate.profile, status: 'source-configuration-required', templateRoot: candidate.templateRoot });continue;
    }
    hash(candidate.modelId, 'source model ID');
    const suite = sourcePackage.suites.find(s => eq(s.factory, candidate.factory) && eq(s.validator, candidate.validator)
      && (s.profiles || []).includes(Number(candidate.profile)));
    const template = config.genesis.templates.find(t => Number(t.profile) === Number(candidate.profile));
    const bindingsType = iface('GovernanceNetworkAdmissions').getFunction('prepareModel').inputs[2];
    if (!suite || !template || template.templateRoot !== candidate.templateRoot
      || digest([bindingsType], [suite.bindings]) !== digest([bindingsType], [candidate.chainBindings])) throw Error('Model candidate is outside the received source suite/template');
    const configType = vi.getFunction('economicHash').inputs[0], raw = candidate.configuration.configuration;
    const values = coder.decode([configType], raw)[0];
    commissionBps(values.commissionBps);
    if (!eq(values.modelId, candidate.modelId) || ethers.keccak256(raw) !== candidate.configuration.configurationHash) throw Error('Model candidate configuration/commission mismatch');
    const validator = contract(candidate.validator, 'UniswapV3SuiteValidator', source);
    const [economicHash, domain] = await Promise.all([validator.economicHash(values, { blockTag: tag }), validator.configurationDomain({ blockTag: tag })]);
    const model = { modelId: candidate.modelId, chainId: sourcePackage.chainId, protocolId: candidate.protocolId,
      factory: candidate.factory, factoryCodeHash: ethers.keccak256(await sourceCode(candidate.factory)), validator: candidate.validator,
      validatorCodeHash: ethers.keccak256(await sourceCode(candidate.validator)), templateRoot: candidate.templateRoot,
      economicHash, configurationDomain: domain, technicalFingerprint: ZH, auditDigest: ZH, profile: candidate.profile };
    model.technicalFingerprint = fingerprint(model);
    const program = candidate.program || ZERO, programHash = candidate.programCodeHash || ZH;
    if (!eq(program, ZERO) || programHash !== ZH) throw Error('Optional strategy programs are not supported; use a company-approved native contract family');
    if (!eq(program, ZERO) && ethers.keccak256(await sourceCode(program)) !== programHash) throw Error('Source program runtime mismatch');
    const args = [certificate, model, candidate.chainBindings, program, programHash];
    const prepareModel = iface('GovernanceNetworkAdmissions').getFunction('prepareModel');
    const companyPolicy=contract(await mirrorDeployer.companyPolicy(at),'CompanyRemoteFamilyPolicy',destination);
    const [port,portHash]=await companyPolicy.installerPorts(model.protocolId,at);
    if(eq(port,ZERO)){
      if(!eq(portHash,ZH))throw Error('Received installer port runtime mismatch');
    }else{
      const runtime=await destination.getCode(port,at.blockTag);
      if(runtime==='0x'||!eq(ethers.keccak256(runtime),portHash))throw Error('Received installer port runtime mismatch');
    }
    const key = digest(['address', 'address', 'address', 'address', 'bytes32', prepareModel.inputs[1], prepareModel.inputs[2], 'address', 'bytes32','address','bytes32'],
      [sourcePackage.config.sourceGovernance, sourcePackage.config.founder, sourcePackage.config.sourceCatalogue, sourcePackage.coordinator,
        certificate, model, candidate.chainBindings, program, programHash,port,portHash]);
    const observedMirror = await mirrorDeployer.mirrors(key, at);
    const suppliedMirror = config.mirrors?.[model.modelId];
    if (suppliedMirror && !eq(suppliedMirror, observedMirror)) throw Error('Supplied mirror differs from the authenticated append-only deployment record');
    const mirrorAddress = eq(observedMirror, ZERO) ? null : observedMirror;
    if (!mirrorAddress) {
      await addJob('model/' + model.modelId, 'prepareModel', args, false, installed && resourcesReady && jobs.every(j => j.status === 'received'));
      result.push({ model, status: 'prepared-awaiting-model-receipt', mirrorDeploymentKey: key,
        required: 'Execute the prepared model reception then rerun; its persistent Mirror address is discovered automatically from the received deployer.' });continue;
    }
    address(mirrorAddress, 'received mirror');
    if (!await module.mirrors(mirrorAddress, at)) throw Error('Candidate mirror was not created by the received admission module');
    const mirror = contract(mirrorAddress, 'GovernanceRemoteFamilyMirror', destination);
    const modelType = iface('GovernanceNetworkAdmissions').getFunction('prepareModel').inputs[1];
    if (await mirror.remoteModelHash(at) !== digest([modelType], [model]) || !eq(await mirror.remoteCoordinator(at), sourcePackage.coordinator)
      || await mirror.networkCertificate(at) !== certificate) throw Error('Received mirror does not commit this exact source model');
    await addJob('model/' + model.modelId, 'prepareModel', args, true, false);
    const code = await destination.getCode(mirrorAddress, at.blockTag);
    if (code === '0x') throw Error('Received mirror runtime missing');
    const wrapped = { ...model, factory: ethers.getAddress(mirrorAddress), validator: ethers.getAddress(mirrorAddress), factoryCodeHash: ethers.keccak256(code), validatorCodeHash: ethers.keccak256(code), technicalFingerprint: ZH };
    wrapped.technicalFingerprint = fingerprint(wrapped);
    const oldModel = await catalogue.model(model.modelId, at), oldPublication = field(oldModel, 'publication', 0);
    if (oldPublication?.modelId && oldPublication.modelId !== ZH) {
      if (digest([modelType], [oldPublication]) !== digest([modelType], [wrapped])) throw Error('Model ID is already bound to a different immutable publication');
      result.push({ model, mirror: mirrorAddress, wrappedModel: wrapped,
        status: field(oldModel, 'admitted', 1) ? 'model-already-admitted' : 'model-retired-no-readmission', publication: null });continue;
    }
    const factoryState = await catalogue.factories(mirrorAddress, at);
    const factoryPublished = Boolean(field(factoryState, 'published', 2));
    if (field(factoryState, 'retired', 4) || factoryPublished && (!field(factoryState, 'admitted', 3)
      || field(factoryState, 'codeHash', 0) !== wrapped.factoryCodeHash)) {
      throw Error('Received mirror factory is retired, altered or not governed');
    }
    const catalogueInterface=iface('PoolCatalogue');
    const companyTransactions=[];
    if(!factoryPublished)companyTransactions.push({to:manifest.contracts.catalogue.address,value:'0',
      data:catalogueInterface.encodeFunctionData('publishFactory',[mirrorAddress]),label:'Founding Safe: publish approved factory'});
    companyTransactions.push({to:manifest.contracts.catalogue.address,value:'0',
      data:catalogueInterface.encodeFunctionData('publishModel',[wrapped]),label:'Founding Safe: publish approved DEX model'});
    result.push({model,mirror:mirrorAddress,wrappedModel:wrapped,status:'company-model-approval-required',
      modelPublication:wrapped,companyTransactions,
      required:'The founding Safe approves and publishes the exact contract family. Members cannot admit new DEX code. Rerun after confirmation; each pool then requires its separate instance vote.'});

  }
  return result;
}

async function main(argv = process.argv.slice(2), dependencies = {}) {
  const o = {};
  for (let i = 0; i < argv.length; i += 2) {
    if (!['--genesis', '--package', '--manifest', '--block-hash', '--output', '--source-rpc-env', '--destination-rpc-env', '--options'].includes(argv[i]) || !argv[i + 1] || o[argv[i]]) throw Error('Use --genesis bundle --package source-package --manifest received-arbitrum-manifest --output new-file [--block-hash finalized-source-hash] [RPC environment names]');
    o[argv[i]] = argv[i + 1];
  }
  for (const key of ['--genesis', '--package', '--manifest', '--output']) if (!o[key]) throw Error(`Missing ${key}`);
  const sourceUrl = process.env[o['--source-rpc-env'] || 'GOVERNANCE_SOURCE_RPC_URL'], destinationUrl = process.env[o['--destination-rpc-env'] || 'GOVERNANCE_RPC_URL'];
  if (!dependencies.destination && !destinationUrl) throw Error('A read-only Arbitrum RPC environment variable is required');
  const source = dependencies.source || (sourceUrl ? new ethers.JsonRpcProvider(sourceUrl, undefined, { batchMaxCount: 1 }) : undefined);
  const destination = dependencies.destination || new ethers.JsonRpcProvider(destinationUrl, undefined, { batchMaxCount: 1 });
  try {
    const load = file => JSON.parse(fs.readFileSync(file, 'utf8'));
    const result = await collect({ ...(o['--options'] ? load(o['--options']) : {}), genesis: load(o['--genesis']), package: load(o['--package']), manifest: load(o['--manifest']), blockHash: o['--block-hash'] }, { ...dependencies, source, destination });
    fs.writeFileSync(o['--output'], JSON.stringify(result, null, 2) + '\n', { flag: 'wx' });
    (dependencies.write || process.stdout.write.bind(process.stdout))(`Prepared network reception: ${result.status}, ${result.jobs?.length || 0} jobs. No transaction sent.\n`);
    return result;
  } finally { if (!dependencies.source) source?.destroy();if (!dependencies.destination) destination.destroy(); }
}
if (require.main === module) main().catch(error => { process.stderr.write(String(error.shortMessage || error.message).replace(/https?:\/\/\S+/g, '<RPC>') + '\n');process.exitCode = 1; });
module.exports = { collect, selectRule, boundNodes, validatePackage, fingerprint, ReadCache, loadAbis, main };

#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const { ethers, commissionBps } = require('../contract_commands');
const { SHARED_ROLES, UNIVERSAL_CREATE2 } = require('./prepare-extension-genesis.cjs');
const { pair } = require('./build-template');
const { withTemplate, encodeConfiguration } = require('../contract_commands');
const { treasuryBackups } = require('./treasury-conversion-backups.cjs');
const coder = ethers.AbiCoder.defaultAbiCoder();
const SCHEMA = 'liquidhub.remote-network-package.v1';
// Arachnid/deterministic-deployment-proxy: published deployment transaction.
// A CREATE2 address alone must never make a substituted factory trustworthy.
const UNIVERSAL_RUNTIME = '0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3';
const ZERO = ethers.ZeroAddress;
const ZERO_HASH = ethers.ZeroHash;
const PROFILES = Object.freeze({ EXPOSED: 0, DN: 1, DELTA_NEUTRAL: 1, STABLE: 2 });
const json = value => JSON.parse(JSON.stringify(value, (_, v) => typeof v === 'bigint' ? v.toString() : v));

function address(value, label, zero = false) {
  if (!ethers.isAddress(value) || !zero && value.toLowerCase() === ZERO.toLowerCase()) throw Error(`Missing or invalid ${label}`);
  return ethers.getAddress(value);
}
function hash(value, label, zero = false) {
  if (!ethers.isHexString(value, 32) || !zero && value === ZERO_HASH) throw Error(`Missing or invalid ${label}`);
  return value.toLowerCase();
}
function uint(value, label, min, max) {
  const n = Number(value);
  if (!Number.isSafeInteger(n) || n < min || n > max) throw Error(`Invalid ${label}`);
  return n;
}
function protocol(value) {
  if (ethers.isHexString(value, 32)) return hash(value, 'DEX protocol');
  if (typeof value !== 'string' || !/^[A-Z][A-Z0-9_]{1,30}$/.test(value)) throw Error('A received DEX protocol name is required');
  return ethers.encodeBytes32String(value);
}
function profileId(value) {
  return typeof value === 'number' ? value : PROFILES[String(value).trim().toUpperCase().replace(/[ -]/g, '_')] ??
    ({ DELTANEUTRAL: 1 })[String(value).trim().toUpperCase()];
}
function fold(leaf, proof) {
  if (!Array.isArray(proof) || proof.length > 7) throw Error('Invalid genesis role proof');
  for (const sibling of proof) leaf = pair(leaf, hash(sibling, 'role proof sibling', true));
  return leaf;
}
function inspectGenesis(genesis) {
  if (genesis?.schema !== 'liquidhub.extension-genesis.v1' || !Array.isArray(genesis.roles)
    || !Array.isArray(genesis.libraries) || !Array.isArray(genesis.templates)) throw Error('Use the actual received extension genesis bundle');
  const root = hash(genesis.creationRoot, 'genesis creation root');
  const roles = new Map();
  for (const row of genesis.roles) {
    const name = row.roleName;
    if (typeof name !== 'string' || roles.has(name) || row.role !== ethers.encodeBytes32String(name)
      || !ethers.isHexString(row.creationCode) || row.creationCode === '0x') throw Error('Invalid or duplicate genesis role');
    const prefixHash = ethers.keccak256(row.creationCode);
    const leaf = ethers.keccak256(coder.encode(['bytes32', 'bytes32'], [row.role, prefixHash]));
    if (row.prefixHash !== prefixHash || fold(leaf, row.proof) !== root) throw Error(`Unreceived constructor code/root for ${name}`);
    if (SHARED_ROLES[name] && (row.name !== SHARED_ROLES[name] || !Array.isArray(row.abi))) throw Error(`Actual compiled ABI missing for ${name}`);
    roles.set(name, row);
  }
  for (const name of Object.keys(SHARED_ROLES)) if (!roles.has(name)) throw Error(`Missing genesis constructor role ${name}`);
  if (!roles.has('PORTABLE_LIBRARIES')) throw Error('Missing complete portable-library commitment');
  if (!roles.has('PROTECTED_TEMPLATES')) throw Error('Missing independent protected-template commitment');
  if (!ethers.isHexString(genesis.componentDeployerCreationCode) || genesis.componentDeployerCreationCode === '0x'
    || !Array.isArray(genesis.componentDeployerAbi)) throw Error('Actual canonical component deployer code and ABI required');
  const libraryAddresses = [], libraryHashes = [], seen = new Set();
  for (const lib of genesis.libraries) {
    const at = address(lib.address, 'portable library address');
    if (seen.has(at.toLowerCase()) || !ethers.isHexString(lib.creationCode) || lib.creationCode === '0x'
      || !ethers.isHexString(lib.runtime) || lib.runtime === '0x'
      || ethers.keccak256(lib.runtime) !== lib.runtimeCodeHash) throw Error('Invalid portable library runtime/hash');
    const salt = hash(lib.salt, 'portable library salt');
    if (ethers.getCreate2Address(UNIVERSAL_CREATE2, salt, ethers.keccak256(lib.creationCode)) !== at
      || lib.transaction?.to?.toLowerCase() !== UNIVERSAL_CREATE2.toLowerCase()
      || lib.transaction?.data?.toLowerCase() !== ethers.concat([salt, lib.creationCode]).toLowerCase()
      || BigInt(lib.transaction?.value ?? -1) !== 0n) throw Error('Portable library deployment differs from genesis');
    seen.add(at.toLowerCase());libraryAddresses.push(at);libraryHashes.push(lib.runtimeCodeHash);
  }
  const metadata = roles.get('PORTABLE_LIBRARIES');
  if (metadata.creationCode.toLowerCase() !== coder.encode(['address[]', 'bytes32[]'], [libraryAddresses, libraryHashes]).toLowerCase()) {
    throw Error('Portable library list does not match the genesis metadata leaf');
  }
  for (const profile of [0, 1, 2]) {
    const template = genesis.templates.find(t => Number(t.profile) === profile);
    if (!template) throw Error(`Missing protected template ${profile}`);
    withTemplate({}, template, { profile, templateRoot: template.templateRoot });
    for (const item of template.components) {
      if (roles.get(`POOL_${profile}_${item.index}`)?.creationCode?.toLowerCase() !== item.creationCode.toLowerCase()) {
        throw Error('Template and genesis constructor roles differ');
      }
    }
  }
  const roots = [0, 1, 2].map(profile => genesis.templates.find(t => Number(t.profile) === profile).templateRoot);
  if (roles.get('PROTECTED_TEMPLATES').creationCode.toLowerCase() !== coder.encode(['bytes32[3]'], [roots]).toLowerCase()) {
    throw Error('Protected template roots differ from the independent genesis metadata');
  }
  return { root, roles, libraryAddresses, libraryHashes, deployer: new ethers.Interface(genesis.componentDeployerAbi) };
}
function ifaceOf(state, role) { return new ethers.Interface(state.roles.get(role).abi); }
function constructorArguments(iface, values) { return iface.encodeDeploy(values); }
function read(iface, to, method, args, expected, allowZero = false) {
  const f = iface.getFunction(method);
  return { to, data: iface.encodeFunctionData(f, args), method,
    expectedReturnData: iface.encodeFunctionResult(f, expected), allowZero };
}
function genericPrediction(deployer, row, args, salt) {
  const argsHash = ethers.keccak256(args);
  const effectiveSalt = ethers.keccak256(coder.encode(['bytes32', 'bytes32', 'bytes32'], [row.role, argsHash, salt]));
  const initCode = ethers.concat([row.creationCode, args]);
  if (ethers.dataLength(initCode) > 49152) throw Error(`Initcode exceeds EIP-3860 for ${row.roleName}`);
  return { address: ethers.getCreate2Address(deployer, effectiveSalt, ethers.keccak256(initCode)), argsHash, effectiveSalt };
}
function saltFor(role, label = '') {
  return ethers.keccak256(coder.encode(['string', 'string', 'string'], ['LIQUIDHUB_REMOTE_COMPONENT_V1', role, label]));
}
function makeBuilder(genesis, input, existing) {
  const g = inspectGenesis(genesis);
  const jobs = [], certificates = [], byAddress = new Map();
  const chainId = uint(input.chainId, 'target EVM chain ID', 1, Number.MAX_SAFE_INTEGER);
  if (input.evm !== true || chainId === 42161) throw Error('A different, explicitly EVM-compatible target chain is required');
  const builder = address(input.builder, 'public deployment wallet');
  const deployerInit = ethers.concat([genesis.componentDeployerCreationCode, constructorArguments(g.deployer, [g.root])]);
  if (ethers.dataLength(deployerInit) > 49152) throw Error('Canonical deployer initcode exceeds EIP-3860');
  const deployerSalt = ethers.id('LIQUIDHUB_COMPONENT_DEPLOYER_V1');
  const deployerAddress = ethers.getCreate2Address(UNIVERSAL_CREATE2, deployerSalt, ethers.keccak256(deployerInit));
  const cfg = existing?.config;
  if (cfg && (Number(cfg.chainId) !== chainId || cfg.creationRoot !== g.root || cfg.componentDeployer !== deployerAddress)) throw Error('Existing network package differs from genesis or target');
  const state = { ...g, jobs, certificates, builder, chainId, deployerAddress, byAddress };
  function addJob(job) {
    if (jobs.some(j => j.id === job.id)) throw Error('Duplicate deployment job');
    jobs.push({ chainId, dependsOn: jobs.length ? [jobs.at(-1).id] : [], ...job });
    return job;
  }
  state.addJob = addJob;
  state.deploy = function(role, values, options = {}) {
    const row = g.roles.get(role), iface = ifaceOf(g, role);
    const args = constructorArguments(iface, values), label = options.label || '';
    const salt = saltFor(role, label);
    let namespaced = salt, target = deployerAddress, callMethod = 'deploy', callArgs = [row.role, row.creationCode, args, salt, row.proof];
    let callIface = g.deployer;
    if (options.treasury) {
      namespaced = ethers.keccak256(coder.encode(['string', 'address', 'address', 'bytes32'], ['TREASURY', options.coordinator, options.safe, salt]));
      target = options.coordinator;callIface = ifaceOf(g, 'REMOTE_COORDINATOR');callMethod = 'deployTreasury';
      callArgs = [row.creationCode, args, salt, row.proof];
    } else if (options.suite) {
      namespaced = ethers.keccak256(coder.encode(['bytes32', 'address', 'bytes32', 'address', 'bytes32'], [row.role, options.coordinator, options.protocol, options.coordinator, salt]));
      target = options.coordinator;callIface = ifaceOf(g, 'REMOTE_COORDINATOR');callMethod = 'deploySuiteComponent';
      callArgs = [row.creationCode, args, salt, row.proof, role === 'V3_VALIDATOR', options.protocol];
    }
    const predicted = genericPrediction(deployerAddress, row, args, namespaced);
    const commitment = ethers.keccak256(coder.encode(['bytes32', 'address', 'bytes32', 'bytes32'], [row.role, predicted.address, row.prefixHash, predicted.argsHash]));
    const cert = { role: row.role, component: predicted.address, prefixHash: row.prefixHash, arguments: args };
    if (!byAddress.has(predicted.address.toLowerCase())) {
      const checks = [read(g.deployer, deployerAddress, 'commitments', [ethers.zeroPadValue(predicted.address, 32)], [commitment])];
      if (options.treasury || options.suite) {
        const kind = options.treasury ? ['string', 'address', 'address'] : ['bytes32', 'address', 'bytes32', 'address'];
        const values = options.treasury ? ['TREASURY', options.coordinator, options.safe] : [row.role, options.coordinator, options.protocol, options.coordinator];
        const handoff = ethers.keccak256(coder.encode(kind, values));
        const key = ethers.keccak256(coder.encode(['string', 'address'], ['HANDOFF_V1', predicted.address]));
        checks.push(read(g.deployer, deployerAddress, 'commitments', [key], [handoff]));
      }
      const job = addJob({ id: `component/${role}${label ? '/' + label : ''}`, kind: 'deploy', role, name: row.name,
        phase: options.suite ? 'dex-suites' : 'network-bootstrap', expectedAddress: predicted.address,
        initCodeHash: ethers.keccak256(ethers.concat([row.creationCode, args])), constructorArguments: args, certificate: cert,
        transaction: { from: builder, to: target, data: callIface.encodeFunctionData(callMethod, callArgs), value: '0' },
        completion: { codeAddress: predicted.address, reads: checks } });
      byAddress.set(predicted.address.toLowerCase(), job);
    }
    certificates.push(cert);
    return predicted.address;
  };
  if (!existing) {
    for (const lib of genesis.libraries) addJob({ id: `library/${lib.name}/${lib.address}`, kind: 'deploy', phase: 'portable-libraries', name: lib.name,
      expectedAddress: lib.address, initCodeHash: ethers.keccak256(lib.creationCode), transaction: { from: builder, ...lib.transaction },
      completion: { codeAddress: lib.address, codeHash: lib.runtimeCodeHash, reads: [] } });
    addJob({ id: 'component-deployer', kind: 'deploy', phase: 'network-bootstrap', name: 'CanonicalComponentDeployer', expectedAddress: deployerAddress,
      initCodeHash: ethers.keccak256(deployerInit), transaction: { from: builder, to: UNIVERSAL_CREATE2, data: ethers.concat([deployerSalt, deployerInit]), value: '0' },
      completion: { codeAddress: deployerAddress, reads: [read(g.deployer, deployerAddress, 'creationRoot', [], [g.root])] } });
  }
  return state;
}

function prepareNetwork({ genesis, input }) {
  const s = makeBuilder(genesis, input);
  const home = input.source || {}, settlement = input.settlement || {};
  const network = hash(input.network, 'registered target network identity');
  const safe = address(input.companySafe, 'registered company Safe');
  const founder = address(input.founder, 'Arbitrum founder Safe');
  if (uint(home.chainId, 'home chain ID', 42161, 42161) !== 42161) throw Error('Home governance must remain on Arbitrum');
  const sourceNetwork = hash(home.network, 'Arbitrum network identity');
  const policy = { ...input.homePolicy };
  if (Number(policy.chain) !== 42161 || policy.network !== sourceNetwork || Number(policy.kind) !== 2) throw Error('Exact received Arbitrum Nitro consensus policy required');
  policy.anchor = address(policy.anchor, 'home consensus anchor');policy.codeHash = hash(policy.codeHash, 'home consensus anchor code');
  const usdc = address(settlement.usdc, 'settlement USDC'), wrapped = address(settlement.wrappedNative, 'wrapped native token');
  const decimals = uint(settlement.decimals, 'USDC decimals', 2, 18), unit = 10n ** BigInt(decimals);
  if (!Object.hasOwn(settlement, 'sequencerFeed')) throw Error('Declare the target-chain sequencer feed explicitly (zero only for a chain without a sequencer)');
  const sequencer = address(settlement.sequencerFeed, 'sequencer feed', true);
  const nativeFeed = address(settlement.nativeUsdFeed, 'native/USD underlying feed');
  const sameSettlement = usdc === wrapped;
  const settlementFeed = sameSettlement ? nativeFeed : address(settlement.settlementUsdFeed, 'settlement/USD underlying feed');
  if (typeof settlement.nativeConversionMaxInput !== 'string' || !/^(0|[1-9][0-9]*)$/.test(settlement.nativeConversionMaxInput))
    throw Error('Provide nativeConversionMaxInput as a decimal string in smallest wrapped-native units');
  const nativeConversionMaxInput = BigInt(settlement.nativeConversionMaxInput);
  if (nativeConversionMaxInput >= 1n << 128n || (nativeConversionMaxInput === 0n) !== sameSettlement)
    throw Error('Invalid native Treasury conversion tranche');
  const nativeOracleGrace = uint(settlement.nativeOracleGrace ?? 3600, 'native/USD wrapper grace', 3600, 86400);
  const ethereumOracle = address(input.ethereumStateOracle, 'received Ethereum state oracle');
  const router = address(input.ccipRouter, 'CCIP router');
  if (!Array.isArray(input.dexes)) throw Error('Declare the initial DEX suites array, even when empty');
  // Old dossiers supplied just one native suite and inherited its router.
  // A list of markets must never select the chain's settlement venue by order.
  let treasuryRouter;
  if (settlement.swapRouter !== undefined) {
    treasuryRouter = address(settlement.swapRouter, 'Treasury swap router');
  } else {
    const routers = new Set(input.dexes.map(dex => address(dex.swapRouter, 'DEX swap router')));
    if (routers.size !== 1) throw Error('Set settlement.swapRouter explicitly: the Treasury swap router is independent of the pool DEX');
    treasuryRouter = [...routers][0];
  }
  const cfg = {
    chainId: s.chainId, network, sourceChainId: 42161, sourceNetwork,
    sourceGovernance: address(home.governance, 'Arbitrum governance'), sourceCatalogue: address(home.catalogue, 'Arbitrum catalogue'),
    sourceGateway: address(home.gateway, 'Arbitrum gateway'), sourceCommandJournal: address(home.commandJournal?.address, 'Arbitrum command journal'),
    sourceCommandJournalCodeHash: hash(home.commandJournal?.codeHash, 'Arbitrum command journal code'),
    componentDeployer: s.deployerAddress, creationRoot: s.root, founder, companySafe: safe, settlementUsdc: usdc, wrappedNative: wrapped,
    nativeOraclePolicyHash: ethers.keccak256(coder.encode(['address','address','address','uint256'], [wrapped, nativeFeed, sequencer, nativeOracleGrace])),
    nativeConversionMaxInput: nativeConversionMaxInput.toString(), nativeConversionFee: uint(settlement.nativeConversionFee, 'native conversion fee', 1, 3000), ethereumStateOracle: ethereumOracle, ccipRouter: router,
    sourceMembershipJournal: address(home.membershipJournal?.address, 'Arbitrum membership journal'),
    sourceMembershipJournalCodeHash: hash(home.membershipJournal?.codeHash, 'Arbitrum membership journal code'),
  };
  cfg.networkValidation = s.deploy('REMOTE_NETWORK_VALIDATION', []);cfg.networkValidationCreationHash = s.roles.get('REMOTE_NETWORK_VALIDATION').prefixHash;
  cfg.installationValidation = s.deploy('REMOTE_INSTALL_VALIDATION', []);cfg.installationValidationCreationHash = s.roles.get('REMOTE_INSTALL_VALIDATION').prefixHash;
  cfg.finalityStore = s.deploy('FINALITY_STORE', [s.builder, ethereumOracle, router]);
  cfg.commandVerifier = s.deploy('STATE_VERIFIER', [cfg.finalityStore]);
  const nativeUsdFeed = s.deploy('NATIVE_USD_FEED', [nativeFeed, sequencer, nativeOracleGrace]);
  cfg.settlementUsdFeed = sameSettlement ? nativeUsdFeed : s.deploy('NATIVE_USD_FEED', [settlementFeed, sequencer, nativeOracleGrace], {label: 'settlement'});
  const coordinatorIface = ifaceOf(s, 'REMOTE_COORDINATOR');
  const policyType = coordinatorIface.getFunction('initialize').inputs[2];
  cfg.homeConsensusPolicyHash = ethers.keccak256(coder.encode([policyType], [policy]));
  const coordinator = s.deploy('REMOTE_COORDINATOR', [cfg]);
  const store = ifaceOf(s, 'FINALITY_STORE');
  const c = {};
  c.registry = s.deploy('REGISTRY', [coordinator]);c.voting = s.deploy('DEPOSITOR_VOTING', [c.registry]);c.exposure = s.deploy('EXPOSURE_JOURNAL', [coordinator]);
  c.treasury = s.deploy('TREASURY', [usdc, treasuryRouter, 6n * unit, true, 2n * unit], { treasury: true, coordinator, safe });
  c.principalWitness = s.deploy('PRINCIPAL_WITNESS', []);c.safety = s.deploy('OBJECTIVE_SAFETY', [coordinator, c.principalWitness]);
  const membershipReceiver = s.deploy('CHECKPOINT_RECEIVER', [42161, sourceNetwork, cfg.sourceMembershipJournal, cfg.sourceMembershipJournalCodeHash, cfg.commandVerifier, 10 * 86400]);
  c.eligibilityMirror = s.deploy('ELIGIBILITY_MIRROR', [membershipReceiver, c.principalWitness]);
  c.checkpointJournal = s.deploy('CHECKPOINT_JOURNAL', [c.exposure, ZERO, network]);
  // Constructor children are part of the received Coordinator implementation:
  // reference deployer nonce1, installation book nonce2, Treasury guard nonce3.
  const treasuryInstallationGuard = ethers.getCreateAddress({ from: coordinator, nonce: 3 });
  c.admissionGuard = s.deploy('ADMISSION_GUARD', [coordinator, founder, coordinator, treasuryInstallationGuard]);c.treasuryMarketRisk = s.deploy('MARKET_RISK', [c.registry]);
  c.nativeUsdFeed = nativeUsdFeed;
  c.settlementUsdFeed = cfg.settlementUsdFeed;
  const libs = s.roles.get('PORTABLE_LIBRARIES');
  s.certificates.push({ role: libs.role, component: s.deployerAddress, prefixHash: libs.prefixHash,
    arguments: coder.encode(['address[]', 'bytes32[]', 'bytes32[]'], [s.libraryAddresses, s.libraryHashes, libs.proof]) });
  const templates = s.roles.get('PROTECTED_TEMPLATES');
  s.certificates.push({ role: templates.role, component: s.deployerAddress, prefixHash: templates.prefixHash,
    arguments: coder.encode(['bytes32[3]', 'bytes32[]'], [[0, 1, 2].map(profile => genesis.templates.find(t => Number(t.profile) === profile).templateRoot), templates.proof]) });
  const configType = coordinatorIface.deploy.inputs[0], componentsType = coordinatorIface.getFunction('initialize').inputs[0];
  const packageCommitment = ethers.keccak256(coder.encode([configType, componentsType], [cfg, c]));
  const networkKey = ethers.keccak256(coder.encode(['bytes32', 'uint256', 'bytes32', 'address'], [ethers.id('LIQUIDHUB_REMOTE_NETWORK_V1'), s.chainId, network, coordinator]));
  const initialization = coordinatorIface.encodeFunctionData('initialize', [c, s.certificates, policy]);
  const callHash = ethers.keccak256(initialization);
  s.addJob({ id: 'finality/admissions', kind: 'configure', phase: 'network-bootstrap',
    transaction: { from: s.builder, to: cfg.finalityStore, data: store.encodeFunctionData('configureRemoteAdmissions', [coordinator, callHash]), value: '0' },
    completion: { codeAddress: cfg.finalityStore, atomicReads: true, reads: [
      read(store, cfg.finalityStore, 'admissions', [], [coordinator], true),
      read(store, cfg.finalityStore, 'remoteBootstrapCallHash', [], [callHash], true),
    ] } });
  s.addJob({ id: 'network/initialize', kind: 'configure', phase: 'network-bootstrap',
    transaction: { from: s.builder, to: coordinator, data: initialization, value: '0' },
    completion: { codeAddress: coordinator, reads: [read(coordinatorIface, coordinator, 'packageCommitment', [], [packageCommitment], true)] } });
  const base = {
    schema: SCHEMA, mode: 'new-network', chainId: s.chainId, builder: s.builder, config: cfg, components: c, coordinator,
    membershipReceiver, treasuryInstallationGuard, homePolicy: policy, networkKey, packageCommitment, certificates: [...s.certificates],
    libraries: genesis.libraries.map(l => ({ name: l.name, address: l.address, runtimeCodeHash: l.runtimeCodeHash })),
    nativeTreasuryPolicy: { chainId:s.chainId,treasury:c.treasury,token:wrapped,settlement:usdc,nativeFeed:c.nativeUsdFeed,
      settlementFeed:c.settlementUsdFeed,maxAge:172800,fee:cfg.nativeConversionFee,maxInput:cfg.nativeConversionMaxInput,
      minUsdc:sameSettlement?'0':unit.toString(),cooldown:sameSettlement?0:3600,slippageBps:sameSettlement?0:100,
      path:sameSettlement?'0x':ethers.solidityPacked(['address','uint24','address'],[wrapped,cfg.nativeConversionFee,usdc]) },
    settlement: { decimals, sequencerFeed: sequencer, nativeUsdFeed: nativeFeed, settlementUsdFeed: settlementFeed, nativeOracleGrace, swapRouter: treasuryRouter,
      ...(settlement.conversionBackups === undefined ? {} : { conversionBackups: settlement.conversionBackups }) },
    externalCode: [safe, usdc, wrapped, nativeFeed, settlementFeed, ...(sequencer === ZERO ? [] : [sequencer]), router, treasuryRouter],
  };
  // The network core is DEX-independent. Company-approved families can be
  // attached after this chain is admitted, without redeploying governance.
  const suites = input.dexes.length ? buildDexSuites(s, base, input.dexes, genesis)
    : { suites: [], modelCandidates: [], externalCode: base.externalCode };
  return finalize(s, { ...base, ...suites });
}

function buildDexSuites(s, base, dexes, genesis) {
  if (!Array.isArray(dexes) || dexes.length === 0) throw Error('DEX suite input required');
  const marketRisk = s.deploy('MARKET_RISK', [base.components.registry]);
  const riskCertificate = s.certificates.at(-1), suites = [], candidates = [], seen = new Set();
  const externalCode = new Set(base.externalCode || []);
  for (const dex of dexes) {
    if (dex.familyKind !== undefined && dex.familyKind !== 'native-v3') {
      throw Error('Only native-v3 suites use the genesis builder. Prepare the network with dexes: [] and receive the company-approved family with prepare-company-remote-family.cjs');
    }
    const id = protocol(dex.protocolId);
    if (seen.has(id)) throw Error('Duplicate DEX protocol');seen.add(id);
    const b = {
      founder: base.config.founder, governance: base.coordinator, registry: base.components.registry,
      voting: base.components.voting, exposure: base.components.exposure, treasury: base.components.treasury,
      uniswapFactory: address(dex.factory, 'DEX factory'), positionManager: address(dex.positionManager, 'DEX position manager'),
      swapRouter: address(dex.swapRouter, 'DEX swap router'), settlementUsdc: base.config.settlementUsdc,
      nativeUsdFeed: base.components.nativeUsdFeed, localCompanySafe: base.config.companySafe,
    };
    const feedRoot = hash(dex.usdFeedsRoot, 'received USD feed root'), stableRoot = hash(dex.stablePairsRoot ?? ZERO_HASH, 'stable pairs root', true);
    const aaveProvider = address(dex.aaveProvider ?? ZERO, 'Aave provider', true), aavePool = address(dex.aavePool ?? ZERO, 'Aave pool', true);
    if ((aaveProvider === ZERO) !== (aavePool === ZERO)) throw Error('Aave provider and pool must be supplied together');
    for (const at of [b.uniswapFactory, b.positionManager, b.swapRouter, aaveProvider, aavePool]) if (at !== ZERO) externalCode.add(at);
    const venueLeaves = (dex.venueLeaves || []).map(x => hash(x, 'received route leaf'));
    if (new Set(venueLeaves).size !== venueLeaves.length) throw Error('Duplicate route identity');
    const label = ethers.decodeBytes32String(id);
    const factory = s.deploy('V3_FACTORY', [base.coordinator, base.config.founder, base.coordinator], { suite: true, coordinator: base.coordinator, protocol: id, label });
    const factoryCertificate = s.certificates.at(-1);
    const vi = ifaceOf(s, 'V3_VALIDATOR');
    const profiles = dex.profiles || (aavePool === ZERO ? ['EXPOSED', 'STABLE'] : ['EXPOSED', 'DN', 'STABLE']);
    if (!Array.isArray(profiles) || !profiles.length) throw Error('At least one of the three received profiles is required');
    const used = new Set(), validators = new Map();
    for (const requested of profiles) {
      const profile = profileId(requested);
      if (![0, 1, 2].includes(profile) || used.has(profile)) throw Error('Use distinct EXPOSED, DN or STABLE profiles only');used.add(profile);
      if (profile === 1 && aavePool === ZERO) throw Error('DN requires the received Aave market');
      const family = profile === 1 ? 'DN' : 'NATIVE';
      if (!validators.has(family)) {
        const provider = profile === 1 ? aaveProvider : ZERO, pool = profile === 1 ? aavePool : ZERO;
        const validator = s.deploy('V3_VALIDATOR', [b, feedRoot, stableRoot, base.settlement.sequencerFeed, marketRisk, provider, pool, venueLeaves],
          { suite: true, coordinator: base.coordinator, protocol: id, label: label + '/' + family });
        const certificate = s.certificates.at(-1);
        const suite = { protocolId: id, name: label, family, profiles: [], factory, validator, marketRisk, bindings: b,
          validatorArguments: { usdFeedsRoot: feedRoot, stablePairsRoot: stableRoot, aaveProvider: provider, aavePool: pool, venueLeaves },
          certificates: { factory: factoryCertificate, validator: certificate, marketRisk: riskCertificate } };
        validators.set(family, suite);suites.push(suite);
      }
      const suite = validators.get(family), validator = suite.validator, validatorCertificate = suite.certificates.validator;
      suite.profiles.push(profile);
      const template = genesis.templates.find(t => Number(t.profile) === profile);
      const supplied = (dex.configurations || []).find(v => profileId(v.profile) === profile);
      const candidate = {
        profile, profileName: ['EXPOSED', 'DN', 'STABLE'][profile], chainId: s.chainId, protocolId: id, factory, validator,
        templateRoot: template.templateRoot, template, chainBindings: b, program: ZERO, programCodeHash: ZERO_HASH,
        certificates: { factory: factoryCertificate, validator: validatorCertificate, marketRisk: riskCertificate },
        reads: [
          { field: 'factoryCodeHash', rpc: 'eth_getCode', address: factory, transform: 'keccak256' },
          { field: 'validatorCodeHash', rpc: 'eth_getCode', address: validator, transform: 'keccak256' },
          { field: 'configurationDomain', to: validator, data: vi.encodeFunctionData('configurationDomain'), transform: 'decode bytes32' },
        ],
        completeForArbitrumModelPublication: false,
        nextStep: 'Collect the canonical source provenance, handoff and runtime proofs; prepare the Arbitrum mirror and model dossier with prepare-catalogue-publication.cjs.',
      };
      if (supplied) {
        const config = supplied.configuration;
        commissionBps(config?.commissionBps);
        if (!config || Number(config.fee) <= 0 || Number(config.fee) > (profile === 0 ? 3000 : 1000)) throw Error('Pool candidate violates profile fee bounds');
        const prepared = encodeConfiguration(config, { UniswapV3SuiteValidator: s.roles.get('V3_VALIDATOR').abi });
        candidate.configuration = prepared;
        candidate.modelId = config.modelId;
        candidate.nativeDossier = require('./prepare-native-dossier.cjs').prepareSourceDossier(s.chainId, validator, prepared.configuration, profile);

        candidate.reads.push({ field: 'economicHash', to: validator, data: vi.encodeFunctionData('economicHash', [config]), transform: 'decode bytes32' });
        candidate.reads.push({ field: 'dependencyDescriptor', to: validator, data: vi.encodeFunctionData('dependencyDescriptor', [config, profile]), transform: 'decode bytes' });
      }
      candidates.push(candidate);
    }
  }
  return { suites, modelCandidates: candidates, externalCode: [...externalCode] };
}

function prepareDexSuites({ genesis, existing, input }) {
  inspectGenesis(genesis);
  if (existing?.schema !== SCHEMA || !existing.config || !existing.components) throw Error('Use the previously prepared canonical network package');
  const ci = new ethers.Interface(genesis.roles.find(r => r.roleName === 'REMOTE_COORDINATOR')?.abi || []);
  const expected = ethers.keccak256(coder.encode([ci.deploy.inputs[0], ci.getFunction('initialize').inputs[0]], [existing.config, existing.components]));
  if (expected !== existing.packageCommitment) throw Error('Existing network package commitment mismatch');
  const settings = { chainId: existing.chainId, evm: true, builder: input.builder || existing.builder };
  const s = makeBuilder(genesis, settings, existing);
  const row = s.roles.get('REMOTE_COORDINATOR');
  const args = constructorArguments(ifaceOf(s, 'REMOTE_COORDINATOR'), [existing.config]);
  if (genericPrediction(s.deployerAddress, row, args, saltFor('REMOTE_COORDINATOR')).address !== existing.coordinator) throw Error('Existing Coordinator constructor/address mismatch');
  const extra = buildDexSuites(s, existing, input.dexes, genesis);
  const result = finalize(s, { ...existing, ...extra, mode: 'add-dex', builder: s.builder, certificates: existing.certificates });
  // Proof collectors process only the suites in this batch. The discovery
  // manifest also retains the suites received in earlier packages.
  const inventory = new Map();
  for (const suite of [...(existing.manifest?.suites ?? existing.suites ?? []), ...result.suites]) {
    const key = address(suite.factory, 'suite factory') + '/' + address(suite.validator, 'suite validator');
    const prior = inventory.get(key);
    if (!prior) inventory.set(key, { ...suite, profiles: [...suite.profiles] });
    else {
      if (prior.protocolId !== suite.protocolId || prior.family !== suite.family) throw Error('Conflicting DEX identity for the same received suite');
      prior.profiles = [...new Set([...prior.profiles, ...suite.profiles])].sort((a,b) => a-b);
    }
  }
  result.manifest.suites = [...inventory.values()];
  return result;
}
function finalize(s, data) {
  const result = { ...data, jobs: s.jobs, networkBroadcast: false, signaturesRequired: 'The one-shot finality/admissions job must use the declared public builder wallet; no private key is read.',
    readiness: { checkedOnchain: false, status: 'not-checked', note: 'Prepare only. Check the registered Safe, gas funding, exact portable library code, deployment receipts and package commitment before signing.' },
    admissionDossier: { action: 13, networkKey: data.networkKey, packageCommitment: data.packageCommitment,
      coordinator: data.coordinator, config: data.config, components: data.components,
      nextStep: 'Use the finalized MPT provenance collector and prepare-catalogue-publication.cjs; this source bundle never invents a network certificate or a runtime hash.' },
  };
  // The local Safe can import these calls after native/settlement assets are sealed.
  // They are independent of the Arbitrum electorate and of public installation jobs.
  const bootstrapAssets = new Set([data.config.wrappedNative, data.config.settlementUsdc]);
  const backups = treasuryBackups(s.chainId, data.components.treasury, data.config.settlementUsdc, data.settlement?.conversionBackups);
  result.treasuryBackupSafeTransactions = data.mode === 'new-network'
    ? backups.filter(row => bootstrapAssets.has(row.token)).map(row => row.transaction) : [];
  result.treasuryBackupsAfterAssetSeal = backups.filter(row => !bootstrapAssets.has(row.token));
  result.manifest = { schema: 'liquidhub.remote-network-manifest.v1', chainId: s.chainId, network: data.config.network,
    componentDeployer: s.deployerAddress, coordinator: data.coordinator, config: data.config, components: data.components,
    packageCommitment: data.packageCommitment, membershipReceiver: data.membershipReceiver, libraries: data.libraries,
    suites: data.suites, networkBroadcast: false };
  return json(result);
}

// This checks the settlement ABI of the *current Treasury template*. A
// proposed LP can have a completely different factory, router and pool ABI.
async function inspectSettlementMarket(plan, provider, blockTag, code) {
  const { wrappedNative, settlementUsdc, nativeConversionFee } = plan.config;
  const certificate = plan.certificates.find(c => c.role === ethers.encodeBytes32String('TREASURY') && c.component === plan.components.treasury);
  if (!certificate) throw Error('missing Treasury constructor certificate');
  const [settlement, router] = coder.decode(['address', 'address', 'uint256', 'bool', 'uint256'], certificate.arguments);
  if (settlement !== settlementUsdc || (plan.settlement.swapRouter !== undefined && plan.settlement.swapRouter !== router)) {
    throw Error('settlement asset or router differs from the Treasury constructor');
  }
  if (wrappedNative === settlementUsdc) return { router, identity: true };
  const abi = new ethers.Interface(['function factory() view returns(address)', 'function getPool(address,address,uint24) view returns(address)',
    'function token0() view returns(address)', 'function token1() view returns(address)', 'function fee() view returns(uint24)']);
  async function read(to, name, args = []) {
    const raw = await provider.call({ to, data: abi.encodeFunctionData(name, args), blockTag });
    return abi.decodeFunctionResult(name, raw)[0];
  }
  const factory = await read(router, 'factory');
  if (factory === ZERO || await code(factory) === '0x') throw Error('missing settlement factory');
  const market = await read(factory, 'getPool', [wrappedNative, settlementUsdc, nativeConversionFee]);
  if (market === ZERO || await code(market) === '0x') throw Error('missing settlement market');
  const [token0, token1, fee] = await Promise.all(['token0', 'token1', 'fee'].map(name => read(market, name)));
  const [first, second] = BigInt(wrappedNative) < BigInt(settlementUsdc) ? [wrappedNative, settlementUsdc] : [settlementUsdc, wrappedNative];
  if (token0 !== first || token1 !== second || fee !== BigInt(nativeConversionFee)) throw Error('settlement pair or fee mismatch');
  return { router, factory, market, identity: false };
}

async function inspectReadiness(plan, provider) {
  const cfg = plan.config;
  if ((await provider.getNetwork()).chainId !== BigInt(plan.chainId)) throw Error('RPC chain mismatch');
  const block = await provider.getBlock('latest');
  if (!block?.hash || !Number.isSafeInteger(block.number)) throw Error('A canonical reference block is required');
  const codes = new Map();
  async function code(at) { const key = at.toLowerCase();if (!codes.has(key)) codes.set(key, await provider.getCode(at, block.number));return codes.get(key); }
  const problems = [], statuses = [];
  if (await code(UNIVERSAL_CREATE2) !== UNIVERSAL_RUNTIME) problems.push('Canonical universal CREATE2 factory is absent or has a different runtime');
  if (await code(cfg.companySafe) === '0x') problems.push('The registered company Safe is not deployed on this chain');
  if (await provider.getBalance(plan.builder, block.number) === 0n) problems.push('Public builder wallet has no native gas funding');
  for (const at of [...new Set(plan.externalCode || [])]) if (await code(at) === '0x') problems.push(`Required external contract missing: ${at}`);
  let settlementMarket;
  if (plan.mode === 'new-network') {
    try { settlementMarket = await inspectSettlementMarket(plan, provider, block.number, code); }
    catch { problems.push('Cannot verify the Treasury settlement router, pair and fee at the reference block; check the RPC and the local Treasury-compatible route or adapter.'); }
  }
  for (const lib of plan.libraries || []) {
    const runtime = await code(lib.address);
    if (runtime !== '0x' && ethers.keccak256(runtime) !== lib.runtimeCodeHash) problems.push(`Portable library code mismatch: ${lib.name}`);
  }
  if (plan.mode === 'add-dex') {
    const c = new ethers.Interface(['function packageCommitment() view returns(bytes32)']);
    const actual = await provider.call({ to: plan.coordinator, data: c.encodeFunctionData('packageCommitment'), blockTag: block.number });
    if (actual.toLowerCase() !== c.encodeFunctionResult('packageCommitment', [plan.packageCommitment]).toLowerCase()) problems.push('Existing network is not initialized with this exact package');
  }
  for (const job of plan.jobs) {
    const completion = job.completion;
    if (await code(completion.codeAddress) === '0x') { statuses.push({ id: job.id, status: 'pending' });continue; }
    let status = 'complete';
    if (completion.codeHash && ethers.keccak256(await code(completion.codeAddress)) !== completion.codeHash) status = 'blocked';
    let pendingReads = 0;
    for (const check of completion.reads) {
      let actual;
      try { actual = await provider.call({ to: check.to, data: check.data, blockTag: block.number }); }
      catch { status = 'blocked';continue; }
      if (actual.toLowerCase() !== check.expectedReturnData.toLowerCase()) {
        if (check.allowZero && /^0x0{64}$/.test(actual)) {
          ++pendingReads;
          if (status !== 'blocked') status = 'pending';
        } else status = 'blocked';
      }
    }
    if (completion.atomicReads && pendingReads > 0 && pendingReads !== completion.reads.length) status = 'blocked';
    if (status === 'blocked') problems.push(`Existing deployment/state does not match job ${job.id}`);
    statuses.push({ id: job.id, status });
  }
  if ((await provider.getBlock(block.number))?.hash !== block.hash) throw Error('Canonical reference changed during preflight');
  return { checkedOnchain: true, status: problems.length ? 'blocked' : 'ready-for-fork-preflight', blockNumber: block.number, blockHash: block.hash,
    problems, jobs: statuses, settlementMarket, fundingVerified: false, next: 'Run preflight-remote-network.cjs for independent RPC agreement and sequential local gas simulation', networkBroadcast: false };
}

async function main(argv = process.argv.slice(2), dependencies = {}) {
  const o = {};
  for (let i = 0; i < argv.length; i++) {
    const key = argv[i];
    if (key === '--check-rpc') { if (o.check) throw Error('Duplicate option');o.check = true;continue; }
    if (!['--genesis', '--network', '--existing', '--dex', '--output', '--rpc-env'].includes(key) || !argv[i + 1] || o[key]) throw Error('Use --genesis received-genesis.json --network public-network-input.json --output new-package.json [--check-rpc --rpc-env NAME]');
    o[key] = argv[++i];
  }
  if (!o['--genesis'] || !o['--output'] || Boolean(o['--network']) === Boolean(o['--existing'])
    || o['--existing'] && !o['--dex'] || o['--network'] && o['--dex']) throw Error('Select one new-network or existing-network/new-DEX preparation');
  const load = file => JSON.parse(fs.readFileSync(file, 'utf8'));
  const genesis = load(o['--genesis']);
  const result = o['--existing'] ? prepareDexSuites({ genesis, existing: load(o['--existing']), input: load(o['--dex']) }) : prepareNetwork({ genesis, input: load(o['--network']) });
  if (o.check) {
    const url = o['--rpc-env'] && process.env[o['--rpc-env']];
    if (!dependencies.provider && !url) throw Error('Set a read-only RPC environment variable and pass --rpc-env NAME');
    const provider = dependencies.provider || new ethers.JsonRpcProvider(url);
    try { result.readiness = await inspectReadiness(result, provider); } finally { if (!dependencies.provider) provider.destroy(); }
  }
  fs.writeFileSync(o['--output'], JSON.stringify(result, null, 2) + '\n', { flag: 'wx' });
  (dependencies.write || process.stdout.write.bind(process.stdout))(`Prepared ${result.jobs.length} ordered transactions and ${result.modelCandidates.length} source model candidates. No signing or broadcasting.\n`);
  return result;
}
if (require.main === module) main().catch(error => { process.stderr.write(`Remote preparation failed: ${String(error.message).replace(/https?:\/\/[^\s]+/g, '<RPC>')}\n`);process.exitCode = 1; });
module.exports = { prepareNetwork, prepareDexSuites, inspectGenesis, inspectReadiness, main, SCHEMA, UNIVERSAL_RUNTIME, genericPrediction, saltFor };

'use strict';
// Shared, non-deployed Node encoding fixtures; real-contract validation uses forks.
const { ethers } = require('../../contract_commands');
const { merkle, SHARED_ROLES, UNIVERSAL_CREATE2 } = require('../prepare-extension-genesis.cjs');
const { buildTemplate } = require('../build-template');
const coder = ethers.AbiCoder.defaultAbiCoder();
const A = n => ethers.getAddress(ethers.zeroPadValue(ethers.toBeHex(n), 20));
const H = n => ethers.zeroPadValue(ethers.toBeHex(n), 32);
const configType = 'tuple(uint256 chainId,bytes32 network,uint256 sourceChainId,bytes32 sourceNetwork,address sourceGovernance,address sourceCatalogue,address sourceGateway,address sourceCommandJournal,bytes32 sourceCommandJournalCodeHash,address commandVerifier,address componentDeployer,bytes32 creationRoot,address founder,address companySafe,address settlementUsdc,address wrappedNative,uint24 nativeConversionFee,uint128 nativeConversionMaxInput,address finalityStore,address ethereumStateOracle,bytes32 homeConsensusPolicyHash,address ccipRouter,address sourceMembershipJournal,bytes32 sourceMembershipJournalCodeHash,address networkValidation,bytes32 networkValidationCreationHash,address installationValidation,bytes32 installationValidationCreationHash,bytes32 nativeOraclePolicyHash,address settlementUsdFeed)';
const componentsType = 'tuple(address registry,address voting,address exposure,address treasury,address safety,address principalWitness,address eligibilityMirror,address checkpointJournal,address admissionGuard,address treasuryMarketRisk,address nativeUsdFeed,address settlementUsdFeed)';
const policyType = 'tuple(uint256 chain,bytes32 network,uint8 kind,address anchor,bytes32 codeHash)';
const certType = 'tuple(bytes32 role,address component,bytes32 prefixHash,bytes arguments)';
const bindingsType = 'tuple(address founder,address governance,address registry,address voting,address exposure,address treasury,address uniswapFactory,address positionManager,address swapRouter,address settlementUsdc,address nativeUsdFeed,address localCompanySafe)';
const poolType = 'tuple(bytes32 modelId,uint24 fee,uint16 commissionBps,uint16 hedgeCriticalBps,uint32 hedgeAdjustCooldown)';
// Tiny constructor prefixes isolate encoding/planning tests. They are not
// deployed and do not substitute for the actual-source Base fork tests.
function genesis() {
  const abis = {
    REMOTE_COORDINATOR: [`constructor(${configType} c)`, `function initialize(${componentsType} c,${certType}[] certificates,${policyType} homePolicy)`, 'function packageCommitment() view returns(bytes32)',
      'function deployTreasury(bytes prefix,bytes arguments,bytes32 salt,bytes32[] proof) returns(address)',
      'function deploySuiteComponent(bytes prefix,bytes arguments,bytes32 salt,bytes32[] proof,bool validator,bytes32 protocol) returns(address)'],
    REMOTE_NETWORK_VALIDATION: [], REMOTE_INSTALL_VALIDATION: [],
    REGISTRY: ['constructor(address initialOwner)'], DEPOSITOR_VOTING: ['constructor(address registry)'], EXPOSURE_JOURNAL: ['constructor(address bootstrap)'],
    TREASURY: ['constructor(address usdc,address router,uint256 cap,bool enabled,uint256 amount)'],
    PRINCIPAL_WITNESS: [], OBJECTIVE_SAFETY: ['constructor(address governance,address witness)'],
    ELIGIBILITY_MIRROR: ['constructor(address receiver,address principalWitness)'], CHECKPOINT_JOURNAL: ['constructor(address exposure,address membership,bytes32 network)'],
    ADMISSION_GUARD: ['constructor(address bootstrap,address founder,address catalogue,address treasuryInstallationGuard)'],
    NATIVE_USD_FEED: ['constructor(address underlying,address sequencer,uint256 grace)'], STATE_VERIFIER: ['constructor(address roots)'],
    FINALITY_STORE: ['constructor(address bootstrap,address oracle,address router)', 'function configureRemoteAdmissions(address,bytes32)', 'function admissions() view returns(address)', 'function remoteBootstrapCallHash() view returns(bytes32)'],
    CHECKPOINT_RECEIVER: ['constructor(uint256 chain,bytes32 network,address journal,bytes32 codeHash,address verifier,uint64 maxLag)'],
    V3_FACTORY: ['constructor(address governance,address founder,address catalogue)', 'function familyVersion() view returns(bytes32)'],
    V3_VALIDATOR: [`constructor(${bindingsType} b,bytes32 feeds,bytes32 stable,address sequencer,address risk,address provider,address pool,bytes32[] leaves)`,
      'function configurationDomain() view returns(bytes32)', `function economicHash(${poolType} c) view returns(bytes32)`,
      `function dependencyDescriptor(${poolType} c,uint8 profile) view returns(bytes)`],
    MARKET_RISK: ['constructor(address registry)'],
  };
  const entries = Object.entries(SHARED_ROLES).map(([role, name], i) => ({ role, name, abi: abis[role], creationCode: '0x60' + (i + 1).toString(16).padStart(2, '0') + '6000f3' }));
  const runtime = '0x60016000', creationCode = '0x60046000f3', salt = H(19);
  const at = ethers.getCreate2Address(UNIVERSAL_CREATE2, salt, ethers.keccak256(creationCode));
  const libraries = [{ name: 'NativeLibrary', address: at, salt, creationCode, runtime, runtimeCodeHash: ethers.keccak256(runtime),
    transaction: { to: UNIVERSAL_CREATE2, data: ethers.concat([salt, creationCode]), value: '0' } }];
  entries.push({ role: 'PORTABLE_LIBRARIES', name: 'Genesis library runtime identities', creationCode: coder.encode(['address[]', 'bytes32[]'], [[at], [ethers.keccak256(runtime)]]) });
  const templates = [];
  for (const profile of [0, 1, 2]) {
    const names = ['PauseController', 'MultiUserVault', 'RangeManager', ...(profile === 1 ? ['AaveHedgeManager'] : []), 'RangeStrategyEngine', 'SecureBotModule', 'GovernanceFeeRebate'];
    const template = buildTemplate(names.map((name, i) => ({ name, artifact: { bytecode: { object: '0x60' + (40 + profile * 10 + i).toString(16) + '6000f3', linkReferences: {} } } })), profile, {});
    templates.push(template);
    for (const c of template.components) entries.push({ role: `POOL_${profile}_${c.index}`, name: c.name, creationCode: c.creationCode });
  }
  entries.push({ role: 'PROTECTED_TEMPLATES', name: 'Independent native template roots', creationCode: coder.encode(['bytes32[3]'], [templates.map(t => t.templateRoot)]) });
  return { schema: 'liquidhub.extension-genesis.v1', ...merkle(entries), templates, libraries,
    componentDeployerCreationCode: '0x60006000f3', componentDeployerAbi: ['constructor(bytes32 root)', 'function creationRoot() view returns(bytes32)',
      'function commitments(bytes32) view returns(bytes32)', 'function deploy(bytes32 role,bytes creationCode,bytes arguments,bytes32 salt,bytes32[] proof) returns(address)'] };
}
function input() {
  return { chainId: 8453, evm: true, builder: A(1), network: H(2), companySafe: A(3), founder: A(4), ethereumStateOracle: A(5), ccipRouter: A(6),
    source: { chainId: 42161, network: H(7), governance: A(8), catalogue: A(9), gateway: A(10), commandJournal: { address: A(11), codeHash: H(12) }, membershipJournal: { address: A(13), codeHash: H(14) } },
    homePolicy: { chain: 42161, network: H(7), kind: 2, anchor: A(15), codeHash: H(16) },
    settlement: { usdc: A(17), decimals: 6, wrappedNative: A(18), nativeConversionFee: 500, nativeConversionMaxInput: '20000000000000000', settlementUsdFeed: A(44), nativeUsdFeed: A(19), sequencerFeed: A(20) },
    dexes: [{ protocolId: 'SUSHISWAP_V3', factory: A(21), positionManager: A(22), swapRouter: A(23), usdFeedsRoot: H(24), aaveProvider: A(25), aavePool: A(26) }] };
}

module.exports = {genesis,input,A,H,configType,componentsType,policyType,certType,bindingsType,poolType};

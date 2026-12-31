'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { createRequire } = require('node:module');
let ethers;
try { ethers = require('ethers'); } catch { ethers = createRequire(path.join(__dirname, '../../../package.json'))('ethers'); }
const MULTICHAIN_CONTRACT_NAMES = {timeHistory:'GovernanceTimeHistory',exposureHub:'MultichainExposureHub',checkpointJournal:'GovernanceCheckpointJournal',finalityStore:'CanonicalFinalityStore',multichainFactory:'GovernanceMultichainFactory',stateVerifier:'FinalizedStateProofVerifier',eligibilityMirror:'GovernanceEligibilityMirror',checkpointReceiver:'FinalizedCheckpointReceiver',ethereumFinality:'EthereumFinalityOracle',rollupOracle:'RollupStateOracle',proofReceiver:'GovernanceProofChainReceiver',commandJournal:'GovernanceCommandJournal'};
Object.assign(MULTICHAIN_CONTRACT_NAMES,{coordinator:'RemotePoolCoordinator',incidentEmitter:'GovernanceRemoteIncidentEmitter',extensions:'GovernanceExtensionRegistry',codeIdentity:'ReceivedCodeIdentity',treasuryGuard:'GovernanceTreasuryInstallationGuard',networkAdmissions:'GovernanceNetworkAdmissions',networkPolicies:'GovernanceNetworkPolicyBook',companyFamilyPolicy:'CompanyRemoteFamilyPolicy',mirrorDeployer:'RemoteMirrorDeployer',mirrorConstructor:'RemoteFamilyMirrorConstructor',familyMirror:'GovernanceRemoteFamilyMirror',componentDeployer:'CanonicalComponentDeployer',componentProof:'CanonicalComponentProof'});
MULTICHAIN_CONTRACT_NAMES.installationBook = 'RemoteInstallationBook';
const OPTIONAL_CONTRACT_TARGETS=new Set(['factory','validator','rotation','marketObserver','depositorVoting','addressReview',...Object.keys(MULTICHAIN_CONTRACT_NAMES)]);
const CONTRACT_NAMES = {...MULTICHAIN_CONTRACT_NAMES, canonicalDeployer:'CanonicalSuiteDeployer', admissions:'GovernanceAdmissionRegistry', safety:'ObjectivePoolSafety', principalWitness:'LPPrincipalWitness', governance: 'TechnicalGovernance', membership: 'GovernanceMembership', exposure: 'GovernanceExposureJournal', catalogue: 'PoolCatalogue', addressReview:'PoolExternalAddressReview', capitalSnapshots: 'GovernanceCapitalSnapshots', snapshots: 'ElectorateSnapshots', gateway: 'GovernanceChainGateway', depositorVoting: 'DepositorVoting', factory:'ApprovedPoolFactory', validator:'UniswapV3SuiteValidator',rotation:'PoolDependencyRotation',marketObserver:'NativeV3StartupValidation' };
const MULTICHAIN_COMMANDS = Object.freeze({
 'pool/prove-remote-keeper':['addressReview','proveRemoteKeeper'],
 'installation/refresh-dependencies':['installationBook','refreshDependencyProofs'],
 'extensions/venue':['extensions','venue'],
 'extensions/publish-venue':['extensions','publishVenue'],
 'extensions/code-rule':['codeIdentity','rule'],
 'extensions/assert-code':['codeIdentity','assertIdentity'],
 'components/deploy':['componentDeployer','deploy'],
 'components/deploy-treasury':['componentDeployer','deployTreasury'],
 'components/deploy-suite':['componentDeployer','deploySuiteComponent'],
 'components/assert':['componentProof','assertComponent'],
 'network/prove-component':['componentProof','proveComponent'],
 'network/prove-code':['componentProof','proveCode'],
 'network/prove-runtime':['componentProof','proveRuntime'],
 'network/prove-safe':['componentProof','proveSafe'],
 'network/prove-handoff':['componentProof','proveSuiteHandoff'],
 'network/prepare':['networkAdmissions','prepareNetwork'],
 'network/read':['networkAdmissions','network'],
 'network/policy-assert':['networkAdmissions','assertNetworkPolicy'],
 'network/resources':['networkAdmissions','resourcePolicies'],
 'network/prepare-model':['networkAdmissions','prepareModel'],
 'network/prove-future-component':['mirrorConstructor','proveFutureComponent'],
 'network/prove-pool-family':['companyFamilyPolicy','proveNativePlanFamily'],
 'network/prove-company-pool-family':['companyFamilyPolicy','proveCompanyPlanFamily'],
 'company/receive-remote-family':['mirrorDeployer','createCompany'],
 'company/publish-installer-port':['companyFamilyPolicy','publishInstallerPort'],
 'company/quarantine-remote-model':['coordinator','quarantineModel'],
 'company/suspend-remote-dependency':['installationBook','setDependencySuspended'],
 'company/register-remote-vault':['coordinator','registerCompanyVault'],
 'company/authorize-receiver-recovery':['coordinator','authorizeReceiverRecovery'],
 'incident/bind-receiver':['incidentEmitter','bindReceiver'],
 'company/remote-family-policy':['companyFamilyPolicy','assertFamily'],
 'network/component':['componentProof','component'],
 'network/mirror-model':['familyMirror','remoteModel'],
 'network/mirror-bindings':['familyMirror','chainBindings'],
 'commands/installation':['commandJournal','publishInstallation'],
 'commands/capacity':['commandJournal','publishCapacity'],
 'commands/confirm-capacity':['commandJournal','confirmCapacity'],
 'coordinator/publish-capacity-state':['coordinator','publishCapacityState'],
 'validator/observe-protection-market':['marketObserver','observeProtectionMarket'],
 'network/prove-protection-market':['mirrorConstructor','proveProtectionMarket'],
 'coordinator/apply-capacity':['coordinator','applyCapacity'],
 'commands/retirement':['commandJournal','publishRetirement'],
 'commands/recover-pool':['commandJournal','publishPoolRecovery'],
 'commands/recover-installation':['commandJournal','publishInstallationRecovery'],
 'proof-receiver/receipt':['proofReceiver','applyReceipt'],
 'proof-receiver/safety':['proofReceiver','applySafety'],
 'proof-receiver/incident':['proofReceiver','submitIncident'],
 'proof-receiver/clearance':['proofReceiver','submitIncidentClearance'],
 'checkpoint/exposure':['checkpointJournal','publishExposure'],
 'checkpoint/refresh-source':['exposure','refresh'],
 'checkpoint/eligibility':['checkpointJournal','publishEligibility'],
 'checkpoint/rebate-identity':['checkpointJournal','publishRebateIdentity'],
 'identity/anchor':['principalWitness','anchor'],
 'identity/anchor-ancestors':['principalWitness','anchorAncestors'],
 'checkpoint/commitment':['checkpointJournal','commitments'],
 'multichain/create-receiver':['multichainFactory','createCheckpointReceiver'],
 'multichain/create-proof-receiver':['multichainFactory','createProofReceiver'],
 'multichain/exposure':['exposureHub','submitExposure'],
 'multichain/seal-epoch':['exposureHub','sealEpoch'],
 'multichain/refresh':['exposureHub','refreshAt'],
 'multichain/eligibility':['eligibilityMirror','submit'],
 'multichain/local-identity':['eligibilityMirror','submitLocalIdentity'],
 'multichain/reference':['exposureHub','snapshotTime'],
 'multichain/snapshot':['exposureHub','snapshot'],
 'multichain/round':['exposureHub','rounds'],
 'finality/prove-ethereum':['ethereumFinality','prove'],
 'finality/observe-op':['rollupOracle','observeOpStack'],
 'finality/observe-nitro':['rollupOracle','observeNitro'],
 'finality/observe-ethereum':['rollupOracle','observeEthereum'],
 'finality/revoke-op':['rollupOracle','observeOpRevocation'],
 'finality/relay':['rollupOracle','relay'],
 'finality/quote':['rollupOracle','quote'],
 'finality/root':['finalityStore','finalizedStateRoot'],
 'state-proof/adapter':['stateVerifier','adapters'],
});
const COMMANDS = Object.freeze({...MULTICHAIN_COMMANDS,
  'catalogue/deploy': ['canonicalDeployer','deploy'],
  'catalogue/deployer-market-risk': ['canonicalDeployer','marketRisk'],
  'catalogue/publication': ['admissions','publish'],
  'catalogue/candidate': ['admissions','candidate'],
  'catalogue/review': ['admissions','validateCandidate'],
  'catalogue/constitution': ['admissions','constitution'],
  'catalogue/configure': ['admissions','configure'],
  'catalogue/seal': ['admissions','seal'],
  'catalogue/dependencies': ['admissions','dependencyDescriptor'],
  'catalogue/publish-family-schema': ['admissions','publishFamilySchema'],
  'catalogue/dependency-approval': ['addressReview','approvedDependencies'],
  'catalogue/dependency-status': ['addressReview','dependencies'],
  'catalogue/enable-dependency-voting-with-seats': ['catalogue','enableDependencyVotingWithSeats'],
  'proposal/set-dependency-consent': ['capitalSnapshots','setDependencyBallotConsent'],
  'catalogue/set-dependency-voting': ['catalogue','setDependencyVoting'],
  'catalogue/dependency-voting-epoch': ['catalogue','dependencyVotingEpoch'],
  'catalogue/approve-dependencies': ['addressReview','approveDependencies'],
  'catalogue/approve-token': ['addressReview','approveToken'],
  'catalogue/approve-usd-oracle': ['addressReview','approveUsdOracle'],
  'catalogue/approve-replacement-router':['addressReview','approveReplacementRouter'],
  'catalogue/approve-replacement-venue':['addressReview','approveReplacementVenue'],
  'rotation/schedule':['rotation','scheduleReplacement'],
  'rotation/cancel':['rotation','cancelReplacement'],
  'rotation/execute':['rotation','executeReplacement'],
  'rotation/refresh-approval':['rotation','refreshApproval'],
  'rotation/pending':['rotation','pending'],
  'catalogue/approve-velora': ['addressReview','approveVelora'],
  'catalogue/approve-velora-executor': ['addressReview','approveVeloraExecutor'],
  'catalogue/approve-external-addresses': ['addressReview','approveExternalAddresses'],
  'catalogue/suspend-dependency': ['addressReview','setDependencySuspended'],
  'factory/qualify-external-route': ['validator','setExternalRouteEnvelope'],
  'factory/nominate-company-runner': ['validator','nominateCompanyRunner'],
  'factory/accept-company-runner': ['validator','acceptCompanyRunner'],
  'catalogue/recovery-anchor': ['admissions','recoveryAnchors'],
  'catalogue/register-recovery-authority': ['admissions','registerRecoveryAuthority'],
  'catalogue/register-chain-safe': ['admissions','registerChainSafe'],
  'catalogue/register-chain-transport': ['admissions','registerChainTransport'],
  'catalogue/register-chain-transport-adapter': ['admissions','registerChainTransportAdapter'],
  'catalogue/pin-chain-state-proof-adapter': ['stateVerifier','pinAdapter'],
  'catalogue/register-chain-usd-feeds-root': ['networkPolicies','registerChainUsdFeedsRoot'],
  'catalogue/register-chain-native-oracle': ['networkPolicies','registerChainNativeOracle'],
  'catalogue/register-chain-sequencer-feed': ['networkPolicies','registerChainSequencerFeed'],
  'catalogue/register-chain-aave-pair': ['networkPolicies','registerChainAavePair'],
  'catalogue/register-chain-risk': ['admissions','registerChainRisk'],
  'catalogue/register-chain-stable-pairs-root': ['networkPolicies','registerChainStablePairsRoot'],
  'catalogue/register-chain-consensus': ['admissions','registerChainConsensus'],
  'catalogue/register-chain-finality-client': ['finalityStore','pinVerifierPolicy'],
  'incident/check': ['safety','checkFault'],
  'incident/next': ['safety','nextObservationAt'],
  'incident/observe': ['safety','observe'],
  'incident/count': ['safety','incidentCount'],
  'incident/id': ['safety','incidentIds'],
  'incident/read': ['safety','incidents'],
  'incident/assert': ['safety','assertEvidence'],
  'incident/publish-family-safety': ['safety','publishFamilySafety'],
  'incident/principal': ['safety','reportPrincipalDrain'],
  'incident/anchor-ancestors': ['principalWitness','anchorAncestors'],
  'incident/anchor': ['principalWitness','anchor'],
  'bootstrap/prepare-electorate': ['governance', 'prepareBootstrapElectorate'],
  'bootstrap/replace-departed-nominee': ['governance', 'replaceDepartedBootstrapNominee'],
  'electorate/process': ['governance', 'processElectorate'],
  'capital/read': ['capitalSnapshots','snapshot'],
  'capital/weight': ['capitalSnapshots','weight'],
  'proposal/advance-review-order': ['capitalSnapshots','advanceReviewOrder'],
  'capital/qualification': ['exposure','votingCapital'],
  'application/seat': ['membership','admissionSeat'],
  'electorate/read': ['snapshots', 'snapshot'],
  'chain/publish-receiver': ['catalogue', 'publishChainReceiver'],
  'chain/retire-receiver': ['catalogue', 'retireChainReceiver'],
  'chain/revoke-predecessor-receiver':['catalogue','revokePredecessorReceiver'],
  'chain/request-installation': ['governance', 'requestRemoteInstallation'],
  'depositor/maturities': ['depositorVoting', 'processMaturities'],
  'depositor/finalize': ['depositorVoting', 'finalize'],
  'depositor/execute': ['depositorVoting', 'execute'],
  'depositor/release': ['depositorVoting', 'release'],
  'depositor/invalidate': ['depositorVoting', 'invalidate'],
  'gateway/relay': ['gateway', 'relayEnvelope'],
  'gateway/cancel-unrelayed-retirement': ['gateway', 'cancelUnrelayedRetirement'],
  'gateway/receipt': ['gateway', 'deliverReceipt'],
  'gateway/safety': ['gateway', 'reportRemoteSafety'],
  'gateway/recovery-state': ['gateway', 'recoveryStateHash'],
  'gateway/recover': ['gateway', 'recoverPoolReceiver'],
  'gateway/installation-recovery-state': ['gateway', 'installationRecoveryStateHash'],
  'gateway/recover-installation': ['gateway', 'recoverInstallationReceiver'],
  'snapshots/opened-count': ['snapshots', 'openedBallotCount'],
  'snapshots/opened': ['snapshots', 'openedBallots'],
  'status': ['governance', 'installationSealed'],
  'members/count': ['governance', 'activeMemberCount'],
  'members/pending-exclusions': ['membership', 'pendingExclusions'],
  'members/seat': ['membership', 'seats'],
  'members/status': ['governance', 'isEligibleMember'],
  'members/missed': ['governance', 'missedVotesForSeat'],
  'members/observe': ['governance', 'observe'],
  'members/observe-batch': ['governance', 'observeBatch'],
  'members/qualification': ['membership', 'account'],
  'members/rotate-consent': ['governance', 'consentRotation'],
  'members/rotate': ['governance', 'rotateWallet'],
  'members/rotate-founder': ['membership', 'rotateFounderWallet'],
  'members/recovery-read': ['governance', 'walletRecovery'],
  'members/recovery-configure': ['governance', 'configureWalletRecovery'],
  'members/recovery-request': ['governance', 'requestWalletRecovery'],
  'members/recovery-cancel': ['governance', 'cancelWalletRecovery'],
  'members/recovery-execute': ['governance', 'executeWalletRecovery'],
  'proposal/author-ready': ['governance', 'nextTechnicalOpening'],
  'members/resign': ['membership', 'resign'],
  'members/claim-bootstrap': ['governance', 'claimBootstrapSeat'],
  'financial/sync': ['membership', 'syncFinancialAvailability'],
  'application/submit': ['membership', 'submitApplication'],
  'application/read': ['membership', 'applications'],
  'application/queue': ['membership', 'queueAdmission'],
  'application/open': ['membership', 'openAdmission'],
  'application/process': ['membership', 'processAdmissions'],
  'application/next': ['membership', 'nextAdmission'],
  'proposal/deadline': ['governance', 'decisionDeadline'],
  'gateway/retirement-progress': ['gateway', 'retirementProgress'],
  'instance/deadline': ['catalogue', 'instanceDeadline'],
  'proposal/read': ['governance', 'proposal'],
  'proposal/create': ['governance', 'propose'],
  'proposal/pool-prerequisite': ['governance', 'proposeFactoryPrerequisite'],
  'proposal/founder-factory-prerequisite': ['governance', 'proposeFactoryPrerequisite'],
  'proposal/founder-factory-active': ['governance', 'founderFactoryPhaseActive'],
  'proposal/founder-factory-intent': ['governance', 'founderFactoryIntentByInstance'],
  'proposal/support': ['governance', 'support'],
  'company/approve-remote-model': ['coordinator','approveCompanyModel'],
  'company/register': ['governance','registerCompanyPool'],
  'company/chain-receiver': ['gateway','configureCompanyReceiver'],
  'company/register-remote': ['gateway','registerCompanyRemotePool'],
  'company/remote-started': ['gateway','markCompanyRemotePoolStarted'],
  'proposal/invalidate': ['governance','invalidateProposal'],
  'proposal/settle-attendance': ['governance','settleAttendance'],
  'challenge/support': ['governance','supportChallenge'],
  'challenge/vote': ['governance','castChallengeVote'],
  'challenge/resolve': ['governance','resolveChallenge'],
  'challenge/read': ['governance','challenge'],
  'development/fund': ['governance','fundDevelopment'],
  'development/accept': ['governance','acceptDevelopment'],
  'development/refund': ['governance','refundDevelopment'],
  'development/read': ['governance','project'],
  'model/quarantine': ['catalogue','setModelQuarantine'],
  'proposal/withdraw': ['governance', 'withdrawProposal'],
  'proposal/open-next': ['governance', 'openNextTechnical'],
  'vote': ['governance', 'castVote'],
  'finalize': ['governance', 'finalize'],
  'restart-tied': ['governance', 'restartTied'],
  'execute': ['governance', 'execute'],
  'exposure/read': ['exposure', 'snapshot'],
  'quorum/read': ['exposure', 'sensitiveQuorumPolicy'],
  'quorum/schedule': ['exposure', 'scheduleSensitiveQuorum'],
  'quorum/cancel': ['exposure', 'cancelSensitiveQuorum'],
  'exposure/refresh': ['exposure', 'refresh'],
  'factory/start': ['factory', 'start'],
  'factory/advance': ['factory', 'advance'],
  'factory/finish': ['factory', 'finish'],
  'factory/publish': ['catalogue', 'publishFactory'],
  'factory/retire': ['catalogue', 'retireFactory'],
  'model/publish': ['catalogue', 'publishModel'],
  'model/retire': ['catalogue', 'retireModel'],
  'configuration/publish': ['catalogue', 'publishConfiguration'],
  'configuration/read': ['catalogue', 'configuration'],
  'model/read': ['catalogue', 'model'],
  'instance/read': ['catalogue', 'authorization'],
  'instance/expire': ['catalogue', 'materializeExpiry'],
  'protection/process': ['catalogue', 'processProtection'],
  'protection/read': ['catalogue', 'protectionInfo'],
  'protection/witness': ['catalogue', 'protectionWitness'],
  'protection/check-witness': ['addressReview', 'assertProtectionWitness'],
  'protection/refresh-witness': ['catalogue', 'refreshProtectionWitness'],
  'protection/approve': ['catalogue', 'approveProtection'],
  'risk/report': ['catalogue', 'reportRisk'],
});
function loadManifest(filename) {
  const manifest = JSON.parse(fs.readFileSync(filename, 'utf8'));
  if (manifest.schemaVersion !== 1 || !Number.isSafeInteger(manifest.chainId) || manifest.chainId <= 0) throw new Error('Invalid governance manifest');
  // Received Source manifests use the real contract name; never send this
  // company-only call to the Arbitrum Governor's compatibility alias.
  if (!manifest.contracts?.coordinator && manifest.contracts?.RemotePoolCoordinator) {
    manifest.contracts.coordinator = manifest.contracts.RemotePoolCoordinator;
  }
  if (!manifest.contracts?.installationBook && manifest.contracts?.RemoteInstallationBook) {
    manifest.contracts.installationBook = manifest.contracts.RemoteInstallationBook;
  }
  for (const key of ['checkpointJournal','eligibilityMirror','principalWitness','exposure','rotation']) {
    const name = CONTRACT_NAMES[key], entry = manifest.contracts?.[name];
    if (!manifest.contracts?.[key] && entry?.name === name) manifest.contracts[key] = entry;
  }
  return manifest;
}
function buildCommand(command, args, manifest, abis) {
  const spec = COMMANDS[command];
  if (!spec || !Array.isArray(args)) throw new Error('Unknown command or invalid JSON argument array');
  if (command.startsWith('quorum/') && manifest.chainId !== 42161) throw new Error('Use the Arbitrum governance manifest for quorum actions');
  if (command === 'quorum/schedule' && (args.length !== 1 || !/^\d{4}$/.test(String(args[0])) || Number(args[0]) < 3300 || Number(args[0]) > 5000)) {
    throw new Error('Sensitive financial quorum must be 3300–5000 basis points');
  }
  if (command === 'quorum/cancel' && (args.length !== 1 || !/^[1-9]\d{0,19}$/.test(String(args[0])) ||
    (typeof args[0] === 'number' && !Number.isSafeInteger(args[0])))) {
    throw new Error('Use the pending change ID from quorum/read');
  }
  const [target, method] = spec;
  const item = manifest.contracts?.[target];
  if (item?.name !== CONTRACT_NAMES[target] || !ethers.isAddress(item.address) || item.address === ethers.ZeroAddress) throw new Error(`Missing verified ${target} address`);
  const iface = new ethers.Interface(abis[item.name]);
  const fragment = iface.getFunction(method);
  const data = iface.encodeFunctionData(fragment, args);
  return { target, method, to: ethers.getAddress(item.address), data, readOnly: ['view', 'pure'].includes(fragment.stateMutability), iface, fragment };
}
function parseArgs(argv) {
  const flags = { command: argv[0] || 'help', args: [] };
  for (let i = 1; i < argv.length; i++) {
    if (argv[i] === '--send') flags.send = true;
    else if (argv[i] === '--simulate') flags.simulate = true;
    else if (argv[i] === '--args') flags.args = JSON.parse(argv[++i]);
    else if (['--manifest', '--rpc', '--from', '--prepared', '--job', '--value', '--max-fee'].includes(argv[i])) flags[argv[i].slice(2)] = argv[++i];
    else throw new Error('Unknown command option');
  }
  if(flags.value!==undefined&&(!/^\d{1,78}$/.test(flags.value)||BigInt(flags.value)>=2n**256n||flags.command!=='finality/relay'))throw Error('Only an exact caller-paid finality relay fee is accepted');
  return flags;
}
function preparedMultichainJob(filename,index,command,chainId){
  if(fs.statSync(filename).size>8*1024*1024||!/^\d+$/.test(String(index)))throw Error('Invalid prepared proof job');
  const parsed=JSON.parse(fs.readFileSync(filename,'utf8')),input=parsed.jobPacket||parsed,job=input.jobs?.[Number(index)];
  if(input.schema!=='liquidhub.multichain.jobs.v1'||Number(input.chainId)!==Number(chainId)||!job||job.command!==command
    ||!Object.hasOwn(MULTICHAIN_COMMANDS,command)||!Array.isArray(job.args))throw Error('Prepared proof job mismatch');
  const value=String(job.value||'0');if(!/^\d{1,78}$/.test(value)||BigInt(value)>=2n**256n||(value!=='0'&&command!=='finality/relay'))throw Error('Invalid proof relay fee');
  return {args:job.args,value};
}
function preparedWitnessArgs(filename,index,command){
  if(!/^incident\/(?:anchor|anchor-ancestors|principal)$/.test(command)||fs.statSync(filename).size>8*1024*1024||!/^\d+$/.test(String(index)))throw Error('Invalid prepared incident job');
  const file=JSON.parse(fs.readFileSync(filename,'utf8')),job=file.jobs?.[Number(index)];
  if(file.schema!=='liquidhub.lp-principal-witness.v1'||file.chainId!==42161||!job||job.command!==command||!Array.isArray(job.args))throw Error('Prepared incident job mismatch');
  return job.args;
}
async function run(argv = process.argv.slice(2), env = process.env, dependencies = {}) {
  const flags = parseArgs(argv);
  if (flags.command === 'help') { process.stdout.write(`Commands:\n${Object.keys(COMMANDS).join('\n')}\nDefault: prepare calldata only. --simulate uses a read-only eth_call. --send explicitly broadcasts using GOVERNANCE_PRIVATE_KEY.\n`); return; }
  const manifest = loadManifest(flags.manifest || env.GOVERNANCE_MANIFEST || path.join(__dirname, 'deployments/manifest.sample.json'));
  if(flags.prepared){
    if(flags.args.length||flags.value)throw Error('Choose prepared jobs or explicit arguments');
    if(Object.hasOwn(MULTICHAIN_COMMANDS,flags.command)){const prepared=preparedMultichainJob(flags.prepared,flags.job??0,flags.command,manifest.chainId);flags.args=prepared.args;flags.value=prepared.value;}
    else flags.args=preparedWitnessArgs(flags.prepared,flags.job??0,flags.command);
  }
  const value=flags.value||'0';
  const maximumFee=flags['max-fee']||env.GOVERNANCE_MAX_RELAY_FEE_WEI||'1000000000000000';
  if(!/^\d{1,78}$/.test(maximumFee)||BigInt(maximumFee)>=2n**256n)throw Error('Invalid explicit relay fee cap');
  if(flags.send&&BigInt(value)>BigInt(maximumFee))throw Error('Relay fee exceeds the operator cap; default 0.001 ETH, override --max-fee explicitly');
  const abis = JSON.parse(fs.readFileSync(path.join(__dirname, 'abi.json'), 'utf8'));
  const cmd = buildCommand(flags.command, flags.args, manifest, abis);
  if (!cmd.readOnly && !flags.simulate && !flags.send) {
    process.stdout.write(JSON.stringify({ chainId: manifest.chainId, to: cmd.to, data: cmd.data, value }, null, 2) + '\n'); return;
  }
  const rpc = flags.rpc || env.GOVERNANCE_RPC_URL;
  if (!rpc) throw new Error('An operator-selected GOVERNANCE_RPC_URL is required');
  const provider = dependencies.provider || new ethers.JsonRpcProvider(rpc);
  const network = await provider.getNetwork();
  if (network.chainId !== BigInt(manifest.chainId)) throw new Error('RPC chainId does not match the manifest');
  const runtime = await provider.getCode(cmd.to);
  const expected = manifest.contracts[cmd.target].codeHash;
  if (runtime === '0x' || (expected && ethers.keccak256(runtime) !== expected)) throw new Error('Contract runtime does not match manifest');
  if (cmd.readOnly || flags.simulate) {
    const output = await provider.call({ to: cmd.to, data: cmd.data, value, ...(flags.from ? { from: ethers.getAddress(flags.from) } : {}) });
    const decoded = cmd.iface.decodeFunctionResult(cmd.fragment, output);
    process.stdout.write(JSON.stringify(decoded, (_, v) => typeof v === 'bigint' ? v.toString() : v, 2) + '\n'); return;
  }
  if (!env.GOVERNANCE_PRIVATE_KEY) throw new Error('Explicit --send requires GOVERNANCE_PRIVATE_KEY');
  const signer = dependencies.signer || new ethers.Wallet(env.GOVERNANCE_PRIVATE_KEY, provider);
  const {GovernanceTransactions,stateDirectory}=require('./automation/signer-transactions');
  const sender=new GovernanceTransactions({provider,signer,ethers,chainId:manifest.chainId,stateDir:stateDirectory(env)});
  const tx=await sender.execute(flags.command,async()=>{
    await provider.call({from:signer.address,to:cmd.to,data:cmd.data,value});
    return {to:cmd.to,data:cmd.data,value};
  });
  (dependencies.write||process.stdout.write.bind(process.stdout))(JSON.stringify({transactionHash:tx.transactionHash})+'\n');
}
if (require.main === module) run().catch(() => { process.stderr.write('Governance command failed; check arguments, authorization, manifest and RPC availability. No credentials are logged.\n'); process.exitCode = 1; });
module.exports = { MULTICHAIN_COMMANDS, MULTICHAIN_CONTRACT_NAMES, OPTIONAL_CONTRACT_TARGETS, preparedMultichainJob, COMMANDS, CONTRACT_NAMES, loadManifest, buildCommand, parseArgs, preparedWitnessArgs, run, ethers };

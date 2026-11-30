'use strict';
const fs=require('node:fs'),path=require('node:path');const{ethers}=require('../contract_commands');
function receivedGenesis(genesis,binding){
 if(genesis?.schema!=='liquidhub.extension-genesis.v1'||genesis.networkBroadcast!==false||genesis.creationRoot!==binding.creationRoot
   ||!Array.isArray(genesis.roles)||!Array.isArray(genesis.libraries)||!Array.isArray(genesis.protectedTemplates)||genesis.protectedTemplates.length!==3)throw Error('Use the exact received extension genesis');
 const rules=genesis.codeIdentity?.rules,ids=genesis.codeIdentity?.ids;
 if(!Array.isArray(ids)||!Array.isArray(rules)||ids.length===0||ids.length!==rules.length)throw Error('Received genesis code families missing');
 const type='tuple(bytes32 normalizedHash,uint32 size,uint32[] offsets,uint8[] lengths,uint8 role)[]';
 const constitution=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32[]',type],[ids,rules]));
 if(constitution!==binding.codeIdentityConstitution)throw Error('Received genesis code identities differ');
 const text=JSON.stringify(genesis,null,2)+'\n';
 return{descriptor:{creationRoot:genesis.creationRoot,codeIdentityConstitution:constitution,contentHash:ethers.keccak256(ethers.toUtf8Bytes(text)),file:'pools/governance/ARB/deployments/extension-genesis-'+genesis.creationRoot.slice(2)+'.json'},text};
}
async function exportManifest(source,provider,deploymentBlock,options={}){
 if(source.schemaVersion!==1||!Number.isSafeInteger(deploymentBlock)||deploymentBlock<=0)throw new Error('Supply the earliest receipt deployment block');
 if((await provider.getNetwork()).chainId!==BigInt(source.chainId))throw new Error('Wrong chain');
 const entry=source.contracts?.governance;if(entry?.name!=='TechnicalGovernance'||!ethers.isAddress(entry.address))throw new Error('Governor missing');
 const abis=JSON.parse(fs.readFileSync(path.resolve(__dirname,'../abi.json'),'utf8'));const g=new ethers.Contract(entry.address,abis.TechnicalGovernance,provider);
 const derived={governance:['TechnicalGovernance',entry.address],membership:['GovernanceMembership',await g.membership()],exposure:['GovernanceExposureJournal',await g.exposure()],catalogue:['PoolCatalogue',await g.catalogue()],snapshots:['ElectorateSnapshots',await g.electorateSnapshots()],gateway:['GovernanceChainGateway',await g.chainGateway()],depositorVoting:['DepositorVoting',await g.localVoting()],registry:['LiquidHubVaultRegistry',await g.registry()],treasury:['Treasury',await g.bounty()]};
 const catalogue=new ethers.Contract(derived.catalogue[1],abis.PoolCatalogue,provider);derived.admissions=['GovernanceAdmissionRegistry',await catalogue.admissionRegistry()];
 derived.addressReview=['PoolExternalAddressReview',await catalogue.externalAddressReview()];
 const addressReview=new ethers.Contract(derived.addressReview[1],abis.PoolExternalAddressReview,provider);
 if(String(await addressReview.catalogue()).toLowerCase()!==derived.catalogue[1].toLowerCase()
   ||String(await addressReview.founder()).toLowerCase()!==String(await catalogue.founder()).toLowerCase())throw Error('Safe address review binding mismatch');
 const admissions=new ethers.Contract(derived.admissions[1],abis.GovernanceAdmissionRegistry,provider);
 derived.treasuryGuard=['GovernanceTreasuryInstallationGuard',await admissions.treasuryInstallationGuard()];
 const extensionsAddress=await admissions.extensions(),networkAdmissionsAddress=await admissions.networkAdmissions();
 if(extensionsAddress!==ethers.ZeroAddress){
  if(String(await addressReview.decoder()).toLowerCase()!==String(extensionsAddress).toLowerCase())throw Error('Dependency decoder extension mismatch');
  const extensions=new ethers.Contract(extensionsAddress,abis.GovernanceExtensionRegistry,provider);
  if(String(await extensions.admissions()).toLowerCase()!==derived.admissions[1].toLowerCase())throw Error('Execution extensions admission mismatch');
  derived.extensions=['GovernanceExtensionRegistry',extensionsAddress];derived.codeIdentity=['ReceivedCodeIdentity',await extensions.codeIdentity()];
  if(derived.codeIdentity[1]===ethers.ZeroAddress)throw Error('Execution code identity mismatch');
 }
 const deployer=await admissions.canonicalDeployer();const components=[];
 if(deployer!==ethers.ZeroAddress){
  const canonical=new ethers.Contract(deployer,abis.CanonicalSuiteDeployer,provider);
  if((await canonical.registry()).toLowerCase()!==derived.admissions[1].toLowerCase())throw Error('Canonical deployer registry mismatch');
  derived.canonicalDeployer=['CanonicalSuiteDeployer',deployer];
  const risk=ethers.getAddress(await canonical.marketRisk()),code=await provider.getCode(risk);
  if(code==='0x')throw Error('Canonical risk runtime missing');
  components.push({name:'UniswapV3MarketRisk',address:risk,codeHash:ethers.keccak256(code)});
  const riskReader=new ethers.Contract(risk,['function startupValidation() view returns(address)'],provider);
  const startup=ethers.getAddress(await riskReader.startupValidation()),startupCode=await provider.getCode(startup);
  if(startupCode==='0x')throw Error('Native V3 startup validator runtime missing');
  components.push({name:'NativeV3StartupValidation',address:startup,codeHash:ethers.keccak256(startupCode)});
 }
 const membership=new ethers.Contract(derived.membership[1],abis.GovernanceMembership,provider);
 const safe=ethers.getAddress(await g.founder()),voter=ethers.getAddress(await membership.founder());
 if(options.expectedSafe&&(!ethers.isAddress(options.expectedSafe)||safe.toLowerCase()!==options.expectedSafe.toLowerCase()))throw Error('Governance Safe differs from configured SAFE_ADDRESS');
 if(safe===ethers.ZeroAddress||voter===ethers.ZeroAddress||safe.toLowerCase()===voter.toLowerCase()
   ||String(await membership.companySafe()).toLowerCase()!==safe.toLowerCase()
   ||String(await catalogue.founder()).toLowerCase()!==safe.toLowerCase()
   ||BigInt(await membership.memberSeat(safe))!==0n)throw Error('Founder Safe and voting wallet bindings mismatch');
 if(String(await membership.governance()).toLowerCase()!==entry.address.toLowerCase()
   ||String(await catalogue.governance()).toLowerCase()!==entry.address.toLowerCase())throw Error('Governance component reverse binding mismatch');
 derived.timeHistory=['GovernanceTimeHistory',await membership.timeHistory()];
 const exposure=new ethers.Contract(derived.exposure[1],abis.GovernanceExposureJournal,provider);
 derived.capitalSnapshotBuilder=['GovernanceCapitalSnapshotBuilder',await exposure.capitalSnapshotBuilder()];
 const hubAddress=await exposure.multichainHub();
 if(hubAddress!==ethers.ZeroAddress){
  const hub=new ethers.Contract(hubAddress,abis.MultichainExposureHub,provider);
  if(String(await hub.localJournal()).toLowerCase()!==derived.exposure[1].toLowerCase()||String(await hub.admissions()).toLowerCase()!==derived.admissions[1].toLowerCase())throw Error('Multichain hub bindings mismatch');
  derived.exposureHub=['MultichainExposureHub',hubAddress];
  const gateAddress=await hub.activationGate();
  if(gateAddress===ethers.ZeroAddress)throw Error('Multichain activation gate missing');
  const gate=new ethers.Contract(gateAddress,abis.GovernanceChainActivationGate,provider);
  if(String(await gate.hub()).toLowerCase()!==hubAddress.toLowerCase()
    ||String(await gate.membership()).toLowerCase()!==derived.membership[1].toLowerCase())
    throw Error('Multichain activation gate binding mismatch');
  derived.chainActivationGate=['GovernanceChainActivationGate',gateAddress];
  const factoryEntry=source.contracts?.multichainFactory,journalEntry=source.contracts?.checkpointJournal;
  if(factoryEntry?.name!=='GovernanceMultichainFactory'||!ethers.isAddress(factoryEntry.address)||journalEntry?.name!=='GovernanceCheckpointJournal'||!ethers.isAddress(journalEntry.address))throw Error('Multichain port receipts required');
  const factory=new ethers.Contract(factoryEntry.address,abis.GovernanceMultichainFactory,provider);
  if(String(await factory.admissions()).toLowerCase()!==derived.admissions[1].toLowerCase())throw Error('Multichain factory admission mismatch');
  derived.multichainFactory=['GovernanceMultichainFactory',factoryEntry.address];
  derived.finalityStore=['CanonicalFinalityStore',await factory.finality()];derived.stateVerifier=['FinalizedStateProofVerifier',await factory.verifier()];
  const roots=new ethers.Contract(derived.finalityStore[1],abis.CanonicalFinalityStore,provider);
  const verifier=new ethers.Contract(derived.stateVerifier[1],abis.FinalizedStateProofVerifier,provider);
  if(String(await roots.admissions()).toLowerCase()!==derived.admissions[1].toLowerCase()||String(await verifier.roots()).toLowerCase()!==derived.finalityStore[1].toLowerCase())throw Error('Multichain proof source mismatch');
  const journal=new ethers.Contract(journalEntry.address,abis.GovernanceCheckpointJournal,provider);
  if(String(await journal.exposure()).toLowerCase()!==derived.exposure[1].toLowerCase()||String(await journal.membership()).toLowerCase()!==derived.membership[1].toLowerCase()||await journal.network()===ethers.ZeroHash)throw Error('Checkpoint exporter binding mismatch');
  derived.checkpointJournal=['GovernanceCheckpointJournal',journalEntry.address];
 }
 let genesisExport;
 if(networkAdmissionsAddress!==ethers.ZeroAddress){
  if(!derived.multichainFactory||!derived.extensions)throw Error('Network admission ports missing');
  const module=new ethers.Contract(networkAdmissionsAddress,abis.GovernanceNetworkAdmissions,provider);
  if(String(await module.admissions()).toLowerCase()!==derived.admissions[1].toLowerCase()
    ||String(await module.receiverFactory()).toLowerCase()!==derived.multichainFactory[1].toLowerCase()
    ||String(await module.exposureHub()).toLowerCase()!==derived.exposureHub[1].toLowerCase()
    ||String(await module.membershipJournal()).toLowerCase()!==derived.checkpointJournal[1].toLowerCase()
    ||String(await module.codeIdentity()).toLowerCase()!==derived.codeIdentity[1].toLowerCase())throw Error('Network admission bindings mismatch');
  derived.networkAdmissions=['GovernanceNetworkAdmissions',networkAdmissionsAddress];derived.componentProof=['CanonicalComponentProof',await module.componentProof()];
  derived.mirrorDeployer=['RemoteMirrorDeployer',await module.mirrorDeployer()];derived.commandJournal=['GovernanceCommandJournal',await module.commandJournal()];
  derived.networkPolicies=['GovernanceNetworkPolicyBook',await module.policyBook()];
  const policies=new ethers.Contract(derived.networkPolicies[1],abis.GovernanceNetworkPolicyBook,provider);
  if(String(await policies.parent()).toLowerCase()!==networkAdmissionsAddress.toLowerCase()
    ||String(await policies.admissions()).toLowerCase()!==derived.admissions[1].toLowerCase()
    ||String(await policies.finality()).toLowerCase()!==derived.finalityStore[1].toLowerCase()
    ||await policies.homeNetwork()!==await module.homeNetwork())throw Error('Network policy book bindings mismatch');
  const proof=new ethers.Contract(derived.componentProof[1],abis.CanonicalComponentProof,provider),mirrors=new ethers.Contract(derived.mirrorDeployer[1],abis.RemoteMirrorDeployer,provider);
  derived.companyFamilyPolicy=['CompanyRemoteFamilyPolicy',await mirrors.companyPolicy()];
  derived.mirrorConstructor=['RemoteFamilyMirrorConstructor',await mirrors.mirrorConstructor()];
  const companyPolicy=new ethers.Contract(derived.companyFamilyPolicy[1],abis.CompanyRemoteFamilyPolicy,provider);
  const mirrorConstructor=new ethers.Contract(derived.mirrorConstructor[1],abis.RemoteFamilyMirrorConstructor,provider);
  if(String(await companyPolicy.mirrorDeployer()).toLowerCase()!==derived.mirrorDeployer[1].toLowerCase()
    ||String(await companyPolicy.admissions()).toLowerCase()!==derived.admissions[1].toLowerCase()
    ||String(await companyPolicy.policyBook()).toLowerCase()!==derived.networkPolicies[1].toLowerCase()
    ||await companyPolicy.creationRoot()!==await proof.creationRoot()
    ||String(await mirrorConstructor.deployer()).toLowerCase()!==derived.mirrorDeployer[1].toLowerCase())throw Error('Company remote family policy binding mismatch');
  const reference=source.contracts?.componentDeployer;
  if(reference?.name!=='CanonicalComponentDeployer'||!ethers.isAddress(reference.address)||reference.address===ethers.ZeroAddress)throw Error('Canonical component deployer receipt required');
  const canonicalComponents=new ethers.Contract(reference.address,abis.CanonicalComponentDeployer,provider);
  if(String(await proof.verifier()).toLowerCase()!==derived.stateVerifier[1].toLowerCase()
    ||String(await proof.parent()).toLowerCase()!==networkAdmissionsAddress.toLowerCase()
    ||String(await proof.admissions()).toLowerCase()!==derived.admissions[1].toLowerCase()
    ||String(await proof.codeIdentity()).toLowerCase()!==derived.codeIdentity[1].toLowerCase()
    ||String(await mirrors.owner()).toLowerCase()!==networkAdmissionsAddress.toLowerCase()
    ||await canonicalComponents.creationRoot()!==await proof.creationRoot()
    ||ethers.keccak256(await provider.getCode(reference.address))!==await proof.deployerCodeHash())throw Error('Canonical component provenance mismatch');
  const commands=new ethers.Contract(derived.commandJournal[1],abis.GovernanceCommandJournal,provider);
  if(String(await commands.gateway()).toLowerCase()!==derived.gateway[1].toLowerCase()
    ||String(await commands.catalogue()).toLowerCase()!==derived.catalogue[1].toLowerCase())throw Error('Command journal bindings mismatch');
  derived.componentDeployer=['CanonicalComponentDeployer',reference.address];
  if(options.genesis){
   const identity=new ethers.Contract(derived.codeIdentity[1],abis.ReceivedCodeIdentity,provider);
   genesisExport=receivedGenesis(options.genesis,{creationRoot:await proof.creationRoot(),codeIdentityConstitution:await identity.constitution()});
   for(const root of options.genesis.protectedTemplates)if(!await admissions.protectedTemplates(root))throw Error('Portable template missing from the received constitution');
  }
 }
 if(options.genesis&&!genesisExport)throw Error('Extension ports must be received before exporting their genesis');
 const electorate=new ethers.Contract(derived.snapshots[1],abis.ElectorateSnapshots,provider);derived.capitalSnapshots=['GovernanceCapitalSnapshots',await electorate.capitalSnapshots()];
 derived.safety=['ObjectivePoolSafety',await g.safetyVerifier()];
 const safety=new ethers.Contract(derived.safety[1],abis.ObjectivePoolSafety,provider);derived.principalWitness=['LPPrincipalWitness',await safety.principalWitness()];
 for(const key of ['factory','validator','marketRisk'])if(source.contracts?.[key])derived[key]=[source.contracts[key].name,source.contracts[key].address];
 const contracts={};for(const[key,[name,address]]of Object.entries(derived)){if(address===ethers.ZeroAddress)throw new Error('Complete typed bindings before export');const code=await provider.getCode(address);if(code==='0x')throw new Error('Missing runtime');contracts[key]={name,address:ethers.getAddress(address),codeHash:ethers.keccak256(code)};}
 const libraries={};for(const[name,item]of Object.entries(source.libraries||{})){if(!/^[A-Za-z0-9_:/.\-]+$/.test(name)||!ethers.isAddress(item.address)||item.address===ethers.ZeroAddress)throw new Error('Missing library receipt');const code=await provider.getCode(item.address);if(code==='0x')throw new Error('Missing linked runtime');libraries[name]={address:ethers.getAddress(item.address),codeHash:ethers.keccak256(code)};}
 const registry=new ethers.Contract(derived.registry[1],['function governancePools(address) view returns(address engine,address hedge,bytes32 modelId,uint8 profile,uint8 lifecycle,bool counted,bool safetyClosed)'],provider);
 const pools=[];
 for(const p of source.pools||[]){
  const vault=ethers.getAddress(p.vault||p.vaultAddress);if(!/^[A-Z0-9][A-Z0-9_-]{0,63}$/.test(p.id))throw new Error('Invalid pool id');
  const state=await registry.governancePools(vault);const native=new ethers.Contract(vault,['function feeRebate() view returns(address)'],provider);
  const profile=['EXPOSED','DN','STABLE'][Number(state.profile)];if(state.engine===ethers.ZeroAddress||!profile||state.modelId===ethers.ZeroHash)throw new Error('Unregistered pool');
  pools.push({id:p.id,vault,engine:state.engine,hedge:state.hedge,rebate:await native.feeRebate(),modelId:state.modelId,profile});
 }
 const factoryInputs=[...(source.factories||[])];if(contracts.factory&&!factoryInputs.some(f=>f.address?.toLowerCase()===contracts.factory.address.toLowerCase()))factoryInputs.push({address:contracts.factory.address,name:contracts.factory.name});
 const factories=[];for(const f of factoryInputs){const address=ethers.getAddress(f.address);const code=await provider.getCode(address);if(code==='0x')throw new Error('Factory receipt missing');factories.push({...f,name:f.name||'ApprovedPoolFactory',address,codeHash:ethers.keccak256(code)});}
 const receivers=[];const receiverAddresses=new Set();
 for(const r of source.receivers||[]){
  if(!Number.isSafeInteger(r.remoteChainId)||r.remoteChainId<=0||r.remoteChainId===source.chainId
    ||!ethers.isAddress(r.address)||r.address===ethers.ZeroAddress
    ||typeof r.sourcePath!=='string'||!/^pools\/governance\/[A-Za-z0-9_/-]+\.sol$/.test(r.sourcePath)
    ||r.sourcePath.includes('..'))throw new Error('Invalid receiver entry');
  const address=ethers.getAddress(r.address);
  if(receiverAddresses.has(address))throw new Error('Duplicate receiver address');
  receiverAddresses.add(address);
  const code=await provider.getCode(address);if(code==='0x')throw new Error('Receiver runtime missing');
  if(r.kind==='finalized-state'){
   const proofReceiver=new ethers.Contract(address,abis.GovernanceProofChainReceiver,provider);
   const [gateway,chain,remoteEndpoint,network,stateVerifier,endpointCodeHash]=await Promise.all([proofReceiver.gateway(),proofReceiver.remoteChainId(),proofReceiver.remoteEndpoint(),proofReceiver.remoteNetwork(),proofReceiver.verifier(),proofReceiver.endpointCodeHash()]);
   if(String(gateway).toLowerCase()!==derived.gateway[1].toLowerCase()||BigInt(chain)!==BigInt(r.remoteChainId)
     ||!derived.stateVerifier||String(stateVerifier).toLowerCase()!==derived.stateVerifier[1].toLowerCase()||network===ethers.ZeroHash||endpointCodeHash===ethers.ZeroHash)throw Error('Finalized receiver binding mismatch');
   const admitted=await catalogue.receivedChainReceiver(r.remoteChainId);
   if(String(admitted[0]).toLowerCase()!==address.toLowerCase()||admitted[1]!==ethers.keccak256(code))throw Error('Finalized receiver not admitted');
   receivers.push({kind:'finalized-state',remoteChainId:r.remoteChainId,address,codeHash:ethers.keccak256(code),sourcePath:r.sourcePath,
      remoteEndpoint,network,stateVerifier,endpointCodeHash});continue;
  }
  const receiver=new ethers.Contract(address,[
   'function gateway() view returns (address)',
   'function remoteChainId() view returns (uint256)',
   'function router() view returns (address)',
   'function remoteSelector() view returns (uint64)',
   'function remoteEndpoint() view returns (address)',
  ],provider);
  if((await receiver.gateway()).toLowerCase()!==derived.gateway[1].toLowerCase()
    ||BigInt(await receiver.remoteChainId())!==BigInt(r.remoteChainId))throw new Error('Receiver binding mismatch');
  const router=ethers.getAddress(await receiver.router());
  const remoteSelector=String(await receiver.remoteSelector());
  const remoteEndpoint=ethers.getAddress(await receiver.remoteEndpoint());
  if(router.toLowerCase()!=='0x141fa059441e0ca23ce184b6a78bafd2a517dde8'
    ||remoteEndpoint===ethers.ZeroAddress||!/^\d{1,20}$/.test(remoteSelector)||BigInt(remoteSelector)<=0n
    ||(r.remoteChainId===8453&&remoteSelector!=='15971525489660198786'))throw new Error('Receiver CCIP binding mismatch');
  receivers.push({remoteChainId:r.remoteChainId,address,codeHash:ethers.keccak256(code),sourcePath:r.sourcePath,
    router,remoteSelector,remoteEndpoint});
 }
 return{schemaVersion:1,chainId:source.chainId,status:await g.installationSealed()?'sealed':'configured-unsealed',deploymentBlock,confirmations:12,explorerUrl:source.chainId===42161?'https://arbiscan.io':source.explorerUrl,publicRpcUrls:source.chainId===42161?['https://arb1.arbitrum.io/rpc']:[],contracts,pools,factories,receivers,libraries,components,...(genesisExport?{extensionGenesis:genesisExport.descriptor}:{})};
}
async function main(argv=process.argv.slice(2),env=process.env){const o={};for(let i=0;i<argv.length;i+=2)o[argv[i].replace(/^--/,'')]=argv[i+1];if(!o.output||Boolean(o['extension-genesis'])!==Boolean(o['genesis-output'])||!ethers.isAddress(env.SAFE_ADDRESS))throw new Error('Supply output, SAFE_ADDRESS and both optional genesis paths');const source=JSON.parse(fs.readFileSync(o.manifest||env.GOVERNANCE_MANIFEST,'utf8')),genesis=o['extension-genesis']?JSON.parse(fs.readFileSync(o['extension-genesis'],'utf8')):undefined;const provider=new ethers.JsonRpcProvider(env.GOVERNANCE_RPC_URL);try{const result=await exportManifest(source,provider,Number(o['deployment-block']||source.deploymentBlock),{genesis,expectedSafe:env.SAFE_ADDRESS});if(genesis)fs.writeFileSync(o['genesis-output'],JSON.stringify(genesis,null,2)+'\n',{flag:'wx'});fs.writeFileSync(o.output,JSON.stringify(result,null,2)+'\n');}finally{provider.destroy();}}
if(require.main===module)main().catch(()=>{process.stderr.write('Governance manifest export failed: check earliest deployment receipt, completed bindings and RPC. No credentials are logged.\n');process.exitCode=1;});module.exports={exportManifest,receivedGenesis};

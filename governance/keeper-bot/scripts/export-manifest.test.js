'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const{ethers}=require('../contract_commands');const{exportManifest}=require('./export-manifest');
const abis=require('../abi.json');
const address=n=>`0x${n.toString(16).padStart(40,'0')}`;
test('public genesis publication pins the received root, compiler identities and exact file bytes',()=>{
 const {receivedGenesis}=require('./export-manifest');const rule={normalizedHash:ethers.id('code'),size:3,offsets:[],lengths:[],role:1};
 const ids=[ethers.id('id')],rules=[rule],root=ethers.id('constructor root'),type='tuple(bytes32 normalizedHash,uint32 size,uint32[] offsets,uint8[] lengths,uint8 role)[]';
 const constitution=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32[]',type],[ids,rules]));
 const genesis={schema:'liquidhub.extension-genesis.v1',networkBroadcast:false,creationRoot:root,roles:[],libraries:[],protectedTemplates:[ethers.id('exposed'),ethers.id('dn'),ethers.id('stable')],codeIdentity:{ids,rules}};
 const binding={creationRoot:root,codeIdentityConstitution:constitution},r=receivedGenesis(genesis,binding);
 assert.equal(r.descriptor.contentHash,ethers.keccak256(ethers.toUtf8Bytes(r.text)));assert.match(r.descriptor.file,/^pools\/governance\/ARB\/deployments\/extension-genesis-/);
 assert.throws(()=>receivedGenesis(genesis,{...binding,creationRoot:ethers.id('another')}));
 assert.throws(()=>receivedGenesis({...genesis,codeIdentity:{ids,rules:[{...rule,size:4}]}},binding));
});
test('deployment manifest keeps one canonical authenticated frontend/CLI directory',async()=>{
 const gi=new ethers.Interface(abis.TechnicalGovernance),si=new ethers.Interface(abis.ObjectivePoolSafety);
 const ri=new ethers.Interface(['function gateway() view returns(address)','function remoteChainId() view returns(uint256)',
  'function router() view returns(address)','function remoteSelector() view returns(uint64)','function remoteEndpoint() view returns(address)']);
 const bindings={founder:address(37),membership:address(2),exposure:address(3),catalogue:address(4),electorateSnapshots:address(5),chainGateway:address(6),localVoting:address(7),registry:address(8),bounty:address(9),safetyVerifier:address(12)};
 const provider={getNetwork:async()=>({chainId:42161n}),getCode:async()=> '0x6000',call:async tx=>{
  if(tx.to.toLowerCase()===address(2)){
   const iface=new ethers.Interface(abis.GovernanceMembership),fn=iface.getFunction(tx.data.slice(0,10));
   return iface.encodeFunctionResult(fn,[{timeHistory:address(20),founder:address(38),companySafe:address(37),memberSeat:0n,governance:address(1)}[fn.name]]);
  }
  if(tx.to.toLowerCase()===address(3)){
   const iface=new ethers.Interface(abis.GovernanceExposureJournal),fn=iface.getFunction(tx.data.slice(0,10));
   return iface.encodeFunctionResult(fn,[{multichainHub:ethers.ZeroAddress,capitalSnapshotBuilder:address(41)}[fn.name]]);
  }
  if(tx.to.toLowerCase()===address(4)){
   const iface=new ethers.Interface(abis.PoolCatalogue),fn=iface.getFunction(tx.data.slice(0,10));
   return iface.encodeFunctionResult(fn,[{admissionRegistry:address(17),externalAddressReview:address(36),founder:address(37),governance:address(1)}[fn.name]]);
  }
  if(tx.to.toLowerCase()===address(36)){
   const iface=new ethers.Interface(abis.PoolExternalAddressReview),fn=iface.getFunction(tx.data.slice(0,10));
   return iface.encodeFunctionResult(fn,[{catalogue:address(4),founder:address(37),decoder:address(27)}[fn.name]]);
  }
  if(tx.to.toLowerCase()===address(17)){
   const iface=new ethers.Interface(abis.GovernanceAdmissionRegistry),fn=iface.getFunction(tx.data.slice(0,10));
   return iface.encodeFunctionResult(fn,[{canonicalDeployer:address(18),treasuryInstallationGuard:address(26),extensions:ethers.ZeroAddress,networkAdmissions:ethers.ZeroAddress}[fn.name]]);
  }
  if(tx.to.toLowerCase()===address(18)){
   const iface=new ethers.Interface(abis.CanonicalSuiteDeployer),fn=iface.getFunction(tx.data.slice(0,10));
   return iface.encodeFunctionResult(fn,[fn.name==='registry'?address(17):address(19)]);
  }
  if(tx.to.toLowerCase()===address(19))return new ethers.Interface(['function startupValidation() view returns(address)']).encodeFunctionResult('startupValidation',[address(38)]);
  if(tx.to.toLowerCase()===address(5))return new ethers.Interface(abis.ElectorateSnapshots).encodeFunctionResult('capitalSnapshots',[address(16)]);
  if(tx.to.toLowerCase()===address(12))return si.encodeFunctionResult('principalWitness',[address(13)]);
  if(tx.to.toLowerCase()===address(14)){
   const fragment=ri.getFunction(tx.data.slice(0,10));
   const values={gateway:address(6),remoteChainId:8453,router:'0x141fa059441E0ca23ce184B6A78bafD2A517DdE8',
    remoteSelector:15971525489660198786n,remoteEndpoint:address(15)};
   return ri.encodeFunctionResult(fragment,[values[fragment.name]]);
  }
  const fragment=gi.getFunction(tx.data.slice(0,10));
  return gi.encodeFunctionResult(fragment,[fragment.name==='installationSealed'?true:bindings[fragment.name]]);
 }};
 const source={schemaVersion:1,chainId:42161,contracts:{governance:{name:'TechnicalGovernance',address:address(1)},factory:{name:'ApprovedPoolFactory',address:address(10)}},pools:[],factories:[],receivers:[{remoteChainId:8453,address:address(14),sourcePath:'pools/governance/ARB/src/GovernanceChainReceiver.sol'}],libraries:{GovernanceExecutionLib:{address:address(11)}}};
 const result=await exportManifest(source,provider,1234);
 assert.equal(result.contracts.timeHistory.address,address(20));
 assert.deepEqual(result.contracts.capitalSnapshotBuilder,{name:'GovernanceCapitalSnapshotBuilder',address:ethers.getAddress(address(41)),codeHash:ethers.keccak256('0x6000')});
 const stale={...source,contracts:{...source.contracts,capitalSnapshotBuilder:{name:'GovernanceCapitalSnapshotBuilder',address:address(42)}}};
 assert.deepEqual((await exportManifest(stale,provider,1234)).contracts.capitalSnapshotBuilder,result.contracts.capitalSnapshotBuilder);
 const missingBuilder={...provider,getCode:async a=>a.toLowerCase()===address(41)?'0x':provider.getCode(a)};
 await assert.rejects(()=>exportManifest(source,missingBuilder,1234),/Missing runtime/);
 assert.equal(result.contracts.treasuryGuard.address,address(26));
 assert.equal(result.contracts.capitalSnapshots.address,address(16));assert.equal(result.deploymentBlock,1234);assert.equal(result.confirmations,12);assert.equal(result.contracts.snapshots.address,address(5));
 assert.equal(result.contracts.admissions.address,address(17));assert.equal(result.contracts.canonicalDeployer.address,address(18));assert.equal(result.components[0].address,address(19));assert.equal(result.components[0].name,'UniswapV3MarketRisk');
 assert.equal(result.contracts.addressReview.address,address(36));
 assert.ok(result.components.some(x=>x.name==='NativeV3StartupValidation'&&x.address===address(38)&&x.codeHash===ethers.keccak256('0x6000')));
 assert.equal(result.factories.length,1);assert.equal(result.factories[0].name,'ApprovedPoolFactory');assert.equal(result.factories[0].codeHash,ethers.keccak256('0x6000'));
 assert.equal(result.contracts.safety.address,ethers.getAddress(address(12)));assert.equal(result.contracts.principalWitness.address,ethers.getAddress(address(13)));
 assert.deepEqual(result.pools,[]);assert.equal(result.libraries.GovernanceExecutionLib.codeHash,ethers.keccak256('0x6000'));
 assert.deepEqual(result.receivers,[{remoteChainId:8453,address:ethers.getAddress(address(14)),codeHash:ethers.keccak256('0x6000'),sourcePath:'pools/governance/ARB/src/GovernanceChainReceiver.sol',
  router:'0x141fa059441E0ca23ce184B6A78bafD2A517DdE8',remoteSelector:'15971525489660198786',remoteEndpoint:ethers.getAddress(address(15))}]);
 assert.ok(result.publicRpcUrls.every(url=>!new URL(url).search));
 await assert.rejects(()=>exportManifest(source,provider,0));
});
test('initial multichain ports are exported from authenticated local bindings without a phantom Base receiver',async()=>{
 const table=new Map();
 const bind=(n,name,values)=>table.set(address(n),{iface:new ethers.Interface(abis[name]),values});
 bind(1,'TechnicalGovernance',{founder:address(37),membership:address(2),exposure:address(3),catalogue:address(4),electorateSnapshots:address(5),chainGateway:address(6),localVoting:address(7),registry:address(8),bounty:address(9),safetyVerifier:address(12),installationSealed:true});
 bind(2,'GovernanceMembership',{founder:address(38),companySafe:address(37),memberSeat:0n,governance:address(1),timeHistory:address(20)});bind(3,'GovernanceExposureJournal',{multichainHub:address(21),capitalSnapshotBuilder:address(41)});
 bind(4,'PoolCatalogue',{admissionRegistry:address(17),externalAddressReview:address(36),founder:address(37),governance:address(1)});bind(5,'ElectorateSnapshots',{capitalSnapshots:address(16)});
 bind(36,'PoolExternalAddressReview',{catalogue:address(4),founder:address(37),decoder:address(27)});
 bind(12,'ObjectivePoolSafety',{principalWitness:address(13)});bind(17,'GovernanceAdmissionRegistry',{canonicalDeployer:address(18),treasuryInstallationGuard:address(26),extensions:address(27),networkAdmissions:address(30)});
 bind(18,'CanonicalSuiteDeployer',{registry:address(17),marketRisk:address(19)});
 table.set(address(19),{iface:new ethers.Interface(['function startupValidation() view returns(address)']),values:{startupValidation:address(44)}});
 bind(21,'MultichainExposureHub',{localJournal:address(3),admissions:address(17),activationGate:address(38)});
 bind(38,'GovernanceChainActivationGate',{hub:address(21),membership:address(2)});
 bind(22,'GovernanceCheckpointJournal',{exposure:address(3),membership:address(2),network:ethers.id('canonical network')});
 bind(23,'GovernanceMultichainFactory',{admissions:address(17),finality:address(24),verifier:address(25)});
 bind(24,'CanonicalFinalityStore',{admissions:address(17)});bind(25,'FinalizedStateProofVerifier',{roots:address(24)});
 bind(27,'GovernanceExtensionRegistry',{admissions:address(17),codeIdentity:address(28)});
 bind(30,'GovernanceNetworkAdmissions',{admissions:address(17),receiverFactory:address(23),exposureHub:address(21),membershipJournal:address(22),codeIdentity:address(28),componentProof:address(31),mirrorDeployer:address(32),commandJournal:address(33),policyBook:address(35),homeNetwork:ethers.id('home network')});
 bind(31,'CanonicalComponentProof',{verifier:address(25),creationRoot:ethers.id('fixed constructor roots'),deployerCodeHash:ethers.keccak256('0x6000'),parent:address(30),admissions:address(17),codeIdentity:address(28)});
 bind(32,'RemoteMirrorDeployer',{owner:address(30),companyPolicy:address(39),mirrorConstructor:address(40)});bind(33,'GovernanceCommandJournal',{gateway:address(6),catalogue:address(4)});
 bind(34,'CanonicalComponentDeployer',{creationRoot:ethers.id('fixed constructor roots')});
 bind(39,'CompanyRemoteFamilyPolicy',{mirrorDeployer:address(32),admissions:address(17),policyBook:address(35),creationRoot:ethers.id('fixed constructor roots')});
 bind(40,'RemoteFamilyMirrorConstructor',{deployer:address(32)});
 bind(35,'GovernanceNetworkPolicyBook',{parent:address(30),admissions:address(17),finality:address(24),homeNetwork:ethers.id('home network')});
 const provider={getNetwork:async()=>({chainId:42161n}),getCode:async()=> '0x6000',call:async tx=>{const target=table.get(tx.to.toLowerCase());assert.ok(target,tx.to);const fn=target.iface.getFunction(tx.data.slice(0,10));return target.iface.encodeFunctionResult(fn,[target.values[fn.name]]);}};
 const source={schemaVersion:1,chainId:42161,contracts:{governance:{name:'TechnicalGovernance',address:address(1)},multichainFactory:{name:'GovernanceMultichainFactory',address:address(23)},checkpointJournal:{name:'GovernanceCheckpointJournal',address:address(22)},componentDeployer:{name:'CanonicalComponentDeployer',address:address(34)}},pools:[],factories:[],libraries:{}};
 const result=await exportManifest(source,provider,1234);
 table.get(address(39)).values.policyBook=address(34);
 await assert.rejects(()=>exportManifest(source,provider,1234),/Company remote family policy binding/);
 table.get(address(39)).values.policyBook=address(35);
 table.get(address(39)).values.creationRoot=ethers.id('another constitution');
 await assert.rejects(()=>exportManifest(source,provider,1234),/Company remote family policy binding/);
 table.get(address(39)).values.creationRoot=ethers.id('fixed constructor roots');
 table.get(address(2)).values.founder=address(37);
 await assert.rejects(()=>exportManifest(source,provider,1234),/Founder Safe and voting wallet/);
 table.get(address(2)).values.founder=address(38);
 table.get(address(2)).values.companySafe=address(39);
 await assert.rejects(()=>exportManifest(source,provider,1234),/Founder Safe and voting wallet/);
 table.get(address(2)).values.companySafe=address(37);
 table.get(address(2)).values.memberSeat=1n;
 await assert.rejects(()=>exportManifest(source,provider,1234),/Founder Safe and voting wallet/);
 table.get(address(2)).values.memberSeat=0n;
 table.get(address(2)).values.governance=address(39);
 await assert.rejects(()=>exportManifest(source,provider,1234),/reverse binding/);
 table.get(address(2)).values.governance=address(1);
 table.get(address(4)).values.governance=address(39);
 await assert.rejects(()=>exportManifest(source,provider,1234),/reverse binding/);
 table.get(address(4)).values.governance=address(1);
 await assert.rejects(()=>exportManifest(source,provider,1234,{expectedSafe:address(39)}),/configured SAFE_ADDRESS/);
 for(const[key,n]of Object.entries({exposureHub:21,chainActivationGate:38,checkpointJournal:22,multichainFactory:23,finalityStore:24,stateVerifier:25,timeHistory:20}))assert.equal(result.contracts[key].address,ethers.getAddress(address(n)));
 for(const[key,n]of Object.entries({treasuryGuard:26,extensions:27,codeIdentity:28,networkAdmissions:30,componentProof:31,mirrorDeployer:32,commandJournal:33,componentDeployer:34,networkPolicies:35,addressReview:36,companyFamilyPolicy:39,mirrorConstructor:40}))assert.equal(result.contracts[key].address,ethers.getAddress(address(n)));
 assert.deepEqual(result.receivers,[]);assert.ok(!result.contracts.rollupOracle);
 table.get(address(34)).values.creationRoot=ethers.id('candidate root');await assert.rejects(()=>exportManifest(source,provider,1234),/provenance mismatch/);table.get(address(34)).values.creationRoot=ethers.id('fixed constructor roots');
 table.get(address(30)).values.receiverFactory=address(15);await assert.rejects(()=>exportManifest(source,provider,1234),/Network admission bindings mismatch/);table.get(address(30)).values.receiverFactory=address(23);
 const missing={...source,contracts:{...source.contracts}};delete missing.contracts.componentDeployer;await assert.rejects(()=>exportManifest(missing,provider,1234),/receipt required/);
 table.get(address(25)).values.roots=address(30);await assert.rejects(()=>exportManifest(source,provider,1234),/proof source mismatch/);
 table.get(address(25)).values.roots=address(24);
 table.get(address(21)).values.activationGate=ethers.ZeroAddress;
 await assert.rejects(()=>exportManifest(source,provider,1234),/activation gate missing/);
});

'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const {ethers:e}=require('../contract_commands');
const {collect,approvalKey}=require('./prepare-company-remote-family.cjs');
const {remoteFixture,address:A,hash:H}=require('../../../governance/ARB/scripts/test/network-context-fixture.cjs');
const {fingerprint}=require('./prepare-network-admission.cjs');
const abis=require('../../../governance/ARB/abi.json'),coder=e.AbiCoder.defaultAbiCoder(),ZH=e.ZeroHash,ZA=e.ZeroAddress;
const digest=(t,v)=>e.keccak256(coder.encode(t,v));
function fixture(){
 const net=remoteFixture(),header=net.header,code=net.code,codeHash=e.keccak256(code);
 const names={networkAdmissions:'GovernanceNetworkAdmissions',admissions:'GovernanceAdmissionRegistry',mirrorDeployer:'RemoteMirrorDeployer',companyFamilyPolicy:'CompanyRemoteFamilyPolicy',
  finalityStore:'CanonicalFinalityStore',stateVerifier:'FinalizedStateProofVerifier',catalogue:'PoolCatalogue'};
 const manifest={schemaVersion:1,chainId:42161,contracts:Object.fromEntries(Object.entries(names).map(([k,n],i)=>[k,{name:n,address:A(1000+i),codeHash}]))};
 const at=k=>manifest.contracts[k].address,founder=A(1100),gov=A(1101),coordinator=A(1102),factory=A(1103),validator=A(1104),mirror=A(1105),port=A(1106);
 const create=new e.Interface(abis.RemoteMirrorDeployer).getFunction('createCompany'),modelType=create.inputs[1],bindingsType=create.inputs[2];
 const model={modelId:H(200),chainId:8453,protocolId:e.encodeBytes32String('FUTURE_V3'),factory,factoryCodeHash:codeHash,validator,validatorCodeHash:codeHash,
  templateRoot:H(201),economicHash:H(202),configurationDomain:H(203),technicalFingerprint:ZH,auditDigest:ZH,profile:0};
 const bindings=Object.fromEntries(bindingsType.components.map((x,i)=>[x.name,A(1200+i)]));
 const wrapped={...model,factory:mirror,validator:mirror,factoryCodeHash:codeHash,validatorCodeHash:codeHash};wrapped.technicalFingerprint=fingerprint(wrapped);
 const modelHash=digest([modelType],[model]),expected=digest([modelType,bindingsType],[model,bindings]),slot=digest(['bytes32','uint256'],[approvalKey(modelHash),0]);
 const flags={approved:true,received:false,published:false,port:false,badPortRuntime:false,badBinding:false,badRuntime:false,badProof:false,unrecognized:false,wrongFinality:false,reads:0,calls:0};
 const mirrorKey=()=>digest(['address','address','address','address','bytes32',modelType,bindingsType,'address','bytes32','address','bytes32'],
  [gov,founder,at('catalogue'),coordinator,net.certificate,model,bindings,ZA,ZH,flags.port?port:ZA,flags.port?codeHash:ZH]);
 const methods={
  [at('networkAdmissions')]:{admissions:async()=>at('admissions'),mirrorDeployer:async()=>at('mirrorDeployer'),verifier:async()=>at('stateVerifier'),finalityStore:async()=>at('finalityStore'),
   networkIdentity:async()=>net.certificate,network:async()=>({installed:!flags.preparedOnly,coordinator,coordinatorCodeHash:codeHash,config:{chainId:8453,network:net.config.network}}),installedNetwork:async()=>net.certificate,mirrors:async()=>!flags.unrecognized},
  [at('admissions')]:{founder:async()=>founder,networkAdmissions:async()=>at('networkAdmissions'),installationSealed:async()=>true},
  [at('mirrorDeployer')]:{owner:async()=>at('networkAdmissions'),admissions:async()=>at('admissions'),companyPolicy:async()=>at('companyFamilyPolicy'),mirrors:async key=>{assert.equal(key,mirrorKey());return flags.received?mirror:ZA;},companyMirrors:async()=>true},
  [at('companyFamilyPolicy')]:{mirrorDeployer:async()=>at('mirrorDeployer'),admissions:async()=>at('admissions'),installerPorts:async()=>[flags.port?port:ZA,flags.port?codeHash:ZH],assertFamily:async()=>{if(flags.badBinding)throw Error('binding policy rejected');}},
  [at('finalityStore')]:{finalizedStateRoot:async()=>[flags.wrongFinality?ZH:header.stateRoot,BigInt(header.timestamp)]},
  [at('stateVerifier')]:{roots:async()=>at('finalityStore'),storageValue:async()=>{if(flags.badProof)throw Error('MPT rejected');return[BigInt(expected),BigInt(header.timestamp)];}},
  [at('catalogue')]:{founder:async()=>founder,governance:async()=>gov,factories:async()=>({published:false}),model:async()=>[flags.published?wrapped:{...model,modelId:ZH},flags.published]},
  [validator]:{chainBindings:async()=>bindings,configurationDomain:async()=>model.configurationDomain,protocolId:async()=>model.protocolId},
  [factory]:{protocolId:async()=>model.protocolId},[coordinator]:{commitments:async()=>flags.approved?expected:ZH},
  [mirror]:{remoteModelHash:async()=>modelHash,networkCertificate:async()=>net.certificate},
 };
 const destination={getNetwork:async()=>({chainId:42161n}),getBlock:async()=>({number:123,hash:H(300)}),getCode:async a=>flags.badRuntime||flags.badPortRuntime&&a===port?'0x6002':code,call:async()=>{flags.calls++;return'0x';}};
 const source={getNetwork:async()=>({chainId:8453n}),getCode:async()=>code,send:async(method,args)=>{flags.reads++;
  if(method==='eth_getBlockByHash'){assert.equal(args[0],header.hash);return header;}
  if(method==='eth_getProof'){assert.deepEqual(args,[coordinator,[slot],header.number]);return{address:coordinator,codeHash,accountProof:['0xc0'],storageProof:[{key:slot,value:expected,proof:['0xc0']}]};}
  throw Error('Unexpected RPC');}};
 return{config:{manifest,model,bindings,certificate:net.certificate,blockHash:header.hash},deps:{source,destination,abis,contract:(a,n)=>{const m=methods[e.getAddress(a)];assert.ok(m,a);if(a===validator)assert.equal(n,'IRemoteValidator');return m;}},flags,at,coordinator,modelType,bindingsType};
}
test('future family reception progresses Source approval, proven Root receive, publication and idempotent completion',async()=>{
 const f=fixture();f.flags.approved=false;
 let out=await collect(f.config,f.deps);assert.equal(out.status,'awaiting-source-safe-approval');assert.equal(out.companyTransactions.length,0);
 assert.equal(new e.Interface(abis.RemotePoolCoordinator).parseTransaction(out.sourceTransactions[0]).name,'approveCompanyModel');
 f.flags.approved=true;out=await collect(f.config,f.deps);assert.equal(out.status,'awaiting-arbitrum-safe-reception');assert.equal(f.flags.calls,1);
 assert.equal(new e.Interface(abis.RemoteMirrorDeployer).parseTransaction(out.companyTransactions[0]).name,'createCompany');
 f.flags.received=true;out=await collect(f.config,f.deps);assert.equal(out.status,'awaiting-arbitrum-safe-publication');assert.equal(out.companyTransactions.length,2);
 assert.deepEqual(out.companyTransactions.map(tx=>new e.Interface(abis.PoolCatalogue).parseTransaction(tx).name),['publishFactory','publishModel']);
 f.flags.published=true;out=await collect(f.config,f.deps);assert.equal(out.status,'model-already-published');assert.equal(out.companyTransactions.length,0);assert.equal(out.networkBroadcast,false);
});
test('future family reception rejects changed authorities, code, finality, proof and unrecognized mirrors',async()=>{
 for(const key of ['badBinding','badRuntime','wrongFinality','badProof','unrecognized']){const f=fixture();f.flags.received=true;f.flags[key]=true;await assert.rejects(()=>collect(f.config,f.deps));}
});
test('a company family proof is prepared before receiver adoption without another Safe transaction',async()=>{
 const f=fixture();f.flags.preparedOnly=true;
 f.deps.abis={...abis,CompanyRemoteFamilyPolicy:[...abis.CompanyRemoteFamilyPolicy.filter(x=>x.name!=='proveCompanyPlanFamily'),
  `function proveCompanyPlanFamily(bytes32,${f.modelType.format('full')},${f.bindingsType.format('full')},(uint256 chainId,bytes32 network,bytes32 blockHash,address account,bytes32 codeHash,bytes[] accountProof),bytes[])`]};
 const out=await collect(f.config,f.deps);
 assert.equal(out.status,'prepared-first-pool-family-proof');assert.equal(out.companyTransactions.length,0);
 assert.equal(out.planFamilyProof.to,f.at('companyFamilyPolicy'));
});
test('a different configuration domain or binding cannot reuse a prior exact model approval',async()=>{
 const f=fixture();f.config.model={...f.config.model,configurationDomain:H(999)};await assert.rejects(()=>collect(f.config,f.deps),/domain/);
 const second=fixture();second.config.bindings={...second.config.bindings,treasury:A(999)};await assert.rejects(()=>collect(second.config,second.deps),/bindings/);
});
test('future DEX installer port is part of the received mirror key and allows publication after Safe confirmation',async()=>{
 const f=fixture();f.flags.port=true;
 let out=await collect(f.config,f.deps);assert.equal(out.status,'awaiting-arbitrum-safe-reception');
 assert.notEqual(out.installerPort,ZA);assert.notEqual(out.installerPortCodeHash,ZH);
 f.flags.received=true;out=await collect(f.config,f.deps);
 assert.equal(out.status,'awaiting-arbitrum-safe-publication');assert.equal(out.companyTransactions.length,2);
 f.flags.badPortRuntime=true;await assert.rejects(()=>collect(f.config,f.deps),/installer port/);
});

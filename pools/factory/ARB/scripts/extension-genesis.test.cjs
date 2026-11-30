'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const{ethers}=require('../contract_commands');
const{merkle,portableLibraries}=require('./prepare-extension-genesis.cjs');
test('clean genesis artifact loading supports both compiled Registry source layouts',()=>{
 const fs=require('node:fs'),path=require('node:path'),os=require('node:os');
 const {readArtifact}=require('./prepare-extension-genesis.cjs');
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'liquidhub-genesis-artifacts-'));
 try{
  for(const source of ['LiquidHubVaultRegistry','VaultRegistry']){
   const dir=path.join(root,source+'.sol');fs.mkdirSync(dir);
   const artifact={bytecode:{object:'0x6000'},abi:[]};
   fs.writeFileSync(path.join(dir,'LiquidHubVaultRegistry.json'),JSON.stringify(artifact));
   assert.deepEqual(readArtifact(root,'LiquidHubVaultRegistry'),artifact);fs.rmSync(dir,{recursive:true});
  }
  assert.throws(()=>readArtifact(root,'LiquidHubVaultRegistry'),/Missing compiled artifact/);
 }finally{fs.rmSync(root,{recursive:true,force:true});}
});
test('genesis uses separately compiled production components when factory tests are skipped',()=>{
 const fs=require('node:fs'),path=require('node:path'),os=require('node:os');
 const {loadCompiledArtifacts,SHARED_ROLES}=require('./prepare-extension-genesis.cjs');
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'liquidhub-genesis-projects-'));
 const put=(project,name,source=name)=>{const dir=path.join(root,project,'out',source+'.sol');fs.mkdirSync(dir,{recursive:true});fs.writeFileSync(path.join(dir,name+'.json'),JSON.stringify({project,bytecode:{object:'0x6000',linkReferences:{}},deployedBytecode:{object:'0x6000'},abi:[]}));};
 try{
  const gov=['GovernanceExposureJournal','ObjectivePoolSafety','LPPrincipalWitness','GovernanceEligibilityMirror','GovernanceCheckpointJournal','GovernanceAdmissionRegistry','FinalizedStateProofVerifier','CanonicalFinalityStore','FinalizedCheckpointReceiver','GovernanceFeeRebate','CanonicalComponentDeployer'];
  for(const name of gov)put('governance/ARB',name);
  put('registry/ARB','LiquidHubVaultRegistry');put('depositor-voting','DepositorVoting');
  for(const profile of ['UNI-ARB-WETH-USDC','UNI-ARB-WETH-USDC-DN'])for(const name of ['PauseController','MultiUserVault','RangeManager','RangeStrategyEngine','SecureBotModule','Treasury'])put(profile,name);
  put('UNI-ARB-WETH-USDC','SequencerCheckedAggregator');put('UNI-ARB-WETH-USDC-DN','AaveHedgeManager');
  for(const name of Object.values(SHARED_ROLES).filter(n=>!gov.includes(n)&&!['LiquidHubVaultRegistry','DepositorVoting','Treasury','SequencerCheckedAggregator'].includes(n)))put('factory/ARB',name);
  const loaded=loadCompiledArtifacts(root);assert.equal(loaded.shared.Treasury.project,'UNI-ARB-WETH-USDC');assert.equal(loaded.shared.LPPrincipalWitness.project,'governance/ARB');assert.equal(loaded.shared.LiquidHubVaultRegistry.project,'registry/ARB');assert.equal(loaded.shared.RemotePoolCoordinator.project,'factory/ARB');
  for(const project of ['governance/ARB','registry/ARB','depositor-voting','UNI-ARB-WETH-USDC','UNI-ARB-WETH-USDC-DN','factory/ARB'])fs.renameSync(path.join(root,project,'out'),path.join(root,project,'verification'));
  assert.equal(loadCompiledArtifacts(root,'verification').shared.Treasury.project,'UNI-ARB-WETH-USDC');
  for(const invalid of ['../out','/out','out//verification','out/../verification'])assert.throws(()=>loadCompiledArtifacts(root,invalid),/Invalid project artifacts directory/);
  fs.rmSync(path.join(root,'registry'),{recursive:true});
  assert.throws(()=>loadCompiledArtifacts(root,'verification'),/Missing compiled artifact LiquidHubVaultRegistry/);
 }finally{fs.rmSync(root,{recursive:true,force:true});}
});
test('received public runtime references reproduce all five closed genesis roles offline',()=>{
 const fs=require('node:fs'),path=require('node:path');
 const{build}=require('./build-received-code-identity.cjs');
 const received=JSON.parse(fs.readFileSync(path.join(__dirname,'fixtures/received-runtime-references.json'),'utf8'));
 const result=build(received);assert.equal(result.rules.length,5);assert.deepEqual(new Set(result.rules.map(r=>r.role)),new Set([1,2,3,4,5]));
 assert.ok(result.rules.filter(r=>r.role<=3).every(r=>r.offsets.length>0));
 assert.ok(result.rules.filter(r=>r.role>3).every(r=>r.offsets.length===0));assert.equal(result.networkBroadcast,false);
});
const{build}=require('./build-received-code-identity.cjs');
const{pair}=require('./build-template');
test('genesis proofs bind every exact constructor role; reordering is explicit and candidate code cannot substitute',()=>{
 const entries=[{role:'REGISTRY',creationCode:'0x60006000'},{role:'TREASURY',creationCode:'0x60016000'},{role:'V3_FACTORY',creationCode:'0x60026000'}],g=merkle(entries);
 for(const row of g.roles){let root=row.leaf;for(const sibling of row.proof)root=pair(root,sibling);assert.equal(root,g.creationRoot);assert.notEqual(ethers.keccak256('0x60036000'),row.prefixHash);}
 assert.throws(()=>merkle([...entries,entries[0]]),/duplicate/);assert.deepEqual(merkle(entries),g);
});
test('portable library addresses commit exact linked initcode, are chain-independent and detect dependency cycles',()=>{
 const leaf={bytecode:{object:'0x60016000',linkReferences:{}},deployedBytecode:{object:'0x600100',linkReferences:{}}},parent={bytecode:{object:'0x73'+'0'.repeat(40)+'00',linkReferences:{'Child.sol':{Child:[{start:1,length:20}]}}},deployedBytecode:{object:'0x600000',linkReferences:{}}};
 const p=portableLibraries({Parent:parent,Child:leaf});assert.equal(p.jobs.length,2);assert.equal(p.jobs[0].name,'Child');assert.equal(p.jobs[1].creationCode,'0x73'+p.libraries.Child.slice(2).toLowerCase()+'00');assert.deepEqual(portableLibraries({Parent:parent,Child:leaf}),p);
 assert.notEqual(portableLibraries({Child:{bytecode:{object:'0x60026000',linkReferences:{}},deployedBytecode:leaf.deployedBytecode}}).libraries.Child,p.libraries.Child);
 assert.throws(()=>portableLibraries({Parent:parent}),/Missing/);
 assert.throws(()=>portableLibraries({Parent:{bytecode:{object:'0x'+'0'.repeat(40),linkReferences:{'X.sol':{Parent:[{start:0,length:20}]}}}}}),/cycle/);
 const ir={bytecode:leaf.bytecode,deployedBytecode:{object:'0x608080604052307f'+'00'.repeat(32)+'1400',immutableReferences:{library_deploy_address:[{start:8,length:32}]}}};
 const job=portableLibraries({IR:ir}).jobs[0];assert.equal('0x'+job.runtime.slice(18,82),ethers.zeroPadValue(job.address,32).toLowerCase());
 assert.throws(()=>portableLibraries({IR:{...ir,deployedBytecode:{...ir.deployedBytecode,immutableReferences:{unknown:[{start:8,length:32}]}}}}),/Unsupported/);
});
const refs=()=>['factory','npm','router','safeProxy','singleton'].map((role,i)=>({role,code:'0x60'+String(i+1).padStart(2,'0')+'00'}));
test('code identities are independent genesis references with closed roles, exact runtimes and optional matching compiler masks',()=>{
 const r=refs(),g=build(r);assert.equal(g.ids.length,5);assert.deepEqual(g.rules.map(r=>r.role),[1,2,3,4,5]);assert.throws(()=>build(r.slice(0,4)),/all required/);
 assert.throws(()=>build([{...r[0],offsets:[0]},...r.slice(1)]),/masks/);assert.throws(()=>build([{...r[0],codeHash:ethers.ZeroHash},...r.slice(1)]),/hash mismatch/);
 const artifact={deployedBytecode:{object:'0x600000',immutableReferences:{'1':[{start:1,length:1}]}}};
 const m=build([{...r[0],artifact},...r.slice(1)]);assert.deepEqual(m.rules[0].offsets,[1]);assert.equal(m.rules[0].normalizedHash,ethers.keccak256('0x600000'));
 assert.throws(()=>build([{...r[0],artifact:{deployedBytecode:{object:'0x610000',immutableReferences:artifact.deployedBytecode.immutableReferences}}},...r.slice(1)]),/differs outside/);
});

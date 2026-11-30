#!/usr/bin/env node
'use strict';
const fs=require('node:fs');const path=require('node:path');
const {ethers}=require('../contract_commands');
const {linkBytecode,buildTemplate,pair}=require('./build-template');
const UNIVERSAL_CREATE2='0x4e59b44847b379578588920cA78FbF26c0B4956C';
const coder=ethers.AbiCoder.defaultAbiCoder();
const SHARED_ROLES={REMOTE_COORDINATOR:'RemotePoolCoordinator',REMOTE_NETWORK_VALIDATION:'RemoteNetworkValidation',REMOTE_INSTALL_VALIDATION:'RemoteInstallationValidation',
 REGISTRY:'LiquidHubVaultRegistry',DEPOSITOR_VOTING:'DepositorVoting',EXPOSURE_JOURNAL:'GovernanceExposureJournal',TREASURY:'Treasury',
 OBJECTIVE_SAFETY:'ObjectivePoolSafety',PRINCIPAL_WITNESS:'LPPrincipalWitness',ELIGIBILITY_MIRROR:'GovernanceEligibilityMirror',CHECKPOINT_JOURNAL:'GovernanceCheckpointJournal',
 ADMISSION_GUARD:'GovernanceAdmissionRegistry',NATIVE_USD_FEED:'SequencerCheckedAggregator',STATE_VERIFIER:'FinalizedStateProofVerifier',
 FINALITY_STORE:'CanonicalFinalityStore',CHECKPOINT_RECEIVER:'FinalizedCheckpointReceiver',V3_FACTORY:'ApprovedPoolFactory',V3_VALIDATOR:'UniswapV3SuiteValidator',MARKET_RISK:'UniswapV3MarketRisk'};
function merkle(entries){
 if(!entries.length||entries.length>128)throw Error('Genesis must contain 1–128 exact constructor roles');
 const seen=new Set();let width=1;while(width<entries.length)width*=2;
 const rows=entries.map(e=>{if(!e.role||seen.has(e.role)||!ethers.isHexString(e.creationCode)||e.creationCode==='0x')throw Error('Invalid or duplicate role');seen.add(e.role);
  const role=ethers.encodeBytes32String(e.role),prefixHash=ethers.keccak256(e.creationCode);return{...e,roleName:e.role,role,prefixHash,leaf:ethers.keccak256(coder.encode(['bytes32','bytes32'],[role,prefixHash]))};});
 const leaves=Array(width).fill(ethers.ZeroHash);rows.forEach((r,i)=>{leaves[i]=r.leaf;});
 for(let i=0;i<rows.length;i++){let layer=[...leaves],cursor=i;rows[i].proof=[];while(layer.length>1){rows[i].proof.push(layer[cursor^1]);const next=[];for(let j=0;j<layer.length;j+=2)next.push(pair(layer[j],layer[j+1]));layer=next;cursor=Math.floor(cursor/2);}}
 let roots=[...leaves];while(roots.length>1){const next=[];for(let i=0;i<roots.length;i+=2)next.push(pair(roots[i],roots[i+1]));roots=next;}
 return{creationRoot:roots[0],roles:rows};
}
function portableLibraries(artifacts,factory=UNIVERSAL_CREATE2){
 const libraries={},jobs=[],visiting=new Set(),made=new Map();
 function visit(name){if(made.has(name))return made.get(name);if(visiting.has(name))throw Error('Library dependency cycle');visiting.add(name);
  const artifact=artifacts[name];if(!artifact)throw Error(`Missing compiled library ${name}`);
  for(const refs of Object.values(artifact.bytecode.linkReferences||{}))for(const child of Object.keys(refs))libraries[child]=visit(child);
  const linked=linkBytecode(artifact,libraries);const salt=ethers.keccak256(coder.encode(['string','bytes32'],['LIQUIDHUB_PORTABLE_LIBRARY_V1',ethers.keccak256(linked.creationCode)]));
  const address=ethers.getCreate2Address(factory,salt,ethers.keccak256(linked.creationCode));
  if(!artifact.deployedBytecode?.object)throw Error(`Missing compiler library runtime ${name}`);
  let runtime=linkBytecode({bytecode:artifact.deployedBytecode},libraries).creationCode;
  // viaIR exposes the self-address patch as a compiler immutable reference;
  // the legacy pipeline instead starts with PUSH20. Never infer arbitrary
  // offsets from candidate metadata or leave an unknown immutable unfilled.
  const immutables=artifact.deployedBytecode.immutableReferences||{},bytes=ethers.getBytes(runtime),seen=new Set();
  for(const [key,refs]of Object.entries(immutables)){
   if(key!=='library_deploy_address'||!Array.isArray(refs)||!refs.length)throw Error(`Unsupported compiler library immutable ${name}`);
   for(const ref of refs){
    if(!Number.isSafeInteger(ref.start)||![20,32].includes(ref.length)||ref.start<0||ref.start+ref.length>bytes.length)throw Error(`Invalid library self reference ${name}`);
    for(let n=ref.start;n<ref.start+ref.length;n++){if(seen.has(n)||bytes[n]!==0)throw Error(`Overlapping or nonzero library self reference ${name}`);seen.add(n);}
    bytes.set(ethers.getBytes(ethers.zeroPadValue(address,ref.length)),ref.start);
   }
  }
  runtime=ethers.hexlify(bytes);
  if(!seen.size&&runtime.startsWith('0x73'+'0'.repeat(40)))runtime='0x73'+address.slice(2).toLowerCase()+runtime.slice(44);
  jobs.push({name,address,salt,creationCode:linked.creationCode,runtime,runtimeCodeHash:ethers.keccak256(runtime),transaction:{to:factory,data:ethers.concat([salt,linked.creationCode]),value:'0'}});
  libraries[name]=address;made.set(name,address);visiting.delete(name);return address;
 }
 for(const name of Object.keys(artifacts))visit(name);return{libraries,jobs};
}
function prepare({shared,standard,dn,standardLibraries,dnLibraries,codeIdentity}){
 if(!codeIdentity||!Array.isArray(codeIdentity.ids)||!codeIdentity.ids.length||!Array.isArray(codeIdentity.rules)||codeIdentity.ids.length!==codeIdentity.rules.length)throw Error('Received independent DEX and Safe code identities are required');
 const std=portableLibraries(standardLibraries),hedged=portableLibraries(dnLibraries);
 const entries=[];for(const[role,name]of Object.entries(SHARED_ROLES)){const artifact=shared[name];if(!artifact)throw Error(`Compile the actual ${name} source first`);const linked=linkBytecode(artifact,std.libraries);entries.push({role,name,abi:artifact.abi,...linked});}
 const templates=[];
 for(const[profile,artifacts,libs]of [[0,standard,std.libraries],[1,dn,hedged.libraries],[2,standard,std.libraries]]){
  const names=['PauseController','MultiUserVault','RangeManager',...(profile===1?['AaveHedgeManager']:[]),'RangeStrategyEngine','SecureBotModule','GovernanceFeeRebate'];
  const rows=names.map(name=>({name,artifact:artifacts[name]||shared[name]}));const template=buildTemplate(rows,profile,libs);templates.push(template);
  for(const item of template.components)entries.push({role:`POOL_${profile}_${item.index}`,name:item.name,creationCode:item.creationCode});
 }
 const unique=new Map();for(const job of [...std.jobs,...hedged.jobs])unique.set(job.address.toLowerCase(),job);
 const librarySet=coder.encode(['address[]','bytes32[]'],[[...unique.values()].map(j=>j.address),[...unique.values()].map(j=>j.runtimeCodeHash)]);
 entries.push({role:'PORTABLE_LIBRARIES',name:'Genesis library runtime identities',creationCode:librarySet,metadataOnly:true});
 entries.push({role:'PROTECTED_TEMPLATES',name:'Genesis protected custody templates',creationCode:coder.encode(['bytes32[3]'],[templates.map(t=>t.templateRoot)]),metadataOnly:true});
 const tree=merkle(entries);return{schema:'liquidhub.extension-genesis.v1',...tree,templates,protectedTemplates:templates.map(t=>t.templateRoot),
  libraries:[...unique.values()],codeIdentity,componentDeployerCreationCode:linkBytecode(shared.CanonicalComponentDeployer,std.libraries).creationCode,componentDeployerAbi:shared.CanonicalComponentDeployer.abi,networkBroadcast:false,
  rules:['The creation root is fixed before the first governance seal.','Portable library addresses commit exact initcode and salt, independent of chainId.','Genesis code masks must come from compiler immutable/link references, not a proposed pool.','Source finality and a registered company Safe remain required before each new network admission.']};
}
function artifact(root,name){
 // Isolated deployment workspaces also support the historical Registry source
 // filename. Both layouts compile the same named contract; no fixture bytecode.
 const sources=name==='LiquidHubVaultRegistry'?[name,'VaultRegistry']:[name];
 const file=sources.map(source=>path.join(root,`${source}.sol`,`${name}.json`)).find(file=>fs.existsSync(file));
 if(!file)throw Error(`Missing compiled artifact ${name} in ${root}`);
 return JSON.parse(fs.readFileSync(file,'utf8'));
}
function loadCompiledArtifacts(base,output='out'){
 if(typeof output!=='string'||!output||path.isAbsolute(output)||output.split(/[\\/]/).some(p=>!p||p==='.'||p==='..'))throw Error('Invalid project artifacts directory');
 const roots=Object.fromEntries(Object.entries({standard:'UNI-ARB-WETH-USDC',dn:'UNI-ARB-WETH-USDC-DN',factory:'factory/ARB',governance:'governance/ARB',registry:'registry/ARB',depositor:'depositor-voting'}).map(([key,folder])=>[key,path.join(base,folder,output)]));
 if(!fs.existsSync(roots.registry))roots.registry=path.resolve(base,'../registry/contracts',output);
 // Each component comes from its pinned project, including production builds
 // which intentionally skip tests. Factory test imports are not build inputs.
 const owners={LiquidHubVaultRegistry:'registry',DepositorVoting:'depositor',Treasury:'standard',SequencerCheckedAggregator:'standard',
  GovernanceExposureJournal:'governance',ObjectivePoolSafety:'governance',LPPrincipalWitness:'governance',GovernanceEligibilityMirror:'governance',
  GovernanceCheckpointJournal:'governance',GovernanceAdmissionRegistry:'governance',FinalizedStateProofVerifier:'governance',CanonicalFinalityStore:'governance',
  FinalizedCheckpointReceiver:'governance',GovernanceFeeRebate:'governance',CanonicalComponentDeployer:'governance'};
 const shared={};for(const name of new Set([...Object.values(SHARED_ROLES),'GovernanceFeeRebate','CanonicalComponentDeployer']))shared[name]=artifact(roots[owners[name]||'factory'],name);
 const names=['PauseController','MultiUserVault','RangeManager','RangeStrategyEngine','SecureBotModule','Treasury'],standard={},dn={};
 for(const name of names){standard[name]=artifact(roots.standard,name);dn[name]=artifact(roots.dn,name);}dn.AaveHedgeManager=artifact(roots.dn,'AaveHedgeManager');
 function libraryGraph(native){const libs={};const queue=[...Object.values(native)];for(let i=0;i<queue.length;i++)for(const refs of Object.values(queue[i].bytecode.linkReferences||{}))for(const name of Object.keys(refs))if(!libs[name]){libs[name]=artifact(native===standard?roots.standard:roots.dn,name);queue.push(libs[name]);}return libs;}
 return{shared,standard,dn,standardLibraries:libraryGraph(standard),dnLibraries:libraryGraph(dn)};
}
function main(argv=process.argv.slice(2)){
 const o={};for(let i=0;i<argv.length;i+=2){if(!['--code-identity','--output','--artifacts-directory'].includes(argv[i])||!argv[i+1]||o[argv[i]])throw Error('Use --code-identity received-code.json --output new-genesis.json [--artifacts-directory out/verification]');o[argv[i]]=argv[i+1];}
 if(!o['--code-identity']||!o['--output'])throw Error('Missing genesis input or output');
 const result=prepare({...loadCompiledArtifacts(path.resolve(__dirname,'../../..'),o['--artifacts-directory']||'out'),codeIdentity:JSON.parse(fs.readFileSync(o['--code-identity'],'utf8'))});
 fs.writeFileSync(o['--output'],JSON.stringify(result,null,2)+'\n',{flag:'wx'});process.stdout.write(`Prepared ${result.roles.length} constructor roles and ${result.templates.length} protected templates. No transaction.\n`);
}
if(require.main===module){try{main();}catch(e){process.stderr.write(`${e.message}\n`);process.exitCode=1;}}
module.exports={prepare,merkle,portableLibraries,SHARED_ROLES,UNIVERSAL_CREATE2,main,readArtifact:artifact,loadCompiledArtifacts};

#!/usr/bin/env node
'use strict';
// Read-only reception of an exact future code family approved by the two
// company Safes. No genesis allowlist is used to approve new DEX bytecode.
const fs=require('node:fs');
const {ethers}=require('../contract_commands');
const {loadAbis,boundNodes,fingerprint}=require('./prepare-network-admission.cjs');
const {executionRlp}=require('../../../governance/ARB/scripts/prepare-ethereum-finality.cjs');
const coder=ethers.AbiCoder.defaultAbiCoder(),ZH=ethers.ZeroHash,ZA=ethers.ZeroAddress;
const eq=(a,b)=>String(a).toLowerCase()===String(b).toLowerCase();
const json=x=>JSON.parse(JSON.stringify(x,(_,v)=>typeof v==='bigint'?String(v):v));
const digest=(types,values)=>ethers.keccak256(coder.encode(types,values));
function approvalKey(modelHash){return digest(['string','bytes32'],['LIQUIDHUB_COMPANY_MODEL_V1',modelHash]);}
const word=x=>ethers.zeroPadValue(ethers.toBeHex(BigInt(x)),32);
async function collect(config,{source,destination,abis:supplied,contract:factory}={}){
 if(!source||!destination)throw Error('Read-only Source and Arbitrum providers required');
 const {manifest,model,bindings,blockHash}=config,abis=loadAbis({},supplied);let certificate=config.certificate;
 if(manifest?.schemaVersion!==1||manifest.chainId!==42161||!ethers.isHexString(certificate,32)||certificate===ZH
   ||!ethers.isHexString(blockHash,32)||blockHash===ZH||!model||!bindings||BigInt(model.chainId)===42161n)throw Error('Exact model, bindings, certificate and finalized Source block required');
 const contract=factory||((a,n,p)=>new ethers.Contract(a,abis[n],p));
 if((await destination.getNetwork()).chainId!==42161n||(await source.getNetwork()).chainId!==BigInt(model.chainId))throw Error('RPC chain mismatch');
 const ref=await destination.getBlock('latest');if(!ref?.hash||!Number.isSafeInteger(ref.number))throw Error('Missing Arbitrum reference');
 const at={blockTag:ref.number};
 async function entry(key,name){const e=manifest.contracts?.[key];
  if(e?.name!==name||!ethers.isAddress(e.address)||eq(e.address,ZA)||!ethers.isHexString(e.codeHash,32)
    ||!eq(ethers.keccak256(await destination.getCode(e.address,ref.number)),e.codeHash))throw Error('Received manifest/runtime mismatch: '+key);
  return contract(e.address,name,destination);}
 const module=await entry('networkAdmissions','GovernanceNetworkAdmissions'),admissions=await entry('admissions','GovernanceAdmissionRegistry');
 const mirrors=await entry('mirrorDeployer','RemoteMirrorDeployer'),policy=await entry('companyFamilyPolicy','CompanyRemoteFamilyPolicy');
 const roots=await entry('finalityStore','CanonicalFinalityStore'),verifier=await entry('stateVerifier','FinalizedStateProofVerifier'),catalogue=await entry('catalogue','PoolCatalogue');
 const founder=await admissions.founder(at);
 const checks=[[await module.admissions(at),manifest.contracts.admissions.address],[await module.mirrorDeployer(at),manifest.contracts.mirrorDeployer.address],
  [await admissions.networkAdmissions(at),manifest.contracts.networkAdmissions.address],[await mirrors.owner(at),manifest.contracts.networkAdmissions.address],
  [await mirrors.admissions(at),manifest.contracts.admissions.address],[await mirrors.companyPolicy(at),manifest.contracts.companyFamilyPolicy.address],
  [await policy.mirrorDeployer(at),manifest.contracts.mirrorDeployer.address],[await policy.admissions(at),manifest.contracts.admissions.address],
  [await module.verifier(at),manifest.contracts.stateVerifier.address],[await module.finalityStore(at),manifest.contracts.finalityStore.address],
  [await verifier.roots(at),manifest.contracts.finalityStore.address],[await catalogue.founder(at),founder]];
 if(checks.some(([a,b])=>!eq(a,b))||!await admissions.installationSealed(at))throw Error('Company family authority mismatch');
 certificate=await module.networkIdentity(certificate,at);
 const n=await module.network(certificate,at),cfg=n.config;
 if(!ethers.isAddress(n.coordinator)||eq(n.coordinator,ZA)||BigInt(cfg.chainId)!==BigInt(model.chainId)
   ||(n.installed&&!eq(await module.installedNetwork(model.chainId,at),certificate)))throw Error('Prepared exact network certificate required');
 const header=await source.send('eth_getBlockByHash',[blockHash,false]);
 if(!header||!eq(ethers.keccak256(executionRlp(header)),blockHash))throw Error('Source header/hash mismatch');
 const sourceAt={blockTag:header.number};
 if(!eq(ethers.keccak256(await source.getCode(n.coordinator,header.number)),n.coordinatorCodeHash))throw Error('Source coordinator runtime mismatch');
 const v=contract(model.validator,'IRemoteValidator',source),f=contract(model.factory,'ApprovedPoolFactory',source);
 const create= new ethers.Interface(abis.RemoteMirrorDeployer).getFunction('createCompany'),modelType=create.inputs[1],bindingsType=create.inputs[2];
 const [actualBindings,domain,vProtocol,fProtocol]=await Promise.all([v.chainBindings(sourceAt),v.configurationDomain(sourceAt),v.protocolId(sourceAt),f.protocolId(sourceAt)]);
 if(!eq(digest([bindingsType],[actualBindings]),digest([bindingsType],[bindings]))||!eq(domain,model.configurationDomain)
  ||!eq(vProtocol,model.protocolId)||!eq(fProtocol,model.protocolId)
  ||!eq(ethers.keccak256(await source.getCode(model.factory,header.number)),model.factoryCodeHash)
  ||!eq(ethers.keccak256(await source.getCode(model.validator,header.number)),model.validatorCodeHash))throw Error('Exact Source model code/domain/bindings mismatch');
 const coordinator=contract(n.coordinator,'RemotePoolCoordinator',source),key=approvalKey(digest([modelType],[model]));
 const expected=digest([modelType,bindingsType],[model,bindings]);
 const result={schema:'liquidhub.company-remote-family.v1',networkBroadcast:false,chainId:42161,sourceChainId:Number(cfg.chainId),certificate,blockHash,model,bindings,sourceTransactions:[],companyTransactions:[]};
 if(eq(await coordinator.commitments(key,sourceAt),ZH)){
  result.sourceTransactions.push({to:n.coordinator,value:'0',data:new ethers.Interface(abis.RemotePoolCoordinator).encodeFunctionData('approveCompanyModel',[model])});
  return json({...result,status:'awaiting-source-safe-approval',required:'Approve the exact model with the Source company Safe, finalize that block, then rerun with its hash.'});
 }
 if(!eq(await coordinator.commitments(key,sourceAt),expected))throw Error('Source approval does not commit the exact model and bindings');
 const [stateRoot,stamp]=await roots.finalizedStateRoot(model.chainId,cfg.network,blockHash,at);
 if(eq(stateRoot,ZH)||BigInt(stamp)!==BigInt(header.timestamp)||!eq(stateRoot,header.stateRoot))throw Error('Independent finality has not received this exact Source header');
 const slot=digest(['bytes32','uint256'],[key,0]),raw=await source.send('eth_getProof',[n.coordinator,[slot],header.number]);
 const row=raw.storageProof?.find(x=>BigInt(x.key)===BigInt(slot));
 if(!row||!eq(raw.address,n.coordinator)||!eq(raw.codeHash,n.coordinatorCodeHash)||!eq(word(row.value),expected))throw Error('Source approval MPT witness mismatch');
 const state={chainId:model.chainId,network:cfg.network,blockHash,account:n.coordinator,codeHash:raw.codeHash,accountProof:boundNodes(raw.accountProof)},proof=boundNodes(row.proof);
 const [value]=await verifier.storageValue(state,slot,proof,at);if(!eq(word(value),expected))throw Error('On-chain verifier rejected exact approval');
 if(!n.installed) {
  const data=new ethers.Interface(abis.CompanyRemoteFamilyPolicy).encodeFunctionData('proveCompanyPlanFamily',[certificate,model,bindings,state,proof]);
  await destination.call({to:manifest.contracts.companyFamilyPolicy.address,data,blockTag:ref.number});
  if((await destination.getBlock(ref.number))?.hash!==ref.hash)throw Error('Arbitrum reference changed branch');
  return json({...result,status:'prepared-first-pool-family-proof',planFamilyProof:{to:manifest.contracts.companyFamilyPolicy.address,value:'0',data}});
 }
 await policy.assertFamily(manifest.contracts.networkAdmissions.address,certificate,model,bindings,state,proof,at);
 const [installerPort,installerPortCodeHash]=await policy.installerPorts(model.protocolId,at);
 if(eq(installerPort,ZA)?!eq(installerPortCodeHash,ZH):
   !ethers.isAddress(installerPort)||!ethers.isHexString(installerPortCodeHash,32)||eq(installerPortCodeHash,ZH)
   ||!eq(ethers.keccak256(await destination.getCode(installerPort,ref.number)),installerPortCodeHash))
  throw Error('Published DEX installer port/runtime mismatch');
 result.installerPort=installerPort; result.installerPortCodeHash=installerPortCodeHash;
 const governance=await catalogue.governance(at),mirrorKey=digest(
  ['address','address','address','address','bytes32',modelType,bindingsType,'address','bytes32','address','bytes32'],
  [governance,founder,manifest.contracts.catalogue.address,n.coordinator,certificate,model,bindings,ZA,ZH,installerPort,installerPortCodeHash]);
 const mirror=await mirrors.mirrors(mirrorKey,at);
 if(eq(mirror,ZA)){
  const data=new ethers.Interface(abis.RemoteMirrorDeployer).encodeFunctionData('createCompany',[certificate,model,bindings,state,proof]);
  await destination.call({from:founder,to:manifest.contracts.mirrorDeployer.address,data,blockTag:ref.number});
  result.companyTransactions.push({to:manifest.contracts.mirrorDeployer.address,value:'0',data});
  return json({...result,status:'awaiting-arbitrum-safe-reception',required:'Confirm reception, then rerun to prepare publication at the actual received mirror address.'});
 }
 if(!await module.mirrors(mirror,at)||!await mirrors.companyMirrors(mirror,at))throw Error('Unrecognized company mirror');
 const m=contract(mirror,'GovernanceRemoteFamilyMirror',destination);
 if(!eq(await m.remoteModelHash(at),digest([modelType],[model]))||!eq(await m.networkCertificate(at),certificate))throw Error('Received mirror model/certificate mismatch');
 const codeHash=ethers.keccak256(await destination.getCode(mirror,ref.number));
 const wrapped={...model,factory:mirror,validator:mirror,factoryCodeHash:codeHash,validatorCodeHash:codeHash};wrapped.technicalFingerprint=fingerprint(wrapped);
 const [old,admitted]=await catalogue.model(model.modelId,at),iface=new ethers.Interface(abis.PoolCatalogue);
 if(!eq(old.modelId,ZH)){
  if(!eq(digest([modelType],[old]),digest([modelType],[wrapped])))throw Error('Model ID already belongs to another immutable publication');
  return json({...result,mirror,modelPublication:wrapped,status:admitted?'model-already-published':'model-retired'});
 }
 const registered=await catalogue.factories(mirror,at);
 if(!registered.published)result.companyTransactions.push({to:manifest.contracts.catalogue.address,value:'0',data:iface.encodeFunctionData('publishFactory',[mirror])});
 result.companyTransactions.push({to:manifest.contracts.catalogue.address,value:'0',data:iface.encodeFunctionData('publishModel',[wrapped])});
 if((await destination.getBlock(ref.number))?.hash!==ref.hash)throw Error('Arbitrum reference changed branch');
 return json({...result,mirror,modelPublication:wrapped,status:'awaiting-arbitrum-safe-publication'});
}
async function main(argv=process.argv.slice(2),deps={}){
 const args={};for(let i=0;i<argv.length;i+=2){if(!['--manifest','--family','--certificate','--block-hash','--output'].includes(argv[i])||!argv[i+1]||args[argv[i]])throw Error('Use --manifest --family --certificate --block-hash --output');args[argv[i]]=argv[i+1];}
 for(const key of ['--manifest','--family','--certificate','--block-hash','--output'])if(!args[key])throw Error('Missing '+key);
 if(!deps.source&&!process.env.GOVERNANCE_SOURCE_RPC_URL||!deps.destination&&!process.env.GOVERNANCE_RPC_URL)throw Error('Explicit read-only RPC environments required');
 const source=deps.source||new ethers.JsonRpcProvider(process.env.GOVERNANCE_SOURCE_RPC_URL),destination=deps.destination||new ethers.JsonRpcProvider(process.env.GOVERNANCE_RPC_URL);
 try{const result=await collect({...JSON.parse(fs.readFileSync(args['--family'],'utf8')),manifest:JSON.parse(fs.readFileSync(args['--manifest'],'utf8')),certificate:args['--certificate'],blockHash:args['--block-hash']},{...deps,source,destination});
  fs.writeFileSync(args['--output'],JSON.stringify(result,null,2)+'\n',{flag:'wx'});(deps.write||process.stdout.write.bind(process.stdout))('Prepared company family reception: '+result.status+'. No transaction sent.\n');return result;
 }finally{if(!deps.source)source.destroy();if(!deps.destination)destination.destroy();}
}
if(require.main===module)main().catch(()=>{process.stderr.write('Exact company family reception unavailable; inspect model, authorities and finalized proof. No transaction sent.\n');process.exitCode=1;});
module.exports={collect,approvalKey,main};

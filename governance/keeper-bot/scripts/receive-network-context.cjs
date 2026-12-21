'use strict';
const fs=require('node:fs'),path=require('node:path'),crypto=require('node:crypto');
const {Contract,Interface,JsonRpcProvider,FetchRequest,ZeroAddress,ZeroHash,isAddress,isHexString,getAddress,keccak256,id,getCreateAddress}=require('ethers');
const {executionRlp}=require('./prepare-ethereum-finality.cjs');
const {KNOWN_CONTEXTS,safePublicUrl,publicPoolRpcUrls}=require('./public-pool-rpcs.cjs');
// Standalone public tool: no private frontend, database or company runtime is
// imported. These labels describe a network, never authenticate its contracts.
function normalizeManifest(manifest){const contracts={};for(const[key,entry]of Object.entries({...manifest.contracts,...manifest.libraries}))contracts[entry.name||key]=entry;return{...manifest,contracts};}
function networkIdentity(chainId,metadata={}){
 const known={42161:{name:'ARBITRUM',short:'ARB',safePrefix:'arb1',slug:'arbitrum'},8453:{name:'BASE',short:'BASE',safePrefix:'base',slug:'base'},1:{name:'ETHEREUM',short:'ETH',safePrefix:'eth',slug:'ethereum'}}[chainId];if(known)return known;
 if(!Number.isSafeInteger(chainId)||chainId<1)throw Error('Invalid EVM chain');const name=metadata.name||`EVM_${chainId}`,short=metadata.short||`EVM${chainId}`,safePrefix=metadata.safePrefix||`chain-${chainId}`,slug=metadata.slug||`chain-${chainId}`;
 if(!/^[A-Z][A-Z0-9_]{1,31}$/.test(name)||!/^[A-Z0-9]{2,20}$/.test(short)||!/^[a-z0-9-]{2,40}$/.test(safePrefix)||!/^[a-z0-9-]{2,60}$/.test(slug))throw Error('Invalid public network labels');return{name,short,safePrefix,slug};
}
const SCHEMA='liquidhub.received-remote-network.v1';
const authenticatedReceipts=new WeakSet();
const json=x=>JSON.parse(JSON.stringify(x,(_,v)=>typeof v==='bigint'?String(v):v));
const tuple=x=>x?.toObject?x.toObject():x;
const same=(a,b)=>String(a).toLowerCase()===String(b).toLowerCase();
function publicContext(chain,network,certificate,configured={}){
 const row=configured[String(chain)]||KNOWN_CONTEXTS[chain];if(!row)return null;
 if(row.public!==true||row.network&&!same(row.network,network)||row.certificate&&!same(row.certificate,certificate)
   ||!Array.isArray(row.publicRpcUrls)||row.publicRpcUrls.length<1||row.publicRpcUrls.length>5)throw Error('Invalid received-network public context');
 const confirmations=Number(row.confirmations||12);if(!Number.isSafeInteger(confirmations)||confirmations<1||confirmations>128)throw Error('Invalid source confirmations');
 return {publicRpcUrls:row.publicRpcUrls.map(safePublicUrl),explorerUrl:safePublicUrl(row.explorerUrl),confirmations,networkMetadata:networkIdentity(chain,row.networkMetadata)};
}
function moduleBinding(home){const d=normalizeManifest(home),entry=d.contracts.GovernanceNetworkAdmissions;
 if(!entry||!isAddress(entry.address)||!isHexString(entry.codeHash,32))return null;return entry;}
async function installedCertificates({manifest,provider,abis,block,offset=0,maximum=16,contract=(a,n,p)=>new Contract(a,abis[n],p)}){
 if(!Number.isSafeInteger(offset)||offset<0||!Number.isSafeInteger(maximum)||maximum<1||maximum>64)throw Error('Invalid network page');
 const binding=moduleBinding(manifest);if(!binding)return{certificates:[],nextOffset:offset,complete:true};
 if(!same(keccak256(await provider.getCode(binding.address,block)),binding.codeHash))throw Error('Network module runtime mismatch');
 const module=contract(binding.address,'GovernanceNetworkAdmissions',provider),opts={blockTag:block},count=Number(await module.networkCount(opts));if(!Number.isSafeInteger(count)||count<0)throw Error('Invalid installed network count');
 const certificates=[];for(let i=offset;i<Math.min(count,offset+maximum);++i){const chain=await module.installedChains(i,opts),certificate=String(await module.installedNetwork(chain,opts));if(certificate===ZeroHash)throw Error('Incomplete installed network directory');certificates.push(certificate);}
 return{certificates,nextOffset:Math.min(count,offset+maximum),complete:offset+maximum>=count};
}
async function scanCertificates({manifest,provider,abis,block,fromBlock=manifest.deploymentBlock,maxRanges=16}){
 if(!Number.isSafeInteger(fromBlock)||fromBlock<manifest.deploymentBlock||!Number.isSafeInteger(maxRanges)||maxRanges<1||maxRanges>64)throw Error('Invalid event discovery page');
 const binding=moduleBinding(manifest);if(!binding)return {certificates:[],nextBlock:fromBlock,complete:true};
 const iface=new Interface(abis.GovernanceNetworkAdmissions),topic=iface.getEvent('NetworkPrepared').topicHash,out=new Set();let from=fromBlock,ranges=0;
 while(from<=block&&ranges++<maxRanges){const to=Math.min(block,from+499),anchor=await provider.getBlock(to);if(!anchor?.hash)throw Error('Missing network discovery anchor');
  for(const log of await provider.getLogs({address:binding.address,topics:[topic],fromBlock:from,toBlock:to})){
   if(log.removed||!same(log.address,binding.address)||(await provider.getBlock(log.blockNumber))?.hash!==log.blockHash)throw Error('Noncanonical network publication');
   const event=iface.parseLog(log);if(event?.name==='NetworkPrepared')out.add(String(event.args.certificate));
  }if((await provider.getBlock(to))?.hash!==anchor.hash)throw Error('Network discovery changed branch');from=to+1;
 }return {certificates:[...out],nextBlock:from,complete:from>block};
}
async function indexedCertificates(db,manifest,provider,abis,block){const binding=moduleBinding(manifest);if(!binding)return [];
 const rows=(await db.query("SELECT payload FROM governance_events WHERE chain_id=$1 AND contract=$2 AND name='NetworkPrepared' ORDER BY block_number,log_index",[manifest.chainId,binding.address.toLowerCase()])).rows;
 if(provider){const module=new Contract(binding.address,abis.GovernanceNetworkAdmissions,provider),chains=[...new Set(rows.map(row=>Number(row.payload?.chain)).filter(x=>Number.isSafeInteger(x)&&x>0&&x!==manifest.chainId))],certificates=[];
  for(const chain of chains){const value=String(await module.installedNetwork(chain,{blockTag:block}));if(value!==ZeroHash)certificates.push(value);}return certificates;}
 return [...new Set(rows.map(row=>row.payload?.certificate).filter(x=>isHexString(x,32)&&x!==ZeroHash))];
}
async function receivedModels({home,provider,abis,chainId,block,module,certificate,contract=(a,n,p)=>new Contract(a,abis[n],p)}){
 const d=normalizeManifest(home),catalogue=contract(d.contracts.PoolCatalogue.address,'PoolCatalogue',provider),opts={blockTag:block},count=Number(await catalogue.modelCount(opts)),found=new Map();
 for(let offset=0;offset<count;offset+=16){const rows=await Promise.all(Array.from({length:Math.min(16,count-offset)},async(_,i)=>catalogue.model(await catalogue.modelIds(offset+i,opts),opts)));
  for(const [model,active]of rows){if(!active||Number(model.chainId)!==chainId)continue;
   const mirror=getAddress(model.factory),state=await catalogue.factories(mirror,opts);if(!state.admitted||state.retired||!same(state.codeHash,model.factoryCodeHash))continue;
   if(!same(keccak256(await provider.getCode(mirror,block)),model.factoryCodeHash))throw Error('Received family mirror runtime changed');
   if(module&&!await module.mirrors(mirror,opts))throw Error('Unreceived remote family mirror');
   const m=contract(mirror,'GovernanceRemoteFamilyMirror',provider);if(certificate&&!same(await m.networkCertificate(opts),certificate))throw Error('Remote family certificate mismatch');if(await m.familyVersion(opts)!==id('LIQUIDHUB_NATIVE_V3_FACTORY_V1'))continue;
   const remote=await m.remoteModel(model.modelId,opts);if(Number(remote.chainId)!==chainId||!same(remote.protocolId,model.protocolId))throw Error('Remote model domain mismatch');
   found.set(String(remote.factory).toLowerCase(),{name:'ApprovedPoolFactory',address:getAddress(remote.factory),codeHash:remote.factoryCodeHash});
  }
 }return [...found.values()];
}
async function receiveRemoteNetwork({home,homeProvider,abis,certificate,block,contexts={},cached,sourceProvider,contract=(a,n,p)=>new Contract(a,abis[n],p)}){
 const binding=moduleBinding(home);if(!binding||!isHexString(certificate,32)||certificate===ZeroHash)throw Error('Authenticated home network module required');
 if(!same(keccak256(await homeProvider.getCode(binding.address,block)),binding.codeHash))throw Error('Network module runtime mismatch');
 const module=contract(binding.address,'GovernanceNetworkAdmissions',homeProvider),opts={blockTag:block},n=await module.network(certificate,opts),c=tuple(n.config),parts=tuple(n.components),chainId=Number(c.chainId);
 if(!n.installed||!Number.isSafeInteger(chainId)||chainId<1||chainId===home.chainId)return {certificate,status:'not-admitted',readOnly:true};
 const installed=await module.installedNetwork(chainId,opts);
 if(!same(installed,certificate)){
  if(!same(await module.networkIdentity(certificate,opts),installed))return {certificate,status:'not-admitted',readOnly:true};
  certificate=installed;
 }
 const root={schema:SCHEMA,certificate,chainId,network:c.network,coordinator:n.coordinator,companySafe:c.companySafe,treasury:parts.treasury,proofBlockHash:n.blockHash,status:'received',readOnly:true};
 const context=publicContext(chainId,c.network,certificate,contexts);root.networkLabel=context?.networkMetadata?.name||`EVM ${chainId}`;if(!context)return {...root,status:'received-context-required'};
 if(!sourceProvider)return {...root,status:'received-rpc-required',...context};
 if((await sourceProvider.getNetwork()).chainId!==BigInt(chainId))throw Error('Source network mismatch');
 const verifier=contract(await module.verifier(opts),'FinalizedStateProofVerifier',homeProvider),store=contract(await module.finalityStore(opts),'CanonicalFinalityStore',homeProvider);
 const [stateRoot,stamp]=await store.finalizedStateRoot(chainId,c.network,n.blockHash,opts);if(stateRoot===ZeroHash||BigInt(stamp)===0n)throw Error('Canonical source package proof unavailable');
 const sourceHeader=await sourceProvider.send('eth_getBlockByHash',[n.blockHash,false]);
 if(!sourceHeader||BigInt(sourceHeader.timestamp)!==BigInt(stamp)||!same(sourceHeader.stateRoot,stateRoot)||!same(keccak256(executionRlp(sourceHeader)),n.blockHash))throw Error('Source header does not match independent finality');
 const addresses={RemotePoolCoordinator:n.coordinator,LiquidHubVaultRegistry:parts.registry,DepositorVoting:parts.voting,GovernanceExposureJournal:parts.exposure,Treasury:parts.treasury,CompanySafe:c.companySafe,
  GovernanceCheckpointJournal:parts.checkpointJournal,GovernanceEligibilityMirror:parts.eligibilityMirror,ObjectivePoolSafety:parts.safety,LPPrincipalWitness:parts.principalWitness,
  GovernanceAdmissionRegistry:parts.admissionGuard,SequencerCheckedAggregator:parts.nativeUsdFeed,
  CanonicalFinalityStore:c.finalityStore,FinalizedStateProofVerifier:c.commandVerifier,CanonicalComponentDeployer:c.componentDeployer,
  RemoteNetworkValidation:c.networkValidation,RemoteInstallationValidation:c.installationValidation};
 const coordinator=contract(n.coordinator,'RemotePoolCoordinator',sourceProvider),sourceOpts={blockTag:sourceHeader.number};
 addresses.RemoteInstallationBook=await coordinator.installationBook(sourceOpts);
 addresses.RemoteTreasuryInstallationGuard=await coordinator.treasuryInstallationGuard(sourceOpts);
 if(!same(addresses.RemoteInstallationBook,getCreateAddress({from:n.coordinator,nonce:2}))
    ||!same(addresses.RemoteTreasuryInstallationGuard,getCreateAddress({from:n.coordinator,nonce:3})))throw Error('Unexpected coordinator child address');
 addresses.FinalizedCheckpointReceiver=await contract(parts.eligibilityMirror,'GovernanceEligibilityMirror',sourceProvider).receiver(sourceOpts);
 addresses.CanonicalComponentReference=getCreateAddress({from:n.coordinator,nonce:1});
 const states=[],contracts={};for(const[name,raw]of Object.entries(addresses)){
  if(!isAddress(raw)||same(raw,ZeroAddress))throw Error('Source package component missing');const address=getAddress(raw);
  let state=cached?.schema===SCHEMA&&same(cached.certificate,certificate)&&same(cached.proofBlockHash,n.blockHash)?cached.states?.find(s=>same(s.account,address)):null;
  const code=await sourceProvider.getCode(address,sourceHeader.number);if(code==='0x')throw Error('Source component runtime missing');
  if(!state){const proof=await sourceProvider.send('eth_getProof',[address,[],sourceHeader.number]);state={chainId,network:c.network,blockHash:n.blockHash,account:address,codeHash:proof.codeHash,accountProof:proof.accountProof};}
  if(!same(state.network,c.network)||Number(state.chainId)!==chainId||!same(state.blockHash,n.blockHash)||!same(keccak256(code),state.codeHash))throw Error('Source component proof/runtime mismatch');
  await verifier.account(state,opts);states.push(json(state));contracts[name]={name,address,codeHash:state.codeHash};
 }
 if(!same(contracts.RemotePoolCoordinator.codeHash,n.coordinatorCodeHash)||!same(contracts.GovernanceCheckpointJournal.codeHash,n.exporterCodeHash))throw Error('Source package authority hash mismatch');
 if(!await coordinator.installationSealed(sourceOpts)||!same(await coordinator.packageCommitment(sourceOpts),keccak256(require('ethers').AbiCoder.defaultAbiCoder().encode([
  abis.GovernanceNetworkAdmissions.find(x=>x.type==='function'&&x.name==='network').outputs[0].components.find(x=>x.name==='config'),
  abis.GovernanceNetworkAdmissions.find(x=>x.type==='function'&&x.name==='network').outputs[0].components.find(x=>x.name==='components')],[c,parts]))))throw Error('Source coordinator package mismatch');
 // Explicit ABI-compatible read aliases for existing pool reception. They are
 // not a claim that another TechnicalGovernance was deployed on this chain.
 contracts.PoolCatalogue={...contracts.RemotePoolCoordinator,name:'PoolCatalogue'};
 contracts.TechnicalGovernance={...contracts.RemotePoolCoordinator,name:'TechnicalGovernance'};
 const factories=await receivedModels({home,provider:homeProvider,abis,chainId,block,module,certificate,contract});
 const latest=await sourceProvider.getBlockNumber(),confirmed=latest-context.confirmations;if(confirmed<Number(sourceHeader.number))throw Error('Source package not locally confirmed');
 for(const f of factories){if(!same(keccak256(await sourceProvider.getCode(f.address,confirmed)),f.codeHash))throw Error('Received source factory runtime mismatch');
  if(await new Contract(f.address,['function familyVersion()view returns(bytes32)'],sourceProvider).familyVersion({blockTag:confirmed})!==id('LIQUIDHUB_NATIVE_V3_FACTORY_V1'))throw Error('Unsupported source execution family');}
 return {...root,...context,status:'verified',readOnly:false,packageCommitment:await coordinator.packageCommitment(sourceOpts),proofBlockHash:n.blockHash,states,manifest:{schemaVersion:1,chainId,status:'received-source',deploymentBlock:Number(sourceHeader.number),...context,contracts,factories,pools:[],sourceCoordinator:n.coordinator,
  home:{chainId:home.chainId,module:binding.address,moduleCodeHash:binding.codeHash,certificate,network:c.network,proofBlockHash:n.blockHash},aliases:{PoolCatalogue:'RemotePoolCoordinator',TechnicalGovernance:'RemotePoolCoordinator'}}};
}
function canonical(value){if(Array.isArray(value))return value.map(canonical);if(value&&typeof value==='object')return Object.fromEntries(Object.keys(value).filter(k=>k!=='cacheAuthentication').sort().map(k=>[k,canonical(value[k])]));return value;}
function receiptKey(directory,create=false){
 const file=path.join(directory,'.receipt-auth.key');
 if(create)try{fs.writeFileSync(file,crypto.randomBytes(32),{flag:'wx',mode:0o600});}catch(e){if(e.code!=='EEXIST')throw e;}
 let fd;try{fd=fs.openSync(file,fs.constants.O_RDONLY|fs.constants.O_NOFOLLOW);const stat=fs.fstatSync(fd);if(!stat.isFile()||(stat.mode&0o077)!==0||stat.size!==32)throw Error('Invalid received-context authentication key');return fs.readFileSync(fd);}finally{if(fd!==undefined)fs.closeSync(fd);}
}
function signature(record,key){return crypto.createHmac('sha256',key).update(JSON.stringify(canonical(record))).digest('hex');}
function persistRemoteContext(directory,record){
 if(record.status!=='verified'||record.schema!==SCHEMA||!Number.isSafeInteger(record.chainId)||record.chainId<1)throw Error('Only authenticated source contexts may be saved');
 fs.mkdirSync(directory,{recursive:true,mode:0o750});const base=fs.realpathSync(directory),file=path.join(base,record.chainId+'.json');
 try{if(fs.lstatSync(file).isSymbolicLink())throw Error('Context symlink rejected');}catch(e){if(e.code!=='ENOENT')throw e;}
 const sealed={...json(record),cacheAuthentication:signature(record,receiptKey(base,true))};
 const tmp=file+'.'+process.pid+'.'+crypto.randomBytes(4).toString('hex')+'.tmp';fs.writeFileSync(tmp,JSON.stringify(sealed,null,2)+'\n',{flag:'wx',mode:0o640});fs.renameSync(tmp,file);return file;
}
function loadRemoteContext(directory,chainId){
 if(!directory||!Number.isSafeInteger(Number(chainId))||Number(chainId)<1)return null;const file=path.join(directory,String(chainId)+'.json');
 try{if(fs.lstatSync(file).isSymbolicLink())throw Error('Context symlink rejected');const record=JSON.parse(fs.readFileSync(file,'utf8')),actual=record.cacheAuthentication;
  if(typeof actual!=='string'||!/^[0-9a-f]{64}$/.test(actual)||!crypto.timingSafeEqual(Buffer.from(actual,'hex'),Buffer.from(signature(record,receiptKey(directory)),'hex')))throw Error('Received-context authentication failed');authenticatedReceipts.add(record);return record;
 }catch(e){if(e.code==='ENOENT')return null;throw e;}
}
/** UI-only continuity for already received Source depositor contracts. This
 * server receipt is not an admission, a financial proof or a contract oracle. */
async function validateCachedSource({home,cached,sourceProvider,abis,contract=(a,n,p)=>new Contract(a,abis[n],p)}){
 const binding=moduleBinding(home),d=cached?.manifest;
 if(!binding||!cached||!authenticatedReceipts.has(cached)||cached.schema!==SCHEMA||cached.status!=='verified'||!d||!d.home||d.chainId===home.chainId||d.chainId!==cached.chainId
  ||d.status!=='received-source'||d.home.chainId!==home.chainId||!same(d.home.module,binding.address)||!same(d.home.moduleCodeHash,binding.codeHash)
  ||!same(d.home.certificate,cached.certificate)||!same(d.home.network,cached.network)||!same(d.home.proofBlockHash,cached.proofBlockHash)
  ||!isHexString(cached.packageCommitment,32)||cached.packageCommitment===ZeroHash)throw Error('Cached Source domain mismatch');
 if((await sourceProvider.getNetwork()).chainId!==BigInt(d.chainId))throw Error('Cached Source chain mismatch');
 const at=await sourceProvider.getBlockNumber()-d.confirmations,anchor=await sourceProvider.getBlock(at);if(!anchor?.hash||at<d.deploymentBlock)throw Error('Cached Source confirmations unavailable');
 for(const entry of Object.values(d.contracts)){if(!isAddress(entry.address)||!isHexString(entry.codeHash,32)||!same(keccak256(await sourceProvider.getCode(entry.address,at)),entry.codeHash))throw Error('Cached Source runtime mismatch');}
 const coordinator=contract(d.sourceCoordinator,'RemotePoolCoordinator',sourceProvider),opts={blockTag:at};
 if(!same(d.sourceCoordinator,cached.coordinator)||!await coordinator.installationSealed(opts)||!same(await coordinator.packageCommitment(opts),cached.packageCommitment))throw Error('Cached Source package changed');
 if((await sourceProvider.getBlock(at))?.hash!==anchor.hash)throw Error('Cached Source changed branch');
 return {...cached,networkLabel:d.networkMetadata?.name||`EVM ${d.chainId}`,cacheAuthentication:undefined,status:'verified',readOnly:false,homeUnavailable:true,assurance:'previously-received-source-validated'};
}
function providerFor(url){const connection=new FetchRequest(url);connection.timeout=15000;return new JsonRpcProvider(connection,undefined,{batchMaxCount:16});}
async function discoverRemoteNetworks({home,homeProvider,abis,block,certificates,contexts={},directory,providerFactory=providerFor,contract,offset=0,maximum=16,privateRpcForChain}){
 const binding=moduleBinding(home);if(!binding)return [];
 const unique=[...new Set(certificates)],selected=Array.from({length:Math.min(maximum,unique.length)},(_,i)=>unique[(offset+i)%unique.length]);
 const out=[];for(const certificate of selected){
  const initial=await receiveRemoteNetwork({home,homeProvider,abis,certificate,block,contexts,contract});if(initial.status==='not-admitted'||!initial.publicRpcUrls){out.push(initial);continue;}
  const privateRpc=privateRpcForChain?.(initial.chainId);
  let record;for(const url of [...(privateRpc?[privateRpc]:[]),...initial.publicRpcUrls]){const provider=providerFactory(url,initial.chainId);try{
   record=await receiveRemoteNetwork({home,homeProvider,abis,certificate,block,contexts,cached:(()=>{try{return loadRemoteContext(directory,initial.chainId);}catch{return null;}})(),sourceProvider:provider,contract});break;
  }catch{/* Unknown remains read-only; credentials and RPC response bodies are never exposed. */}finally{provider.destroy?.();}}
  if(record?.status==='verified'){if(directory)persistRemoteContext(directory,record);out.push(record);}else out.push({...initial,status:'received-proof-unavailable',readOnly:true});
 }return out;
}
async function durableSourceRecords({home,abis,directory,providerFactory=providerFor,contract,offset=0,maximum=4,privateRpcForChain}){
 let ids;try{ids=fs.readdirSync(directory).filter(name=>/^[1-9]\d*\.json$/.test(name)).map(name=>Number(name.slice(0,-5))).filter(Number.isSafeInteger).sort((a,b)=>a-b);}catch{return[];}
 const selected=Array.from({length:Math.min(maximum,ids.length)},(_,i)=>ids[(offset+i)%ids.length]),out=[];
 for(const chainId of selected){let cached;try{cached=loadRemoteContext(directory,chainId);}catch{continue;}if(!cached)continue;
  const privateRpc=privateRpcForChain?.(chainId);let received;for(const endpoint of [...(privateRpc?[{url:privateRpc,private:true}]:[]),...(cached.manifest?.publicRpcUrls||[]).map(url=>({url,private:false}))]){let provider;try{provider=providerFactory(endpoint.private?endpoint.url:safePublicUrl(endpoint.url),chainId);
   received=await validateCachedSource({home,cached,sourceProvider:provider,abis,contract});break;
  }catch{/* Only a previous authenticated and still-valid Source can continue. */}finally{provider?.destroy?.();}}
  if(received)out.push(received);
 }return out;
}
async function main(argv=process.argv.slice(2),env=process.env){
 const args={},allowed=new Set(['manifest','output','contexts','from-block','offset','max-networks']);for(let i=0;i<argv.length;i+=2){const key=argv[i].replace(/^--/,'');if(!allowed.has(key)||!argv[i].startsWith('--')||!argv[i+1]||Object.hasOwn(args,key))throw Error('Invalid received-network argument');args[key]=argv[i+1];}
 if(!args.manifest||!args.output||!path.isAbsolute(args.manifest)||!path.isAbsolute(args.output)||!env.GOVERNANCE_RPC_URL)throw Error('Absolute home manifest/output and operator RPC required');
 const home=normalizeManifest(JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ args.manifest,'utf8'))),abis=require('../abi.json'),provider=providerFor(env.GOVERNANCE_RPC_URL);
 try{if(home.chainId!==42161||(await provider.getNetwork()).chainId!==BigInt(home.chainId)||!Number.isSafeInteger(home.deploymentBlock)||home.deploymentBlock<1||!Number.isInteger(home.confirmations)||home.confirmations<1)throw Error('Received Arbitrum home context required');
  const block=await provider.getBlockNumber()-home.confirmations;if(block<home.deploymentBlock)throw Error('Home confirmation unavailable');
  const scan=args['from-block']?await scanCertificates({manifest:home,provider,abis,block,fromBlock:Number(args['from-block'])}):await installedCertificates({manifest:home,provider,abis,block,offset:Number(args.offset||0),maximum:Number(args['max-networks']||16)});
  if(args.contexts&&!path.isAbsolute(args.contexts))throw Error('Absolute public context file required');const contexts=args.contexts?JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ args.contexts,'utf8')):{};
  const records=await discoverRemoteNetworks({home,homeProvider:provider,abis,block,certificates:scan.certificates,contexts,directory:args.output,maximum:Math.max(1,scan.certificates.length),privateRpcForChain:chain=>env['GOVERNANCE_SOURCE_RPC_URL_'+chain]});
  process.stdout.write(JSON.stringify({block,nextOffset:scan.nextOffset,nextBlock:scan.nextBlock,complete:scan.complete,networks:records.map(({chainId,networkLabel,certificate,status,readOnly})=>({chainId,networkLabel,certificate,status,readOnly}))})+'\n');
 }finally{provider.destroy();}}
if(require.main===module)main().catch(()=>{process.stderr.write('Received-network discovery unavailable; no guessed context or credentials were published.\n');process.exitCode=1;});
module.exports={SCHEMA,KNOWN_CONTEXTS,safePublicUrl,publicPoolRpcUrls,publicContext,moduleBinding,installedCertificates,scanCertificates,indexedCertificates,receivedModels,receiveRemoteNetwork,discoverRemoteNetworks,persistRemoteContext,loadRemoteContext,validateCachedSource,durableSourceRecords,providerFor,main};

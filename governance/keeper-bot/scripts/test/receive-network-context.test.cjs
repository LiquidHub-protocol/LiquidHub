'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),os=require('node:os'),path=require('node:path');
const {remoteFixture,address,hash}=require('./network-context-fixture.cjs');
const d=require('../receive-network-context.cjs');
test('only credential-free public contexts are accepted; unsupported EVM chains remain read-only',async()=>{
 for(const bad of ['http://rpc.example','https://user:password@rpc.example','https://rpc.example?key=x','https://localhost','https://127.0.0.1','https://192.168.1.1','https://[::1]','https://foo.local','https://eth-mainnet.g.alchemy.com/v2/private','https://rpc.ankr.com/base/private'])assert.throws(()=>d.safePublicUrl(bad));
 assert.equal(d.safePublicUrl('https://base-rpc.publicnode.com/'),'https://base-rpc.publicnode.com');
 assert.equal(d.publicContext(99991,hash(1),hash(2)),null);
 const f=remoteFixture();f.state.installed=false;
 const unavailable=await d.receiveRemoteNetwork({...f.input,sourceProvider:undefined,contexts:{8453:{public:false,publicRpcUrls:['http://localhost']}}});
 assert.equal(unavailable.status,'not-admitted');assert.equal(f.state.sourceCalls,0);
});
test('a received Source manifest proves each component and discovers admitted Sushi V3 factories without brand filtering',async()=>{
 const f=remoteFixture(),result=await d.receiveRemoteNetwork(f.input);
 assert.equal(result.status,'verified');assert.equal(result.chainId,8453);assert.equal(result.manifest.factories.length,1);assert.equal(result.manifest.factories[0].address,f.factory);
 assert.equal(result.manifest.contracts.DepositorVoting.address,f.components.voting);assert.equal(result.manifest.sourceCoordinator,f.coordinator);
 assert.equal(result.manifest.contracts.RemoteTreasuryInstallationGuard.address,require('ethers').getCreateAddress({from:f.coordinator,nonce:3}));
 assert.equal(result.manifest.contracts.GovernanceTreasuryInstallationGuard,undefined);
 assert.equal(result.manifest.aliases.TechnicalGovernance,'RemotePoolCoordinator');assert.equal(result.packageCommitment,f.packageCommitment);
 assert.equal(f.state.validated,21);assert.equal(f.state.proofCalls,21);
 const second=await d.receiveRemoteNetwork({...f.input,cached:result});assert.equal(second.status,'verified');assert.equal(f.state.proofCalls,21,'durable proofs avoid repeated archive proof calls');assert.equal(f.state.validated,42,'cached proofs are still passed to the actual destination verifier seam');
});
test('a prospective network identifier resolves only to the actually installed certificate',async()=>{
 const f=remoteFixture(),prospective=hash(99),module=f.methods[f.moduleAddress];
 module.networkIdentity=async id=>id===prospective?f.certificate:id;
 const admitted=await d.receiveRemoteNetwork({...f.input,certificate:prospective});
 assert.equal(admitted.status,'verified');assert.equal(admitted.certificate,f.certificate);
 const other=await d.receiveRemoteNetwork({...f.input,certificate:hash(98)});
 assert.equal(other.status,'not-admitted');
});
test('an additional company-received contract family is discovered on an installed Source without rebuilding its network context',async()=>{
 const f=remoteFixture(),nextMirror=address(701),nextFactory=address(702),nextModel=hash(703);
 const catalogue=f.methods[f.catalogue],first=(await catalogue.model())[0],oldRemote=await f.methods[f.mirror].remoteModel();
 const protocol=require('ethers').encodeBytes32String('FUTURE_V3');
 catalogue.modelCount=async()=>2n;catalogue.modelIds=async i=>i===0?first.modelId:nextModel;
 catalogue.model=async id=>[id===nextModel?{...first,modelId:nextModel,factory:nextMirror,protocolId:protocol}:first,true];
 f.methods[nextMirror]={...f.methods[f.mirror],remoteModel:async()=>({...oldRemote,modelId:nextModel,protocolId:protocol,factory:nextFactory})};
 const result=await d.receiveRemoteNetwork(f.input);
 assert.equal(result.status,'verified');assert.deepEqual(result.manifest.factories.map(x=>x.address),[f.factory,nextFactory]);
 assert.equal(result.manifest.sourceCoordinator,f.coordinator);assert.equal(result.manifest.contracts.Treasury.address,f.components.treasury);
});
test('unreceived mirror, changed module/runtime, invalid proof and inconsistent independent finality cannot publish a Source context',async()=>{
 for(const mutate of [f=>f.methods[f.coordinator].treasuryInstallationGuard=async()=>address(553),f=>f.state.badModule=true,f=>f.state.badSourceRuntime=true,f=>f.state.badProof=true,f=>f.state.wrongRoot=true,f=>f.state.wrongTimestamp=true,f=>f.state.mirrored=false]){
  const f=remoteFixture();mutate(f);await assert.rejects(()=>d.receiveRemoteNetwork(f.input));
 }
 const f=remoteFixture();f.state.foreignFamily=true;assert.equal((await d.receiveRemoteNetwork(f.input)).manifest.factories.length,0,'unsupported adapters are skipped, never represented as executable V3 pools');
});
test('authenticated durable receipts survive Root outages only for the exact previous Source domain and runtime',async()=>{
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'lh-received-source-'));
 try{
  const f=remoteFixture(),received=await d.receiveRemoteNetwork(f.input),file=d.persistRemoteContext(root,received),cached=d.loadRemoteContext(root,8453);
  assert.equal(fs.statSync(path.join(root,'.receipt-auth.key')).mode&0o777,0o600);
  const live=await d.validateCachedSource({home:f.home,cached,sourceProvider:f.sourceProvider,abis:f.input.abis,contract:f.contract});
  assert.equal(live.homeUnavailable,true);assert.equal(live.assurance,'previously-received-source-validated');assert.equal(live.readOnly,false);
  f.state.badSourceRuntime=true;await assert.rejects(()=>d.validateCachedSource({home:f.home,cached,sourceProvider:f.sourceProvider,abis:f.input.abis,contract:f.contract}),/runtime/);f.state.badSourceRuntime=false;
  await assert.rejects(()=>d.validateCachedSource({home:{...f.home,chainId:1},cached,sourceProvider:f.sourceProvider,abis:f.input.abis,contract:f.contract}),/domain/);
  const forged=JSON.parse(fs.readFileSync(file));forged.manifest.contracts.DepositorVoting.address=address(987);fs.writeFileSync(file,JSON.stringify(forged));assert.throws(()=>d.loadRemoteContext(root,8453),/authentication/);
  fs.unlinkSync(file);fs.symlinkSync(path.join(root,'foreign.json'),file);assert.throws(()=>d.loadRemoteContext(root,8453),/symlink/);
 }finally{fs.rmSync(root,{recursive:true,force:true});}
});
test('remote discovery is paginated fairly, records verified state and never persists operator premium RPCs',async()=>{
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'lh-received-source-'));
 try{
  const f=remoteFixture(),urls=[];
  const records=await d.discoverRemoteNetworks({...f.input,certificates:[f.certificate],directory:root,providerFactory:url=>{urls.push(url);return f.sourceProvider;},privateRpcForChain:()=> 'https://premium.invalid/private-secret'});
  assert.equal(records[0].status,'verified');assert.equal(urls[0],'https://premium.invalid/private-secret');
  assert.doesNotMatch(fs.readFileSync(path.join(root,'8453.json'),'utf8'),/private-secret|premium/);
  const cached=d.loadRemoteContext(root,8453);assert.equal(cached.status,'verified');
  f.state.installed=false;const results=await d.discoverRemoteNetworks({...f.input,certificates:[f.certificate,hash(78),hash(79)],offset:1,maximum:1,providerFactory:()=>{throw Error('No candidate Source request allowed');}});
  assert.equal(results.length,1);assert.equal(results[0].certificate,hash(78));assert.equal(results[0].status,'not-admitted');
 }finally{fs.rmSync(root,{recursive:true,force:true});}
});
test('the installed network directory is paginated on-chain, without relying on candidate event history or a database',async()=>{
 const f=remoteFixture(),page=await d.installedCertificates({manifest:f.home,provider:f.homeProvider,abis:f.input.abis,block:100,contract:f.contract,maximum:1});
 assert.deepEqual(page.certificates,[f.certificate]);assert.equal(page.nextOffset,1);assert.equal(page.complete,true);
 assert.equal((await d.installedCertificates({manifest:f.home,provider:f.homeProvider,abis:f.input.abis,block:100,contract:f.contract,offset:1})).certificates.length,0);
 await assert.rejects(()=>d.installedCertificates({manifest:f.home,provider:f.homeProvider,abis:f.input.abis,block:100,contract:f.contract,maximum:65}),/page/);
});
test('durable Source discovery works without Root and a lost or forged receipt cannot become a new admission',async()=>{
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'lh-durable-source-'));try{
  const f=remoteFixture(),received=await d.receiveRemoteNetwork(f.input),file=d.persistRemoteContext(root,received);
  const options={home:f.home,abis:f.input.abis,directory:root,providerFactory:()=>f.sourceProvider,contract:f.contract};
  const rows=await d.durableSourceRecords(options);assert.equal(rows.length,1);assert.equal(rows[0].homeUnavailable,true);assert.equal(rows[0].networkLabel,'BASE');
  const forged=JSON.parse(fs.readFileSync(file));forged.certificate=hash(999);fs.writeFileSync(file,JSON.stringify(forged));assert.deepEqual(await d.durableSourceRecords(options),[]);
  fs.unlinkSync(file);assert.deepEqual(await d.durableSourceRecords(options),[]);
 }finally{fs.rmSync(root,{recursive:true,force:true});}
});

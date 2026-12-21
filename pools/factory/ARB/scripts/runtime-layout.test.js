// SPDX-License-Identifier: MIT
'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const{ethers}=require('../contract_commands');
const{envKey,ranges,normalizeRuntime,artifactLayout,extractLinks,selectRuntimeLayout,discoverLibraries}=require('./runtime-layout');
const address=n=>ethers.getAddress('0x'+n.toString(16).padStart(40,'0'));
function fixture(){
 const rootLinks={'src/AlphaLib.sol':{AlphaLib:[{start:8,length:20},{start:36,length:20}]},'src/BetaLib.sol':{BetaLib:[{start:64,length:20}]}};
 const betaLinks={'src/AlphaLib.sol':{AlphaLib:[{start:40,length:20}]}};
 function compiled(name,size,fill,links={},immutableReferences={}){let bytes=new Uint8Array(size).fill(fill);for(const libs of Object.values(links))for(const refs of Object.values(libs))for(const r of refs)bytes.fill(0,r.start,r.start+r.length);for(const refs of Object.values(immutableReferences))for(const r of refs)bytes.fill(0,r.start,r.start+r.length);return{abi:[],metadata:{settings:{compilationTarget:{[`src/${name}.sol`]:name}}},deployedBytecode:{object:ethers.hexlify(bytes),linkReferences:links,immutableReferences}};}
 const root=compiled('RangeManager',200,0x11,rootLinks,{testValue:[{start:120,length:32},{start:160,length:32}]}),treasury=compiled('Treasury',200,0x11,rootLinks,{testValue:[{start:120,length:32},{start:160,length:32}]});
 const alpha=compiled('AlphaLib',80,0x33,{}, {library_deploy_address:[{start:4,length:32}]}),beta=compiled('BetaLib',120,0x22,betaLinks,{library_deploy_address:[{start:0,length:32}]});
 const layout={contracts:{rangeManager:artifactLayout(root,'RangeManager'),treasury:artifactLayout(treasury,'Treasury')},libraries:{
  AlphaLib:{...artifactLayout(alpha,'AlphaLib'),envKey:envKey('AlphaLib'),abi:[]},BetaLib:{...artifactLayout(beta,'BetaLib'),envKey:envKey('BetaLib'),abi:[]}}};
 const materialize=(artifact,links,self)=>{const data=ethers.getBytes(artifact.deployedBytecode.object);for(const libs of Object.values(artifact.deployedBytecode.linkReferences))for(const[name,refs]of Object.entries(libs))for(const r of refs)data.set(ethers.getBytes(links[name]),r.start);for(const[id,refs]of Object.entries(artifact.deployedBytecode.immutableReferences))for(const r of refs)data.set(ethers.getBytes(ethers.zeroPadValue(id==='library_deploy_address'?self:'0x1234',32)),r.start);return ethers.hexlify(data);};
 const links={AlphaLib:address(101),BetaLib:address(102)},map=new Map(),calls=[];
 map.set(address(1),materialize(root,links));map.set(links.AlphaLib,materialize(alpha,{},links.AlphaLib));map.set(links.BetaLib,materialize(beta,links,links.BetaLib));
 const contracts={rangeManager:{address:address(1),codeHash:ethers.keccak256(map.get(address(1)))}};
 const provider={getCode:async(a,tag)=>{calls.push({address:a,tag});return map.get(ethers.getAddress(a))||'0x';}};
 const discover=()=>discoverLibraries({contracts,layout,provider,blockTag:77});
 return{root,treasury,alpha,beta,layout,materialize,links,map,calls,contracts,provider,discover};
}
test('received runtime references reveal actual unique links and traverse their libraries at one block',async()=>{
 const f=fixture(),result=await f.discover();assert.deepEqual(Object.keys(result),['AlphaLib','BetaLib']);
 assert.equal(result.AlphaLib.address,f.links.AlphaLib);assert.equal(result.AlphaLib.codeHash,ethers.keccak256(f.map.get(f.links.AlphaLib)));assert.equal(result.AlphaLib.envKey,'ALPHA_LIB');
 assert.deepEqual(result.AlphaLib.linkedFrom.map(x=>x.contract),['RangeManager','BetaLib']);assert.deepEqual(result.AlphaLib.owners,['RangeManager']);
 assert.equal(f.calls.length,3);assert.ok(f.calls.every(c=>c.tag===77));
});
test('Treasury can retain different actual Revenue-style library addresses without restricting a new pool',async()=>{
 const f=fixture(),links={AlphaLib:address(201),BetaLib:address(202)},treasury=address(2);
 f.map.set(treasury,f.materialize(f.treasury,links));f.map.set(links.AlphaLib,f.materialize(f.alpha,{},links.AlphaLib));f.map.set(links.BetaLib,f.materialize(f.beta,links,links.BetaLib));
 f.contracts.treasury={address:treasury,codeHash:ethers.keccak256(f.map.get(treasury))};
 const result=await f.discover();assert.deepEqual(Object.keys(result),['AlphaLib','BetaLib','Treasury/AlphaLib','Treasury/BetaLib']);
 assert.equal(result.AlphaLib.address,f.links.AlphaLib);assert.equal(result['Treasury/AlphaLib'].address,links.AlphaLib);assert.equal(result['Treasury/AlphaLib'].envKey,'TREASURY_ALPHA_LIB');
 assert.deepEqual(result['Treasury/BetaLib'].owners,['Treasury']);assert.equal(f.calls.length,6);
});
test('Treasury and native roots sharing the same links export each address once with all owners',async()=>{
 const f=fixture(),treasury=address(2);f.map.set(treasury,f.materialize(f.treasury,f.links));f.contracts.treasury={address:treasury,codeHash:ethers.keccak256(f.map.get(treasury))};
 const result=await f.discover();assert.equal(Object.keys(result).length,2);assert.deepEqual(result.BetaLib.owners,['RangeManager','Treasury']);assert.equal(f.calls.length,4);
});
test('different addresses for one dependency within the same runtime graph are rejected',async()=>{
 const f=fixture();f.map.set(f.links.BetaLib,f.materialize(f.beta,{AlphaLib:address(201)},f.links.BetaLib));
 await assert.rejects(f.discover(),/conflicting addresses/);
});
test('disagreeing repeated links and zero addresses cannot be displayed as a valid library',async()=>{
 for(const bad of [address(201),ethers.ZeroAddress]){const f=fixture(),data=ethers.getBytes(f.map.get(address(1)));data.set(ethers.getBytes(bad),36);f.map.set(address(1),ethers.hexlify(data));f.contracts.rangeManager.codeHash=ethers.keccak256(f.map.get(address(1)));await assert.rejects(f.discover(),/link address/);}
});
test('altered library code outside linked or immutable slots is rejected',async()=>{
 const f=fixture(),data=ethers.getBytes(f.map.get(f.links.AlphaLib));data[70]^=1;f.map.set(f.links.AlphaLib,ethers.hexlify(data));await assert.rejects(f.discover(),/runtime.*layout/i);
});
test('altered native code fails normalized shape even with a forged matching descriptor hash',async()=>{
 const f=fixture(),data=ethers.getBytes(f.map.get(address(1)));data[90]^=1;f.map.set(address(1),ethers.hexlify(data));f.contracts.rangeManager.codeHash=ethers.keccak256(f.map.get(address(1)));await assert.rejects(f.discover(),/runtime.*layout/i);
});
test('library self-address immutable must be its actual deployment address',async()=>{
 const f=fixture();f.map.set(f.links.AlphaLib,f.materialize(f.alpha,{},address(999)));await assert.rejects(f.discover(),/self-address/);
});
test('different occurrences of one immutable cannot hide different constructor values',async()=>{
 const f=fixture(),data=ethers.getBytes(f.map.get(address(1)));data[191]^=1;f.map.set(address(1),ethers.hexlify(data));f.contracts.rangeManager.codeHash=ethers.keccak256(f.map.get(address(1)));await assert.rejects(f.discover(),/Immutable differs/);
});
test('absent code, stale root descriptor hash and missing native library metadata are rejected',async()=>{
 const a=fixture();a.map.delete(a.links.AlphaLib);await assert.rejects(a.discover(),/no runtime/);
 const b=fixture();b.contracts.rangeManager.codeHash=ethers.ZeroHash;await assert.rejects(b.discover(),/changed/);
 const c=fixture();delete c.layout.libraries.AlphaLib;await assert.rejects(c.discover(),/absent/);
});
test('different libraries cannot alias the same deployed address',async()=>{
 const f=fixture(),data=ethers.getBytes(f.map.get(address(1)));data.set(ethers.getBytes(f.links.AlphaLib),64);f.map.set(address(1),ethers.hexlify(data));f.contracts.rangeManager.codeHash=ethers.keccak256(f.map.get(address(1)));await assert.rejects(f.discover(),/ambiguous deployment/);
});
test('source name and environment metadata must agree with the actual compiled link',async()=>{
 for(const change of [{source:'src/Other.sol'},{envKey:'GOVERNANCE_PRIVATE_KEY'}]){const f=fixture();Object.assign(f.layout.libraries.AlphaLib,change);await assert.rejects(f.discover(),/absent/);}
});
test('unused library metadata cannot add an unauthenticated extra contract',async()=>{
 const f=fixture();f.layout.libraries.ExtraLib={...f.layout.libraries.AlphaLib,name:'ExtraLib'};await assert.rejects(f.discover(),/unreferenced/);
});
test('reference boundaries, width and overlap are validated before reading bytecode',()=>{
 const f=fixture();for(const ref of [{start:-1,length:20},{start:190,length:20},{start:8,length:19},{start:120,length:20}]){const layout=structuredClone(f.layout.contracts.rangeManager);layout.linkReferences['src/AlphaLib.sol'].AlphaLib=[ref];assert.throws(()=>ranges(layout));}
 const noImmutable=structuredClone(f.layout.contracts.rangeManager);noImmutable.immutableReferences={testValue:[{start:120,length:31}]};assert.throws(()=>ranges(noImmutable));
});
test('compiled layout generation rejects unknown target or unresolved placeholder',()=>{
 const f=fixture();assert.throws(()=>artifactLayout(f.root,'AnotherName'));
 const artifact=structuredClone(f.root);artifact.deployedBytecode.object='0x__unknown__';assert.throws(()=>artifactLayout(artifact,'RangeManager'));
});
test('shipped metadata covers Standard, DN and Stable without an out directory',()=>{
 for(const filename of ['pool-layout.json','pool-layout.previous.json']){
 const metadata=JSON.parse(fs.readFileSync(path.join(__dirname,'..',filename),'utf8'));
 assert.equal(metadata.schema,'liquidhub.pool-runtime-layout.v1');assert.equal(metadata.schemaVersion,1);
 const profiles=[['Standard',8],['DN',10]];
 if(filename==='pool-layout.json')profiles.push(['Stable',8]);
 for(const[profile,count]of profiles){const item=metadata[profile];assert.equal(Object.keys(item.libraries).length,count);for(const record of [...Object.values(item.contracts),...Object.values(item.libraries)]){ranges(record);assert.equal(ethers.isHexString(record.normalizedRuntimeHash,32),true);}for(const record of Object.values(item.libraries)){assert.equal(record.envKey,envKey(record.name));assert.ok(Array.isArray(record.abi));}}
 if(filename==='pool-layout.json')assert.notEqual(metadata.Stable.contracts.rangeManager.normalizedRuntimeHash,metadata.Standard.contracts.rangeManager.normalizedRuntimeHash);
 }
 assert.equal(envKey('RangeOperations'),'RANGE_OPERATIONS_LIB');assert.equal(envKey('DnDepositLib'),'DN_DEPOSIT_LIB');
});
test('received layouts select either version and reject unknown, mixed or ambiguous roots', async () => {
 const previous = fixture();
 const current = structuredClone(previous.layout);
 const update = (kind, artifact) => {
  const next = structuredClone(artifact);
  const bytes = ethers.getBytes(next.deployedBytecode.object);
  bytes[0] ^= 0x01;
  next.deployedBytecode.object = ethers.hexlify(bytes);
  current.contracts[kind] = artifactLayout(next, current.contracts[kind].name);
  return previous.materialize(next, previous.links);
 };
 const rootAddress = address(1), treasuryAddress = address(2);
 const previousTreasury = previous.materialize(previous.treasury, previous.links);
 const currentRoot = update('rangeManager', previous.root);
 const currentTreasury = update('treasury', previous.treasury);
 const runtimes = { [rootAddress.toLowerCase()]: previous.map.get(rootAddress), [treasuryAddress.toLowerCase()]: previousTreasury };
 const contracts = {
  ...previous.contracts,
  treasury: { address: treasuryAddress, codeHash: ethers.keccak256(previousTreasury) },
 };
 const layouts = [current, previous.layout];
 assert.equal(selectRuntimeLayout(layouts, contracts, runtimes), previous.layout);
 assert.throws(() => selectRuntimeLayout([previous.layout, previous.layout], contracts, runtimes), /exactly one/);
 runtimes[rootAddress.toLowerCase()] = currentRoot;
 assert.throws(() => selectRuntimeLayout(layouts, contracts, runtimes), /exactly one/);
 runtimes[treasuryAddress.toLowerCase()] = currentTreasury;
 assert.equal(selectRuntimeLayout(layouts, contracts, runtimes), current);
 contracts.rangeManager.codeHash = ethers.keccak256(currentRoot);
 contracts.treasury.codeHash = ethers.keccak256(currentTreasury);
 const libraries = await discoverLibraries({ contracts, layout: current, provider: previous.provider, blockTag: 77, runtimes });
 assert.deepEqual(Object.keys(libraries), ['AlphaLib', 'BetaLib']);
 runtimes[rootAddress.toLowerCase()] = '0x';
 assert.throws(() => selectRuntimeLayout(layouts, contracts, runtimes), /exactly one/);
});

test('link extraction preserves exact repeated offsets for public source inspection',()=>{
 const f=fixture(),links=extractLinks(f.map.get(address(1)),f.layout.contracts.rangeManager);assert.deepEqual(links[0].references,[{start:8,length:20},{start:36,length:20}]);assert.equal(links[0].source,'src/AlphaLib.sol');assert.equal(ethers.keccak256(normalizeRuntime(f.map.get(address(1)),f.layout.contracts.rangeManager)),f.layout.contracts.rangeManager.normalizedRuntimeHash);
});

// Keep the offline descriptor and verifier tests enabled when the App skips compilation.
if (process.env.LIQUIDHUB_CI_ABI !== 'false') for(const[variant,pool,count]of [
 ['Standard','UNI-ARB-WETH-USDC',8],
 ['DN','UNI-ARB-WETH-USDC-DN',10],
 ['Stable','UNI-ARB-USDC-USDT0',8],
]){
 const nativeRoot=path.resolve(__dirname,'../../..',pool,'out');
 test(`actual compiled ${variant} runtimes resolve all ${count} linked libraries`,{skip:!fs.existsSync(path.join(nativeRoot,'MultiUserVault.sol/MultiUserVault.json'))},async()=>{
  const layout=JSON.parse(fs.readFileSync(path.join(__dirname,'../pool-layout.json'),'utf8'))[variant],codes=new Map(),contracts={};
  const links=Object.fromEntries(Object.keys(layout.libraries).map((name,index)=>[name,address(1000+index)]));
  function runtime(record,self){
   const root=record.name==='GovernanceFeeRebate'?path.resolve(__dirname,'../../../governance/ARB/out'):nativeRoot;
   const artifact=JSON.parse(fs.readFileSync(path.join(root,`${record.name}.sol`,`${record.name}.json`),'utf8'));
   const data=ethers.getBytes(artifact.deployedBytecode.object.replace(/__\$[0-9a-fA-F]{34}\$__/g,'0'.repeat(40)));
   for(const libs of Object.values(record.linkReferences))for(const[name,refs]of Object.entries(libs))for(const r of refs)data.set(ethers.getBytes(links[name]),r.start);
   for(const[id,refs]of Object.entries(record.immutableReferences))for(const r of refs)data.set(ethers.getBytes(ethers.zeroPadValue(id==='library_deploy_address'?self:'0x1234',32)),r.start);
   return ethers.hexlify(data);
  }
  for(const[name,record]of Object.entries(layout.libraries))codes.set(links[name],runtime(record,links[name]));
  for(const[kind,record]of Object.entries(layout.contracts)){const at=address(Object.keys(contracts).length+1),code=runtime(record);codes.set(at,code);contracts[kind]={address:at,codeHash:ethers.keccak256(code)};}
  const previous=JSON.parse(fs.readFileSync(path.join(__dirname,'../pool-layout.previous.json'),'utf8'))[variant];
  const runtimes=Object.fromEntries([...codes].map(([at,code])=>[at.toLowerCase(),code]));
  assert.equal(selectRuntimeLayout(previous?[layout,previous]:[layout],contracts,runtimes),layout);
  const found=await discoverLibraries({contracts,layout,provider:{getCode:async(at,block)=>{assert.equal(block,123);return codes.get(ethers.getAddress(at))||'0x';}},blockTag:123});
  assert.equal(Object.keys(found).length,count);assert.deepEqual(Object.fromEntries(Object.entries(found).map(([name,record])=>[name,record.address])),links);
 });
}

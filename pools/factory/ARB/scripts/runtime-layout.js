// SPDX-License-Identifier: MIT
'use strict';
const {ethers}=require('../contract_commands');

function envKey(name){return name.replace(/Lib$/,'').replace(/([a-z0-9])([A-Z])/g,'$1_$2').toUpperCase()+'_LIB';}
function ranges(layout){
 if(!layout||!Number.isSafeInteger(layout.runtimeBytes)||layout.runtimeBytes<1||layout.runtimeBytes>24576||!ethers.isHexString(layout.normalizedRuntimeHash,32))throw Error('Invalid received runtime layout');
 const occupied=new Uint8Array(layout.runtimeBytes),links=[],immutables=[];let count=0;
 const check=(r,length)=>{if(!r||!Number.isSafeInteger(r.start)||r.start<0||r.length!==length||r.start+r.length>layout.runtimeBytes)throw Error('Invalid runtime reference');for(let i=r.start;i<r.start+r.length;i++){if(occupied[i])throw Error('Overlapping runtime references');occupied[i]=1;}if(++count>4096)throw Error('Too many runtime references');return{start:r.start,length:r.length};};
 for(const[source,libs]of Object.entries(layout.linkReferences||{}))for(const[name,refs]of Object.entries(libs)){
  if(!source||!name||!Array.isArray(refs)||!refs.length)throw Error('Missing library references');links.push({source,name,references:refs.map(r=>check(r,20))});
 }
 for(const[id,refs]of Object.entries(layout.immutableReferences||{})){
  if(!Array.isArray(refs)||!refs.length)throw Error('Missing immutable references');immutables.push({id,references:refs.map(r=>check(r,32))});
 }
 return{links,immutables};
}
function normalizeRuntime(runtime,layout,libraryAddress){
 if(!ethers.isHexString(runtime)||ethers.dataLength(runtime)!==layout.runtimeBytes)throw Error('Runtime size differs from received layout');
 const result=ethers.getBytes(runtime),refs=ranges(layout);
 for(const {id,references}of refs.immutables){const first=references[0],value=ethers.hexlify(result.slice(first.start,first.start+first.length));
  for(const r of references)if(ethers.hexlify(result.slice(r.start,r.start+r.length))!==value)throw Error('Immutable differs between its runtime references');
  if(id==='library_deploy_address'&&libraryAddress&&value.toLowerCase()!==ethers.zeroPadValue(libraryAddress,first.length).toLowerCase())throw Error('Library self-address does not match deployed runtime');
 }
 for(const {references}of [...refs.links,...refs.immutables])for(const r of references)result.fill(0,r.start,r.start+r.length);
 return ethers.hexlify(result);
}
function artifactLayout(artifact,name){
 const runtime=artifact?.deployedBytecode?.object?.replace(/__\$[0-9a-fA-F]{34}\$__/g,'0'.repeat(40));
 if(!ethers.isHexString(runtime)||runtime==='0x'||!Array.isArray(artifact.abi))throw Error('Missing compiled native runtime or ABI');
 const targets=Object.entries(artifact.metadata?.settings?.compilationTarget||{});
 if(targets.length!==1||targets[0][1]!==name)throw Error('Artifact compilation target mismatch');
 const layout={name,source:targets[0][0],runtimeBytes:ethers.dataLength(runtime),normalizedRuntimeHash:ethers.ZeroHash,
  linkReferences:artifact.deployedBytecode.linkReferences||{},immutableReferences:artifact.deployedBytecode.immutableReferences||{}};
 layout.normalizedRuntimeHash=ethers.keccak256(normalizeRuntime(runtime,layout));return layout;
}
function extractLinks(runtime,layout){
 const bytes=ethers.getBytes(runtime);return ranges(layout).links.map(({source,name,references})=>{
  const address=ethers.getAddress(ethers.hexlify(bytes.slice(references[0].start,references[0].start+20)));
  if(address===ethers.ZeroAddress||references.some(r=>ethers.getAddress(ethers.hexlify(bytes.slice(r.start,r.start+20)))!==address))throw Error('Library link address is zero or differs between references');
  return{source,name,address,references};
 });
}
// Select one complete layout using the already authenticated and block-pinned
// root runtimes. Linked libraries are still checked against that exact layout.
function selectRuntimeLayout(layouts, contracts, runtimes) {
 const entries = Object.entries(contracts).filter(([, contract]) => contract);
 if (!entries.length) throw Error('Native runtime set is empty');
 const matches = layouts.filter(layout => entries.every(([kind, contract]) => {
  const record = layout?.contracts?.[kind];
  const runtime = runtimes[contract.address.toLowerCase()];
  if (!record || !ethers.isHexString(runtime) || ethers.dataLength(runtime) !== record.runtimeBytes) return false;
  try {
   return ethers.keccak256(normalizeRuntime(runtime, record)) === record.normalizedRuntimeHash;
  } catch {
   return false;
  }
 }));
 if (matches.length !== 1) throw Error('Native runtimes must match exactly one received layout');
 return matches[0];
}
async function discoverLibraries({contracts,layout,provider,blockTag,runtimes={}}){
 if(!layout?.contracts||!layout.libraries||Object.keys(layout.libraries).length>32)throw Error('Native library layout unavailable');
 const found=new Map(),addresses=new Map(),cache={...runtimes};
 const codeAt=async address=>{const key=address.toLowerCase();if(!cache[key])cache[key]=await provider.getCode(address,blockTag);return cache[key];};
 const examine=(owner,runtime,received,root,graph,queue)=>{
  if(ethers.keccak256(normalizeRuntime(runtime,received,owner.library?owner.address:undefined))!==received.normalizedRuntimeHash)throw Error('Runtime does not match the received native source layout');
  for(const link of extractLinks(runtime,received)){
   const lib=layout.libraries[link.name];
   if(!lib||lib.name!==link.name||lib.source!==link.source||lib.envKey!==envKey(link.name)||!Array.isArray(lib.abi))throw Error('Linked library is absent from the received catalogue');
   if(graph.has(link.name)&&graph.get(link.name)!==link.address)throw Error('Library has conflicting addresses inside one native runtime graph');
   if(addresses.has(link.address.toLowerCase())&&addresses.get(link.address.toLowerCase())!==link.name)throw Error('Different libraries share an ambiguous deployment address');
   const key=link.name+':'+link.address.toLowerCase();
   if(!found.has(key)){found.set(key,{name:link.name,source:link.source,envKey:lib.envKey,address:link.address,abi:lib.abi,owners:[],linkedFrom:[]});addresses.set(link.address.toLowerCase(),link.name);}
   const entry=found.get(key);if(!entry.owners.includes(root))entry.owners.push(root);
   if(!entry.linkedFrom.some(item=>item.contract===owner.name&&item.address===owner.address))entry.linkedFrom.push({contract:owner.name,address:owner.address,references:link.references});
   if(!graph.has(link.name)){graph.set(link.name,link.address);queue.push(entry);}
  }
 };
 for(const[kind,entry]of Object.entries(contracts)){
  if(!entry)continue;const received=layout.contracts[kind];if(!received)throw Error('Native contract missing from runtime layout');
  const runtime=await codeAt(entry.address);if(!ethers.isHexString(runtime)||runtime==='0x'||ethers.keccak256(runtime)!==entry.codeHash)throw Error('Native runtime changed during library discovery');
  // A shared Treasury can legitimately retain an older deployment of the same
  // library code. Consistency is enforced per received contract/dependency graph,
  // never by forcing every future pool onto its Treasury's library addresses.
  const graph=new Map(),queue=[];examine({name:received.name,address:entry.address},runtime,received,received.name,graph,queue);
  for(let i=0;i<queue.length;i++){
   if(queue.length>32)throw Error('Too many received linked libraries');const linked=queue[i],native=layout.libraries[linked.name];
   const code=await codeAt(linked.address);if(!ethers.isHexString(code)||code==='0x')throw Error('Linked library has no runtime');
   examine({name:linked.name,address:linked.address,library:true},code,native,received.name,graph,queue);linked.codeHash=ethers.keccak256(code);linked.runtimeBytes=ethers.dataLength(code);
  }
 }
 const groups=new Map();for(const entry of found.values()){if(!groups.has(entry.name))groups.set(entry.name,[]);groups.get(entry.name).push(entry);}
 if(groups.size!==Object.keys(layout.libraries).length)throw Error('Received library layout contains an unreferenced library');
 const result={};for(const[name,entries]of groups){
  entries.sort((a,b)=>Number(a.owners.every(owner=>owner==='Treasury'))-Number(b.owners.every(owner=>owner==='Treasury'))||a.address.localeCompare(b.address));
  for(let i=0;i<entries.length;i++){const entry=entries[i],owner=entry.owners.find(item=>item!=='Treasury')||'Treasury',key=i===0?name:`${owner}/${name}`;
   if(result[key])throw Error('Ambiguous library display key');
   result[key]={...entry,envKey:i===0?entry.envKey:owner==='Treasury'?`TREASURY_${entry.envKey}`:null};
  }
 }
 return Object.fromEntries(Object.entries(result).sort(([a],[b])=>a.localeCompare(b)));
}
module.exports={envKey,ranges,normalizeRuntime,artifactLayout,extractLinks,selectRuntimeLayout,discoverLibraries};

#!/usr/bin/env node
'use strict';
const fs=require('node:fs');
const {ethers}=require('../contract_commands');
const ROLES={factory:1,npm:2,router:3,safeProxy:4,singleton:5};
/** Genesis references are operator-received, never a candidate's mask list.
 * Optional masks come exclusively from the matching compiler runtime artifact.
 * Without that artifact the complete runtime, including constants, is pinned. */
function build(references){
 if(!Array.isArray(references)||!references.length||references.length>32)throw Error('Supply 1–32 received runtime references');
 const ids=[],rules=[],sources=[],seen=new Set(),roles=new Set();
 for(const ref of references){
  const role=ROLES[ref.role];if(!role||!ethers.isHexString(ref.code)||ref.code==='0x'||(ref.code.length-2)/2>24576||ref.offsets||ref.lengths)throw Error('Invalid received code reference; candidate masks are forbidden');
  if(ref.codeHash&&ethers.keccak256(ref.code)!==ref.codeHash)throw Error('Received runtime hash mismatch');
  const bytes=Uint8Array.from(ethers.getBytes(ref.code)),offsets=[],lengths=[];
  if(ref.artifact){
   const runtime=ref.artifact.deployedBytecode;
   if(!runtime||typeof runtime.object!=='string')throw Error('Compiler deployed runtime required');
   const refs=[...Object.values(runtime.immutableReferences||{}).flat(),...Object.values(runtime.linkReferences||{}).flatMap(byName=>Object.values(byName).flat())].sort((a,b)=>a.start-b.start);
   const compiled=runtime.object.replace(/^0x/,'');if(compiled.length!==bytes.length*2)throw Error('Compiler runtime size mismatch');
   let last=0;for(const r of refs){if(!Number.isSafeInteger(r.start)||!Number.isSafeInteger(r.length)||r.length<1||r.length>32||r.start<last||r.start+r.length>bytes.length)throw Error('Invalid compiler references');offsets.push(r.start);lengths.push(r.length);last=r.start+r.length;}
   let normalized=compiled;for(let i=offsets.length-1;i>=0;--i){normalized=normalized.slice(0,offsets[i]*2)+'00'.repeat(lengths[i])+normalized.slice((offsets[i]+lengths[i])*2);bytes.fill(0,offsets[i],offsets[i]+lengths[i]);}
   if(!/^[a-fA-F0-9]+$/.test(normalized)||ethers.hexlify(bytes).toLowerCase()!=='0x'+normalized.toLowerCase())throw Error('The compiler runtime differs outside its immutable/link references');
  }
  const rule={normalizedHash:ethers.keccak256(bytes),size:bytes.length,offsets,lengths,role};
  const id=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['uint8','bytes32','uint32','uint32[]','uint8[]'],[role,rule.normalizedHash,rule.size,offsets,lengths]));
  if(!seen.has(id)){ids.push(id);rules.push(rule);sources.push({role:ref.role,chainId:ref.chainId,address:ref.address,blockHash:ref.blockHash,codeHash:ethers.keccak256(ref.code),maskSource:ref.artifact?'matching compiler immutable/link references':'exact full runtime'});seen.add(id);}roles.add(role);
 }
 if(roles.size!==5)throw Error('Factory, position manager, router, Safe proxy and Safe singleton references are all required');
 return{schema:'liquidhub.received-code-identity.v1',ids,rules,sources,networkBroadcast:false};
}
if(require.main===module){try{const[input,output]=process.argv.slice(2);if(!input||!output)throw Error('Usage: received-runtime-references.json new-code-identity.json');const references=JSON.parse(fs.readFileSync(input,'utf8'));fs.writeFileSync(output,JSON.stringify(build(references),null,2)+'\n',{flag:'wx'});process.stdout.write('Prepared immutable genesis code identities. No transaction.\n');}catch(e){process.stderr.write(e.message+'\n');process.exitCode=1;}}
module.exports={build,ROLES};

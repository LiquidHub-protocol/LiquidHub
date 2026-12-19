'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {prepare}=require('../prepare-author-keeper-proof.cjs');
const {ethers}=require('../../contract_commands');
const abis=require('../../abi.json');
const coder=ethers.AbiCoder.defaultAbiCoder();
const addr=n=>ethers.getAddress('0x'+String(n).padStart(40,'0'));
const h=word=>ethers.id(word);
test('public tool builds an unsigned job with the keeper commitment and the canonical destination vacancy proof at one block',async()=>{
  const raw=coder.encode(['address','address','uint256','bytes32'],[addr(8),addr(9),100n,h('LIQUIDHUB_POOL_AUTHOR_V1')]);
  const r={instanceId:h('instance'),modelId:h('model'),chainId:'8453',configurationHash:ethers.keccak256(raw),economicHash:h('economics'),installationHash:h('install'),rpcReportDigest:h('RPC report'),dexFeePips:'100',evidenceDigest:h('evidence')};
  const code='0x6000',codeHash=ethers.keccak256(code),network=h('network'),header=h('header');
  const model=[r.modelId,8453,h('dex'),addr(5),codeHash,addr(4),codeHash,h('template'),r.economicHash,h('domain'),h('constraints'),h('review'),0];
  const review=new ethers.Interface(abis.PoolExternalAddressReview);
  const targets=new Map();let verified=0;
  function implement(address,abi,values){targets.set(address,new Map(Object.entries(values).map(([name,result])=>{
    const iface=new ethers.Interface(abi),fragment=iface.getFunction(name);return [fragment.selector,(tx)=>iface.encodeFunctionResult(fragment,result(...iface.decodeFunctionData(fragment,tx.data)))];})));}
  implement(addr(1),abis.PoolExternalAddressReview,{catalogue:()=>[addr(2)],identityOf:()=>[h('pair')],proveRemoteKeeper:(req,s,proof,d,absence)=>{
    assert.equal(req.configurationHash,r.configurationHash);assert.equal(s.blockHash,header);assert.equal(d.blockHash,header);
    assert.equal(s.account,addr(5));assert.equal(d.account,addr(6));assert.equal(proof[0],'0xc0');assert.equal(absence[0],'0xc0');verified++;return [true];}});
  implement(addr(2),abis.PoolCatalogue,{model:()=>[model,true,0],admissionRegistry:()=>[addr(3)],governance:()=>[addr(7)]});
  implement(addr(3),abis.GovernanceAdmissionRegistry,{chains:()=>[addr(10),addr(11),network,addr(12),codeHash]});
  implement(addr(4),abis.GovernanceRemoteFamilyMirror,{remoteModel:()=>[model],chainBindings:()=>[[addr(7),addr(7),addr(6),...Array(9).fill(addr(10))]]});
  implement(addr(7),['function registry() view returns(address)'],{registry:()=>[addr(11)]});
  implement(addr(11),['function poolIdentitySlot(bytes32) pure returns(bytes32)'],{poolIdentitySlot:()=>[h('vacancy')]});
  const home={getCode:async()=>code,getNetwork:async()=>({chainId:42161n}),call:async tx=>targets.get(tx.to).get(tx.data.slice(0,10))(tx)};
  const calls=[];
  const source={getNetwork:async()=>({chainId:8453n}),send:async(method,args)=>{
    if(method==='eth_getBlockByHash')return {hash:header,number:'0xb'};
    assert.equal(method,'eth_getProof');assert.equal(args[2],'0xb');calls.push(args);
    return {address:args[0],codeHash,accountProof:['0xc0'],storageProof:[{key:args[1][0],proof:['0xc0']}]};}};
  const manifest={chainId:42161,contracts:{addressReview:{name:'PoolExternalAddressReview',address:addr(1),codeHash}}};
  const result=await prepare(manifest,{request:r,configuration:raw},header,home,source);
  assert.equal(verified,1);assert.equal(calls.length,2);assert.equal(result.jobs[0].command,'pool/prove-remote-keeper');
  assert.equal(calls[1][1][0],h('vacancy'));assert.equal(calls[0][1][0],ethers.keccak256(coder.encode(['bytes32','bytes32','address','bytes32'],[h('LIQUIDHUB_POOL_AUTHOR_V1'),r.configurationHash,addr(9),r.rpcReportDigest])));
  assert.ok(review.encodeFunctionData('proveRemoteKeeper',result.jobs[0].args));
});

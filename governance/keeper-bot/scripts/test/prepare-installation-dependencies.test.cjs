'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {ethers}=require('../../contract_commands');
const {collect,REVIEW}=require('../prepare-installation-dependencies.cjs');
const {useful}=require('../../automation/multichain-maintenance');

function fixture(){
  const hash=text=>ethers.id(text),address=n=>ethers.getAddress(ethers.toBeHex(n,20));
  const abi=ethers.AbiCoder.defaultAbiCoder(),instance=hash('pool'),publicationTx=hash('publication');
  const digest=hash('command'),code='0x6000',codeHash=ethers.keccak256(code);
  const root=hash('root'),blockHash=hash('block'),network=hash('Arbitrum'),keys=['token','oracle','model quarantine','family quarantine','model protection'].map(hash);
  const review=[address(4),codeHash,1,keys],rawReview=abi.encode([REVIEW],[review]),reviewHash=ethers.keccak256(rawReview);
  const journalInterface=new ethers.Interface(['event InstallationDependencyReview(bytes32 indexed digest,bytes32 indexed reviewHash,bytes review)']);
  const event=journalInterface.encodeEventLog('InstallationDependencyReview',[digest,reviewHash,rawReview]);
  const log={address:address(3),...event};
  const manifest={chainId:8453,contracts:{
    RemotePoolCoordinator:{name:'RemotePoolCoordinator',address:address(1),codeHash},
    RemoteInstallationBook:{name:'RemoteInstallationBook',address:address(2),codeHash}}};
  const slots=keys.map(k=>ethers.keccak256(abi.encode(['bytes32','uint256'],[k,1])));
  const state={cached:ethers.ZeroHash,calls:0,status:false,proofRows:slots.map((key,i)=>({key,proof:[ethers.toBeHex(i+1)]})).reverse()};
  const book={instanceEnvelope:async()=>digest,instanceDependencyReview:async()=>reviewHash,
    dependencyProofBlock:async()=>state.cached,refreshDependencyProofs:{staticCall:async(...args)=>{
      assert.deepEqual(args[3],slots.map((_,i)=>[ethers.toBeHex(i+1)]));return state.status;}}};
  const contracts={GovernanceCommandJournal:{interface:journalInterface},RemoteInstallationBook:book,RemotePoolCoordinator:{
    installationBook:async()=>address(2),'configuration()':async()=>({sourceNetwork:network,sourceCommandJournal:address(3),finalityStore:address(5)})},
    CanonicalFinalityStore:{latestRollupBlock:async()=>[50n,blockHash],finalizedStateRoot:async()=>[root,1000n]}};
  const source={getNetwork:async()=>({chainId:42161n}),getTransactionReceipt:async()=>({logs:[log]}),send:async(method)=>{
    if(method==='eth_getBlockByHash')return {hash:blockHash,number:'0x32',stateRoot:root};
    assert.equal(method,'eth_getProof');state.calls++;return{address:address(4),codeHash,accountProof:['0xc0'],storageProof:state.proofRows};
  }};
  const destination={getNetwork:async()=>({chainId:8453n}),getCode:async()=>code,getBlock:async()=>({timestamp:1500})};
  const run=()=>collect({instance,manifest,publicationTx},{source,destination,contract:(_,name)=>contracts[name]});
  return {run,state,book,blockHash};
}
test('one batch of exact suspension keys, including a proven suspension, yields a keeper job only once',async()=>{
  const f=fixture(),packet=await f.run();
  assert.equal(f.state.calls,1);assert.equal(packet.jobs.length,1);
  assert.equal(await useful(packet.jobs[0],{installationBook:f.book}),true);
  f.state.cached=f.blockHash;
  assert.equal(await useful(packet.jobs[0],{installationBook:f.book}),false);
  const positional=structuredClone(packet.jobs[0]);positional.args[2]=Object.values(positional.args[2]);
  assert.equal(await useful(positional,{installationBook:f.book}),false);
  assert.equal((await f.run()).jobs.length,0);assert.equal(f.state.calls,1);
});
test('a missing authenticated storage slot prevents preparation',async()=>{
  const f=fixture();f.state.proofRows.pop();
  await assert.rejects(f.run(),/Incomplete dependency registry proof/);
});

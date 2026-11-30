'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const {ethers}=require('../../contract_commands');
const {collect,EXPOSURE,ELIGIBILITY,domains}=require('../prepare-checkpoint-proof.cjs');
const {boundary,anchorPacket}=require('../rebate-identity-proof.cjs');
const {executionRlp}=require('../prepare-ethereum-finality.cjs');
const fixture=JSON.parse(fs.readFileSync(path.join(__dirname,'../../test/fixtures/base-anchor-live.json'),'utf8'));
const address=n=>ethers.getAddress('0x'+n.toString(16).padStart(40,'0'));
test('renaming the exposure timestamp preserves its canonical binary commitment',()=>{
 const coder=ethers.AbiCoder.defaultAbiCoder(),values=[9000n,1n,2n,50000000000n,45000000000n,40000000000n,true,0n];
 const observation={checkpointTime:values[0],revision:values[1],generation:values[2],credited:values[3],value:values[4],matured:values[5],valid:values[6],zeroSeconds:values[7]};
 const legacy='tuple(uint64 at,uint64 revision,uint64 generation,uint256 credited,uint256 value,uint256 matured,bool valid,uint64 zeroSeconds)';
 assert.equal(coder.encode([EXPOSURE],[observation]),coder.encode([legacy],[values]));
 const entry=require('../../abi.json').MultichainExposureHub.find(item=>item.type==='function'&&item.name==='submitExposure');
 assert.equal(entry.inputs[2].components[0].name,'checkpointTime');
});
function setup({published=true,received=false,contractWallet=false,wrongRoot=false}={}){
 const tuple=ethers.decodeRlp(fixture.executionHeader),q=x=>x==='0x'?'0x0':x;
 const header={parentHash:tuple[0],sha3Uncles:tuple[1],miner:tuple[2],stateRoot:tuple[3],transactionsRoot:tuple[4],receiptsRoot:tuple[5],logsBloom:tuple[6],difficulty:q(tuple[7]),number:tuple[8],gasLimit:tuple[9],gasUsed:tuple[10],timestamp:tuple[11],extraData:tuple[12],mixHash:tuple[13],nonce:tuple[14],baseFeePerGas:q(tuple[15]),withdrawalsRoot:tuple[16],blobGasUsed:q(tuple[17]),excessBlobGas:q(tuple[18]),parentBeaconBlockRoot:tuple[19],requestsHash:tuple[20],hash:fixture.blockHash};
 const at=BigInt(header.timestamp)/900n*900n,wallet=address(10),exporter=address(5),code='0x6000',codeHash=ethers.keccak256(code);
 const observation=[at,1n,0n,50000000000n,50000000000n,50000000000n,true,0n];
 const commitment=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32','uint256','bytes32','address','address',EXPOSURE],[domains.exposure,8453,fixture.network,exporter,wallet,observation]));
 let validations=0;
 const methods={
 [address(1)]:{receivers:async()=>address(2),submitExposure:{staticCall:async(...args)=>{validations++;assert.equal(args[0],'8453');assert.equal(args[3].state.account,exporter);assert.equal(args[4].account,wallet);return !received;}}},
 [address(2)]:{sourceChain:async()=>8453n,sourceNetwork:async()=>fixture.network,sourceJournal:async()=>exporter,sourceCodeHash:async()=>codeHash,verifier:async()=>address(3)},
 [address(3)]:{roots:async()=>address(4)},
 [address(4)]:{finalizedStateRoot:async()=>[wrongRoot?ethers.ZeroHash:header.stateRoot,BigInt(header.timestamp)]},
 [exporter]:{network:async()=>fixture.network,exposure:async()=>address(6),commitments:async()=>published?commitment:ethers.ZeroHash},
 [address(6)]:{historicalExposure:async()=>observation}
 };
 const source={getNetwork:async()=>({chainId:8453n}),getCode:async()=>code,send:async(method,args)=>{
  if(method==='eth_getBlockByHash')return header;assert.equal(method,'eth_getProof');
  return args[0].toLowerCase()===wallet.toLowerCase()?{codeHash:contractWallet?codeHash:ethers.keccak256('0x'),accountProof:['0xc0']}:{accountProof:['0xc0'],storageProof:[{proof:['0xc0']}]};
 }};
 const destination={getNetwork:async()=>({chainId:42161n}),getCode:async a=>a===wallet?(contractWallet?code:'0x'):code};
 const manifest={chainId:42161,contracts:{exposureHub:{name:'MultichainExposureHub',address:address(1),codeHash}}};
 return {config:{mode:'exposure',sourceChain:8453,wallet,at,blockHash:fixture.blockHash,manifest},dependencies:{source,destination,contract:a=>methods[ethers.getAddress(a)]},validations:()=>validations};
}
test('prepares the typed destination job only after the destination verifier simulation',async()=>{
 const f=setup(),result=await collect(f.config,f.dependencies);assert.equal(result.chainId,42161);assert.equal(result.status,'ready');assert.equal(result.jobs[0].command,'multichain/exposure');assert.equal(f.validations(),1);
 assert(!JSON.stringify(result,(_,v)=>typeof v==='bigint'?String(v):v).includes('http'));
});
test('an unpublished source checkpoint yields only a source publication, never a fictitious proof',async()=>{
 const f=setup({published:false}),result=await collect(f.config,f.dependencies);assert.equal(result.chainId,8453);assert.equal(result.jobs[0].command,'checkpoint/exposure');assert.equal(f.validations(),0);
});
test('duplicates produce no additional transaction job',async()=>{
 const f=setup({received:true}),result=await collect(f.config,f.dependencies);assert.equal(result.status,'already-received');assert.deepEqual(result.jobs,[]);
});
test('unknown independent finality and contract-account aliases are refused',async()=>{
 let f=setup({wrongRoot:true});await assert.rejects(collect(f.config,f.dependencies),/finalized root unavailable/);
 f=setup({contractWallet:true});await assert.rejects(collect(f.config,f.dependencies),/same EOA only/);
});

async function rebateFixture({sourceKind,localKind=0,member=true,nativeEpoch=false}={}) {
 const f=setup(), base=f.dependencies, coding=ethers.AbiCoder.defaultAbiCoder();
 const hash=(types,args)=>ethers.keccak256(coding.encode(types,args));
 const final=await base.source.send('eth_getBlockByHash',[fixture.blockHash,false]);
 const wallet=f.config.wallet,until=BigInt(final.timestamp)-2n,from=until-100n;
 const observation=[wallet,from,until,member?1n:0n,member],subject=address(5),chain=8453n,network=fixture.network;
 const key=hash(['bytes32','address','uint64','uint64'],[domains.eligibility,wallet,from,until]);
 const identityKey=hash(['bytes32','address','uint64','uint64','uint64'],[domains.identity,...observation.slice(0,4)]);
 const fact=hash(['bytes32','uint256','bytes32','address',ELIGIBILITY],[domains.eligibility,chain,network,subject,observation]);
 const identity=sourceKind===undefined?ethers.ZeroHash:hash(['bytes32','uint256','bytes32','address',ELIGIBILITY,'bool'],[domains.identity,chain,network,subject,observation,sourceKind===1]);
 const seen=[],codeHash=ethers.keccak256('0x6000');
 const exporter={...base.contract(subject),contracts:{},
   publishEligibility:{staticCall:async()=>[key,observation]},
   commitments:async k=>k===key?fact:k===identityKey?identity:ethers.ZeroHash,
   nativeRebateIdentity:async()=>nativeEpoch,
   publishRebateIdentity:{staticCall:async(...args)=>{seen.push(['publish',args]);return[identityKey,false];}}};
 const target={receiver:async()=>address(2),principalWitness:async()=>address(7),localIdentity:async()=>localKind,
   submit:{staticCall:async(...args)=>{seen.push(['submit',args]);return true;}}};
 const escrow={governance:async()=>address(8),lotCount:async()=>1n,lots:async()=>({startTime:from,endTime:until,endBlock:44n})};
 const contract=(addr,name)=>name==='GovernanceEligibilityMirror'?target:name==='GovernanceCheckpointJournal'?exporter
   :name==='GovernanceFeeRebate'?escrow:base.contract(addr);
 const source={...base.source,send:async(method,args)=>{
   if(method==='eth_getProof'&&args[0]===subject) return {accountProof:['0xc0'],storageProof:args[1].map((slot,i)=>({key:slot,proof:[i===0?'0xaa':'0xbb']})).reverse()};
   return base.source.send(method,args);
 }};
 const destination={...base.destination,send:async()=>{throw Error('historical destination not available');}};
 const config={mode:'eligibility',wallet,escrow:address(9),lot:1,blockHash:fixture.blockHash,manifest:{chainId:42161,contracts:{
   eligibilityMirror:{name:'GovernanceEligibilityMirror',address:address(1),codeHash},coordinator:{address:address(8)}}}};
 return {config,dependencies:{source,destination,contract},seen};
}

test('a source-native funded member produces a finalized negative identity even without destination archive',async()=>{
 const f=await rebateFixture({sourceKind:2}),result=await collect(f.config,f.dependencies);
 assert.equal(result.jobs[0].command,'multichain/eligibility');
 assert.deepEqual(result.jobs[0].args[2],{kind:2,storageProof:['0xbb']});
 assert.deepEqual(result.jobs[0].args[1].storageProof,['0xaa']);
 assert.equal(f.seen.length,1);
});
test('eligible source and destination identities require their own proofs; the exact escrow lot supplies the local block',async()=>{
 const f=await rebateFixture({sourceKind:1,localKind:1});
 const result=await collect(f.config,f.dependencies);
 assert.equal(result.jobs[0].args[2].kind,1);
 const missing=await rebateFixture({sourceKind:1});
 await assert.rejects(collect(missing.config,missing.dependencies),/historical destination/);
});
test('a local historical contract can resolve before the source identity publication, including an ordinary nonmember',async()=>{
 for(const [member,localKind] of [[true,2],[false,0]]){
   const f=await rebateFixture({member,localKind});
   const result=await collect(f.config,f.dependencies);
   assert.deepEqual(result.jobs[0].args[2],{kind:0,storageProof:[]});
 }
});
test('a source contract-seat period prepares its public historical identity publication first',async()=>{
 const f=await rebateFixture({nativeEpoch:true});
 const result=await collect(f.config,f.dependencies);
 assert.equal(result.chainId,8453);
 assert.equal(result.jobs[0].command,'checkpoint/rebate-identity');
 assert.deepEqual(result.jobs[0].args.slice(3),['0x','0x',[]]);
 assert.equal(f.seen[0][0],'publish');
});
test('historical source cutoff uses the last of multiple blocks at the same timestamp and its first later child',async()=>{
 const f=setup(),raw=await f.dependencies.source.send('eth_getBlockByHash',[fixture.blockHash,false]);
 const blocks=[10,11,11,12].map((timestamp,number)=>({...raw,number:ethers.toQuantity(number),timestamp:ethers.toQuantity(timestamp)}));
 for(let i=0;i<blocks.length;i++){if(i)blocks[i].parentHash=blocks[i-1].hash;blocks[i].hash=ethers.keccak256(executionRlp(blocks[i]));}
 const provider={send:async(_,args)=>blocks[Number(BigInt(args[0]))]};
 const match=await boundary(provider,11n,blocks[3]);assert.equal(match.block,blocks[2]);assert.equal(match.child,blocks[3]);
 await assert.rejects(boundary(provider,11n,blocks[3],1),/Invalid historical/);
 const witness={anchored:async()=>false,anchor:{staticCall:async()=>{}}};
 const jobs=await anchorPacket(provider,witness,match.child,{},'source',42161);
 assert.equal(jobs.jobs[0].command,'identity/anchor');
});

'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const {ethers}=require('../../contract_commands'),{collect,ROOT}=require('../prepare-finality-relay.cjs');
const ethereumFixture=JSON.parse(fs.readFileSync(path.join(__dirname,'../../test/fixtures/ethereum-finality-live.json'),'utf8'));
const address=n=>ethers.getAddress('0x'+n.toString(16).padStart(40,'0'));
function setup({dispatched=false,unknown=false}={}){
 const f=ethers.decodeRlp(ethereumFixture.proof.executionHeader),q=x=>x==='0x'?'0x0':x;
 const header={parentHash:f[0],sha3Uncles:f[1],miner:f[2],stateRoot:f[3],transactionsRoot:f[4],receiptsRoot:f[5],logsBloom:f[6],difficulty:q(f[7]),number:f[8],gasLimit:f[9],gasUsed:f[10],timestamp:f[11],extraData:f[12],mixHash:f[13],nonce:f[14],baseFeePerGas:q(f[15]),withdrawalsRoot:f[16],blobGasUsed:q(f[17]),excessBlobGas:q(f[18]),parentBeaconBlockRoot:f[19],requestsHash:f[20],hash:ethereumFixture.blockHash};
 const code='0x6000',codeHash=ethers.keccak256(code),network=ethers.id('received Ethereum identity');
 const sourcePolicy={chain:8453,network:ethers.id('Base identity'),kind:1,anchor:address(20),codeHash};
 const r={source:sourcePolicy,blockHash:ethers.id('Base finalized block'),stateRoot:ethers.id('Base state'),number:123,timestamp:BigInt(header.timestamp)-1000n,observedAt:BigInt(header.timestamp)-100n,game:address(21),revoked:false};
 const commitment=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode([ROOT],[r]));
 const contracts={
 [address(1)]:{policyHash:async()=>ethers.id('policy'),observation:async()=>r,verifier:async()=>address(2),relayKey:async()=>ethers.id('relay'),dispatched:async()=>dispatched,quote:async()=>100000000000n},
 [address(2)]:{roots:async()=>address(3),storageValue:async()=>[BigInt(commitment),BigInt(header.timestamp)]},
 [address(3)]:{NETWORK:async()=>network,finalizedStateRoot:async()=>[unknown?ethers.ZeroHash:header.stateRoot,BigInt(header.timestamp)]},
 [address(4)]:{ethereumOracle:async()=>address(1)}
 };
 const source={getNetwork:async()=>({chainId:1n}),getCode:async()=>code,send:async method=>method==='eth_getBlockByHash'?header:{accountProof:['0xc0'],storageProof:[{proof:['0xc0']}]}},destination={getNetwork:async()=>({chainId:42161n}),getCode:async()=>code};
 return {config:{observation:{source:sourcePolicy,blockHash:r.blockHash},ethereumFinality:ethereumFixture,sourceManifest:{chainId:1,contracts:{rollupOracle:{name:'RollupStateOracle',address:address(1),codeHash}}},destinationManifest:{chainId:42161,contracts:{finalityStore:{name:'CanonicalFinalityStore',address:address(4),codeHash}}}},deps:{source,destination,contract:a=>contracts[ethers.getAddress(a)]},contracts};
}
test('the shared source observation is proved finalized before a caller-paid relay packet is prepared',async()=>{
 const f=setup(),result=await collect(f.config,f.deps);assert.equal(result.chainId,1);assert.equal(result.jobs[0].command,'finality/relay');assert.equal(result.jobs[0].value,'100000000000');assert.equal(result.jobs[0].args[4],'4949039107694359620');assert.equal(result.automaticDefaultFeeCapWei,'1000000000000000');
});
test('the same dispatched observation never creates a second paid relay job',async()=>{
 const f=setup({dispatched:true}),result=await collect(f.config,f.deps);assert.deepEqual(result.jobs,[]);assert.match(result.status,/manual-execution/);
});
test('a source observation without finalized Ethereum inclusion cannot be relayed',async()=>{
 const f=setup({unknown:true});await assert.rejects(collect(f.config,f.deps),/not yet included/);
});
test('the fixed destination store cannot be replaced with another Ethereum sender',async()=>{
 const f=setup();f.contracts[address(4)].ethereumOracle=async()=>address(100);await assert.rejects(collect(f.config,f.deps),/binding mismatch/);
});

'use strict';
// Boundary fixture: the execution header is real Base data; contract responses
// and account-proof acceptance are controlled seams, not a substitute for the
// Solidity MPT/finality and NetworkAdmissions integration tests.
const fs=require('node:fs'),path=require('node:path'),e=require('ethers');
const abis=require('../../abi.json');
const live=JSON.parse(fs.readFileSync(path.resolve(__dirname,'../../test/fixtures/base-anchor-live.json'),'utf8'));
const address=n=>e.getAddress('0x'+n.toString(16).padStart(40,'0'));
const hash=n=>'0x'+n.toString(16).padStart(64,'0');
function zero(p){if(p.type==='address')return e.ZeroAddress;if(p.type==='bool')return false;if(p.type.startsWith('bytes'))return p.type==='bytes'?'0x':e.ZeroHash;return 0;}
function remoteFixture(){
 const t=e.decodeRlp(live.executionHeader),q=x=>x==='0x'?'0x0':x;
 const header={parentHash:t[0],sha3Uncles:t[1],miner:t[2],stateRoot:t[3],transactionsRoot:t[4],receiptsRoot:t[5],logsBloom:t[6],difficulty:q(t[7]),number:t[8],gasLimit:t[9],gasUsed:t[10],timestamp:t[11],extraData:t[12],mixHash:t[13],nonce:t[14],baseFeePerGas:q(t[15]),withdrawalsRoot:t[16],blobGasUsed:q(t[17]),excessBlobGas:q(t[18]),parentBeaconBlockRoot:t[19],requestsHash:t[20],hash:live.blockHash};
 const code='0x60016000',codeHash=e.keccak256(code),certificate=hash(77),moduleAddress=address(1),catalogue=address(2),verifier=address(3),store=address(4),coordinator=address(5),mirror=address(6),factory=address(7),modelId=hash(31),network=live.network;
 const shape=abis.GovernanceNetworkAdmissions.find(x=>x.type==='function'&&x.name==='network').outputs[0].components;
 const configType=shape.find(x=>x.name==='config'),componentsType=shape.find(x=>x.name==='components');
 const config=Object.fromEntries(configType.components.map((p,i)=>[p.name,p.type==='address'?address(300+i):zero(p)]));
 Object.assign(config,{chainId:8453,network,sourceChainId:42161,sourceNetwork:hash(15),companySafe:address(333)});
 const components=Object.fromEntries(componentsType.components.map((p,i)=>[p.name,address(100+i)]));
 const packageCommitment=e.keccak256(e.AbiCoder.defaultAbiCoder().encode([configType,componentsType],[config,components]));
 const state={installed:true,badProof:false,badModule:false,badSourceRuntime:false,foreignFamily:false,mirrored:true,wrongRoot:false,wrongTimestamp:false,sourceCalls:0,proofCalls:0,validated:0};
 const n={config,components,coordinator,coordinatorCodeHash:codeHash,exporterCodeHash:codeHash,blockHash:live.blockHash,get installed(){return state.installed;}};
 const model={chainId:8453,modelId,factory:mirror,factoryCodeHash:codeHash,protocolId:e.encodeBytes32String('SUSHISWAP_V3')};
 const remote={...model,factory,factoryCodeHash:codeHash};
 const methods={
  [moduleAddress]:{network:async()=>n,installedNetwork:async()=>state.installed?certificate:e.ZeroHash,networkCount:async()=>state.installed?1n:0n,installedChains:async()=>8453n,verifier:async()=>verifier,finalityStore:async()=>store,mirrors:async()=>state.mirrored},
  [verifier]:{account:async s=>{state.validated++;if(state.badProof)throw Error('Mock proof boundary rejected');if(Number(s.chainId)!==8453||s.network!==network||s.blockHash!==live.blockHash||s.codeHash!==codeHash)throw Error('Wrong proof domain');return [hash(1),true];}},
  [store]:{finalizedStateRoot:async()=>[state.wrongRoot?e.ZeroHash:header.stateRoot,BigInt(header.timestamp)+(state.wrongTimestamp?1n:0n)]},
  [catalogue]:{modelCount:async()=>1n,modelIds:async()=>modelId,model:async()=>[model,true],factories:async()=>({admitted:true,retired:false,codeHash})},
  [mirror]:{familyVersion:async()=>e.id(state.foreignFamily?'OTHER':'LIQUIDHUB_NATIVE_V3_FACTORY_V1'),networkCertificate:async()=>certificate,remoteModel:async()=>remote},
  [components.eligibilityMirror]:{receiver:async()=>address(551)},
  [coordinator]:{installationBook:async()=>e.getCreateAddress({from:coordinator,nonce:2}),treasuryInstallationGuard:async()=>e.getCreateAddress({from:coordinator,nonce:3}),installationSealed:async()=>true,packageCommitment:async()=>packageCommitment},
 };
 const contract=(a)=>{const m=methods[e.getAddress(a)];if(!m)throw Error('Unconfigured contract boundary '+a);return m;};
 const home={schemaVersion:1,chainId:42161,deploymentBlock:1,confirmations:1,contracts:{GovernanceNetworkAdmissions:{address:moduleAddress,codeHash},PoolCatalogue:{address:catalogue,codeHash}},factories:[],pools:[]};
 const homeProvider={getNetwork:async()=>({chainId:42161n}),getCode:async()=>state.badModule?'0x6002':code};
 const familyInterface=new e.Interface(['function familyVersion()view returns(bytes32)']);
 const sourceProvider={getNetwork:async()=>({chainId:8453n}),getBlockNumber:async()=>Number(header.number)+30,getBlock:async n=>({hash:hash(n),number:n,timestamp:Number(header.timestamp)+30}),getCode:async()=>{state.sourceCalls++;return state.badSourceRuntime?'0x6002':code;},destroy:()=>{},send:async method=>{state.sourceCalls++;if(method==='eth_getBlockByHash')return header;if(method==='eth_getProof'){state.proofCalls++;return{codeHash,accountProof:['0xc0']};}throw Error('Unexpected RPC '+method);},call:async()=>familyInterface.encodeFunctionResult('familyVersion',[e.id('LIQUIDHUB_NATIVE_V3_FACTORY_V1')])};
 const input={home,homeProvider,sourceProvider,abis,certificate,block:100,contract};
 return{input,state,header,config,components,home,homeProvider,sourceProvider,contract,methods,address,hash,code,codeHash,certificate,moduleAddress,catalogue,coordinator,factory,mirror,packageCommitment};
}
module.exports={remoteFixture,address,hash};

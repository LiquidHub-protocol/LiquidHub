'use strict';
const fs=require('node:fs');
const {ethers}=require('../contract_commands'),abis=require('../abi.json');
const {executionRlp}=require('./prepare-ethereum-finality.cjs');
const ROOT='tuple(tuple(uint256 chain,bytes32 network,uint8 kind,address anchor,bytes32 codeHash) source,bytes32 blockHash,bytes32 stateRoot,uint64 number,uint64 timestamp,uint64 observedAt,address game,bool revoked)';
const selectors={42161:'4949039107694359620',8453:'15971525489660198786',1:'5009297550715157269'};
const rootObject=o=>({source:{chain:o.source.chain,network:o.source.network,kind:o.source.kind,anchor:o.source.anchor,codeHash:o.source.codeHash},blockHash:o.blockHash,stateRoot:o.stateRoot,number:o.number,timestamp:o.timestamp,observedAt:o.observedAt,game:o.game,revoked:o.revoked});
async function collect({observation,ethereumFinality,sourceManifest,destinationManifest,destinationSelector}, {source,destination,contract=(a,n,p)=>new ethers.Contract(a,abis[n],p)}){
 if(Number(sourceManifest.chainId)!==1||(await source.getNetwork()).chainId!==1n||(await destination.getNetwork()).chainId!==BigInt(destinationManifest.chainId))throw Error('Explicit Ethereum/source and destination manifests required');
 const from=sourceManifest.contracts?.rollupOracle,to=destinationManifest.contracts?.finalityStore;
 if(from?.name!=='RollupStateOracle'||to?.name!=='CanonicalFinalityStore'||!ethers.isHexString(from.codeHash,32)||!ethers.isHexString(to.codeHash,32))throw Error('Authenticated finality manifests required');
 const observer=contract(from.address,'RollupStateOracle',source),store=contract(to.address,'CanonicalFinalityStore',destination);
 if((await store.ethereumOracle()).toLowerCase()!==from.address.toLowerCase()||ethers.keccak256(await destination.getCode(to.address))!==to.codeHash)throw Error('Destination observer/code binding mismatch');
 const policy=await observer.policyHash(observation.source),id=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32','bytes32','bool'],[policy,observation.blockHash,Boolean(observation.revoked)]));
 const r=rootObject(await observer.observation(id));if(r.blockHash===ethers.ZeroHash)throw Error('Publish the consensus observation on Ethereum first');
 const blockHash=ethereumFinality.blockHash;
 const verifier=contract(await observer.verifier(),'FinalizedStateProofVerifier',source),ethereum=contract(await verifier.roots(),'EthereumFinalityOracle',source);
 const network=await ethereum.NETWORK(),[root,at]=await ethereum.finalizedStateRoot(1,network,blockHash);
 if(root===ethers.ZeroHash||BigInt(at)<BigInt(r.observedAt))throw Error('The observation is not yet included in independently finalized Ethereum state');
 const block=await source.send('eth_getBlockByHash',[blockHash,false]);
 if(!block||block.stateRoot.toLowerCase()!==root.toLowerCase()||ethers.keccak256(executionRlp(block)).toLowerCase()!==blockHash.toLowerCase())throw Error('Finalized Ethereum header mismatch');
 const tag=ethers.toQuantity(block.number),code=await source.getCode(from.address,tag);
 if(ethers.keccak256(code)!==from.codeHash)throw Error('Observer runtime differs from its received source');
 const slot=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32','uint256'],[id,0]));
 const raw=await source.send('eth_getProof',[from.address,[slot],tag]);
 const state={chainId:1,network,blockHash,account:from.address,codeHash:from.codeHash,accountProof:raw.accountProof},proof=raw.storageProof[0]?.proof;
 const [value]=await verifier.storageValue(state,slot,proof);
 if(ethers.toBeHex(value,32)!==ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode([ROOT],[r])))throw Error('Canonical finalized observation commitment mismatch');
 const selector=String(destinationSelector||destinationManifest.multichain?.ccipSelector||selectors[destinationManifest.chainId]||'');
 if(!/^\d{1,20}$/.test(selector)||BigInt(selector)===0n||BigInt(selector)>=2n**64n)throw Error('An explicit supported CCIP selector is required');
 const relayKey=await observer.relayKey(r,destinationManifest.chainId,selector,to.address);
 if(await observer.dispatched(relayKey))return{schema:'liquidhub.multichain.jobs.v1',chainId:1,status:'already-dispatched-use-ccip-manual-execution-if-needed',jobs:[]};
 const fee=await observer.quote(r,destinationManifest.chainId,selector,to.address);
 return{schema:'liquidhub.multichain.jobs.v1',chainId:1,status:'ready-caller-paid-relay',feeWei:String(fee),automaticDefaultFeeCapWei:'1000000000000000',
  jobs:[{command:'finality/relay',value:String(fee),args:[r,state,proof,destinationManifest.chainId,selector,to.address]}]};
}
if(require.main===module){
 const[observationFile,ethereumFile,sourceFile,destinationFile,output]=process.argv.slice(2);
 if(!output||!process.env.GOVERNANCE_SOURCE_RPC_URL||!process.env.GOVERNANCE_RPC_URL)throw Error('Usage: observation-file ethereum-finality-file source-manifest destination-manifest output-file; operator source/destination RPCs required');
 const source=new ethers.JsonRpcProvider(process.env.GOVERNANCE_SOURCE_RPC_URL,undefined,{batchMaxCount:1}),destination=new ethers.JsonRpcProvider(process.env.GOVERNANCE_RPC_URL,undefined,{batchMaxCount:1});
 const read=file=>JSON.parse(fs.readFileSync(file,'utf8'));
 collect({observation:read(observationFile),ethereumFinality:read(ethereumFile),sourceManifest:read(sourceFile),destinationManifest:read(destinationFile)},{source,destination}).then(result=>{
  fs.writeFileSync(output,JSON.stringify(result,(_,v)=>typeof v==='bigint'?String(v):v,2)+'\n',{flag:'wx',mode:0o600});
  process.stdout.write(JSON.stringify({file:output,status:result.status,feeWei:result.feeWei,jobs:result.jobs.length})+'\n');
 }).catch(error=>{process.stderr.write(String(error.shortMessage||error.message).replace(/https?:\/\/\S+/g,'[RPC]')+'\n');process.exitCode=1;}).finally(()=>{source.destroy();destination.destroy();});
}
module.exports={collect,ROOT};

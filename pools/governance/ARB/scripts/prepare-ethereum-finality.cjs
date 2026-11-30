'use strict';
const crypto=require('node:crypto');
const {ethers}=require('../contract_commands');
const zero='0x'+'00'.repeat(32);
const hash=(a,b)=>'0x'+crypto.createHash('sha256').update(Buffer.concat([Buffer.from(a.slice(2),'hex'),Buffer.from(b.slice(2),'hex')])).digest('hex');
function u64(n){const b=Buffer.alloc(32);b.writeBigUInt64LE(BigInt(n));return '0x'+b.toString('hex');}
function tree(leaves){const width=2**Math.ceil(Math.log2(leaves.length));const levels=[leaves.concat(Array(width-leaves.length).fill(zero))];while(levels.at(-1).length>1){const a=levels.at(-1),b=[];for(let i=0;i<a.length;i+=2)b.push(hash(a[i],a[i+1]));levels.push(b);}return levels;}
function branch(leaves,index){const levels=tree(leaves),out=[];for(let i=0;i<levels.length-1;i++){out.push(levels[i][index^1]);index>>=1;}return out;}
function headerRoot(h){return tree([u64(h.slot),u64(h.proposer_index??h.proposerIndex),h.parent_root??h.parentRoot,h.state_root??h.stateRoot,h.body_root??h.bodyRoot]).at(-1)[0];}
function singleDescriptor(index){const bits=BigInt(index).toString(2).slice(1);let text='';function walk(depth){if(depth===bits.length){text+='1';return;}text+='0';if(bits[depth]==='0'){walk(depth+1);text+='1';}else{text+='1';walk(depth+1);}}walk(0);text=text.padEnd(Math.ceil(text.length/8)*8,'0');return '0x'+text.match(/.{8}/g).map(s=>parseInt(s,2).toString(16).padStart(2,'0')).join('');}
function unpackSingle(leaves,index){const bits=BigInt(index).toString(2).slice(1);let cursor=0;function read(depth){if(depth===bits.length)return{root:leaves[cursor++],proof:[]};let next,sibling;if(bits[depth]==='0'){next=read(depth+1);sibling=leaves[cursor++];return{root:hash(next.root,sibling),proof:[...next.proof,sibling]};}sibling=leaves[cursor++];next=read(depth+1);return{root:hash(sibling,next.root),proof:[...next.proof,sibling]};}const result=read(0);if(cursor!==leaves.length)throw Error('Invalid SSZ single proof');return result;}
function payloadLeaves(h){const bloom=Buffer.from(h.logs_bloom.slice(2),'hex');const chunks=[];for(let i=0;i<bloom.length;i+=32)chunks.push('0x'+bloom.subarray(i,i+32).toString('hex'));const extra=Buffer.from(h.extra_data.slice(2),'hex');if(extra.length>32)throw Error('Execution extra data is too large');const padded=Buffer.alloc(32);extra.copy(padded);const fee=Buffer.alloc(32);let n=BigInt(h.base_fee_per_gas);for(let i=0;i<32;i++){fee[i]=Number(n&255n);n>>=8n;}return[h.parent_hash,ethers.zeroPadBytes(h.fee_recipient,32),h.state_root,h.receipts_root,tree(chunks).at(-1)[0],h.prev_randao,u64(h.block_number),u64(h.gas_limit),u64(h.gas_used),u64(h.timestamp),hash('0x'+padded.toString('hex'),u64(extra.length)),'0x'+fee.toString('hex'),h.block_hash,h.transactions_root,h.withdrawals_root,u64(h.blob_gas_used),u64(h.excess_blob_gas)];}
function executionRlp(h){const quantity=n=>{const x=BigInt(n);return x===0n?'0x':ethers.toBeHex(x);};const fields=[h.parentHash,h.sha3Uncles,h.miner,h.stateRoot,h.transactionsRoot,h.receiptsRoot,h.logsBloom,quantity(h.difficulty),quantity(h.number),quantity(h.gasLimit),quantity(h.gasUsed),quantity(h.timestamp),h.extraData,h.mixHash,h.nonce,quantity(h.baseFeePerGas)];for(const [key,isQuantity]of [['withdrawalsRoot',false],['blobGasUsed',true],['excessBlobGas',true],['parentBeaconBlockRoot',false],['requestsHash',false]])if(h[key]!=null)fields.push(isQuantity?quantity(h[key]):h[key]);return ethers.encodeRlp(fields);}
const beac=h=>({slot:h.slot,proposerIndex:h.proposer_index,parentRoot:h.parent_root,stateRoot:h.state_root,bodyRoot:h.body_root});
async function collect({beaconUrl,rpcUrl,fetcher=fetch}){
 const endpoint=new URL(beaconUrl);if(!['https:','http:'].includes(endpoint.protocol))throw Error('Invalid beacon API');
 async function get(route){const r=await fetcher(new URL(route,endpoint),{signal:AbortSignal.timeout(20000)});if(!r.ok)throw Error('Beacon proof API unavailable ('+r.status+')');return r.json();}
 const update=await get('/eth/v1/beacon/light_client/finality_update');if(!['electra','fulu'].includes(update.version))throw Error('Unsupported beacon schema: '+update.version);
 const d=update.data,attested=d.attested_header.beacon;
 const fork=await get('/eth/v0/beacon/proof/state/'+attested.state_root+'?format='+singleDescriptor(269));
 const proof=unpackSingle(fork.data.leaves,269);if(proof.root.toLowerCase()!==attested.state_root.toLowerCase())throw Error('SSZ proof does not match the canonical state');
 const provider=new ethers.JsonRpcProvider(rpcUrl,undefined,{batchMaxCount:1});
 try{if((await provider.getNetwork()).chainId!==1n)throw Error('Ethereum RPC required');
 const execution=await provider.send('eth_getBlockByHash',[d.finalized_header.execution.block_hash,false]);if(!execution)throw Error('Finalized execution block unavailable');
 const header=executionRlp(execution);if(ethers.keccak256(header).toLowerCase()!==d.finalized_header.execution.block_hash.toLowerCase())throw Error('Execution header mismatch');
 let timestamp=(BigInt(attested.slot)+1n)*12n+1606824023n;const expected=headerRoot(attested);let found=false;
 for(let i=0;i<8;i++,timestamp+=12n){try{const value=await provider.call({to:'0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02',data:ethers.zeroPadValue(ethers.toBeHex(timestamp),32)});if(value.toLowerCase()===expected.toLowerCase()){found=true;break;}}catch{}}
 if(!found)throw Error('Attested beacon header is not in EIP-4788 history');
 const leafIndex=BigInt(269).toString(2).slice(1);let position=0;for(let i=0;i<leafIndex.length;i++)if(leafIndex[i]==='1')position++;
 // The leaf's in-order index equals the number of left siblings on its path.
 const leaves=payloadLeaves(d.finalized_header.execution);
 const forkBlockNumber=await provider.getBlockNumber();
 const result={forkBlockNumber,schema:'liquidhub.ethereum-finality-proof.v1',blockHash:execution.hash,blockNumber:BigInt(execution.number).toString(),sourceVersion:update.version,proof:{beaconTimestamp:timestamp.toString(),attested:beac(attested),finalized:beac(d.finalized_header.beacon),forkVersion:fork.data.leaves[position],forkBranch:proof.proof,finalityBranch:d.finality_branch,executionBranch:d.finalized_header.execution_branch,executionHashBranch:branch(leaves,12),executionHeader:header}};
 result.jobPacket={schema:'liquidhub.multichain.jobs.v1',chainId:1,jobs:[{command:'finality/prove-ethereum',args:[result.proof]}]};return result;
 }finally{provider.destroy();}
}
if(require.main===module){const fs=require('node:fs');const [beaconUrl,rpcUrl,output]=process.argv.slice(2);if(!beaconUrl||!rpcUrl||!output)throw Error('Usage: beacon-proof-api ethereum-rpc output-file');collect({beaconUrl,rpcUrl}).then(x=>{fs.writeFileSync(output,JSON.stringify(x,null,2)+'\n',{flag:'wx',mode:0o600});process.stdout.write(JSON.stringify({file:output,blockNumber:x.blockNumber,blockHash:x.blockHash})+'\n');}).catch(e=>{process.stderr.write(String(e.message).replace(/https?:\/\/\S+/g,'[RPC]')+'\n');process.exitCode=1;});}
module.exports={collect,singleDescriptor,unpackSingle,headerRoot,payloadLeaves,branch,executionRlp};

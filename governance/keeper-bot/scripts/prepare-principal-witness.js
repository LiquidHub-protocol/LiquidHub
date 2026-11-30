'use strict';
// Read-only proof preparation. No signing key, DB, trusted trace or broadcast.
const fs=require('node:fs');
const {ethers,loadManifest}=require('../contract_commands');
const hex=b=>ethers.hexlify(b),n=value=>BigInt(value),quantity=value=>value===0n?'0x':ethers.toBeHex(value);
const nibble=key=>key.slice(2).split('').map(c=>parseInt(c,16));
const packed=(path,leaf)=>{const p=path.length%2?[leaf?3:1,...path]:[leaf?2:0,0,...path];return '0x'+p.map(x=>x.toString(16)).join('');};
function receiptTrie(receipts){
  if(!receipts.length||receipts.length>512)throw Error('Unsupported bounded receipt count');
  const records=receipts.map((value,i)=>({path:nibble(ethers.encodeRlp(quantity(BigInt(i)))),value}));
  function node(rows){
    if(rows.length===1)return{path:rows[0].path,value:rows[0].value,leaf:true};
    let common=0;while(rows.every(r=>common<r.path.length&&r.path[common]===rows[0].path[common]))common++;
    if(common)return{path:rows[0].path.slice(0,common),child:node(rows.map(r=>({...r,path:r.path.slice(common)})))};
    return{branches:Array.from({length:16},(_,i)=>{const child=rows.filter(r=>r.path[0]===i);return child.length?node(child.map(r=>({...r,path:r.path.slice(1)}))):null;}),value:rows.find(r=>r.path.length===0)?.value||'0x'};
  }
  function reference(child){if(!child)return '0x';const data=encoded(child);return ethers.getBytes(data).length<32?ethers.decodeRlp(data):ethers.keccak256(data);}
  function encoded(t){return ethers.encodeRlp(t.branches?[...t.branches.map(reference),t.value]:[packed(t.path,Boolean(t.leaf)),t.leaf?t.value:reference(t.child)]);}
  const root=node(records);
  function proof(index){let t=root,path=records[index]?.path;if(!path)throw Error('Receipt index unavailable');const result=[];
    while(t){result.push(encoded(t));if(t.leaf)return result;if(t.branches){t=t.branches[path[0]];path=path.slice(1);}else{path=path.slice(t.path.length);t=t.child;}}
    throw Error('Missing receipt path');
  }
  return{root:ethers.keccak256(encoded(root)),proof};
}
function encodeReceipt(r){
  const type=Number(n(r.type||'0x0'));
  if(![0,1,2,3,4,100,101,102,104,105,106,120,126].includes(type))throw Error('Unsupported receipt envelope');
  const fields=[quantity(n(r.status)),quantity(n(r.cumulativeGasUsed)),r.logsBloom,r.logs.map(l=>[l.address,l.topics,l.data])];
  if(type===126){if(r.depositNonce!==undefined&&r.depositNonce!==null)fields.push(quantity(n(r.depositNonce)));if(r.depositReceiptVersion!==undefined&&r.depositReceiptVersion!==null){if(fields.length!==5)throw Error('Missing OP deposit nonce');fields.push(quantity(n(r.depositReceiptVersion)));}}
  const body=ethers.encodeRlp(fields);
  return type?ethers.concat([ethers.toBeHex(type,1),body]):body;
}
function encodeHeader(b){
  const required=['parentHash','sha3Uncles','miner','stateRoot','transactionsRoot','receiptsRoot','logsBloom','difficulty','number','gasLimit','gasUsed','timestamp','extraData','mixHash','nonce'];
  const integer=new Set(['difficulty','number','gasLimit','gasUsed','timestamp','baseFeePerGas','blobGasUsed','excessBlobGas']);
  const fields=required.map(k=>{if(b[k]===undefined)throw Error('Incomplete canonical header');return integer.has(k)?quantity(n(b[k])):b[k];});
  let absent=false;
  for(const k of ['baseFeePerGas','withdrawalsRoot','blobGasUsed','excessBlobGas','parentBeaconBlockRoot','requestsHash']){
    if(b[k]===undefined||b[k]===null){absent=true;continue;}if(absent)throw Error('Non-contiguous header extension');fields.push(integer.has(k)?quantity(n(b[k])):b[k]);
  }
  const raw=ethers.encodeRlp(fields);if(ethers.keccak256(raw).toLowerCase()!==b.hash.toLowerCase())throw Error('Header hash mismatch');return raw;
}
async function prepare({rpc,manifest,transactionHash,vault,tokenIndex=0,maxBackfill=4096}){
  if(!Number.isSafeInteger(manifest.chainId)||manifest.chainId<1||Number(n(await rpc('eth_chainId',[])))!==manifest.chainId||![0,1].includes(tokenIndex))throw Error('Wrong chain or token');
  if(!Number.isSafeInteger(maxBackfill)||maxBackfill<0||maxBackfill>100000)throw Error('Invalid backfill limit');
  const abi=require('../abi.json'),safety=new ethers.Interface(abi.ObjectivePoolSafety),witness=new ethers.Interface(abi.LPPrincipalWitness);
  const call=async(binding,iface,method,args)=>iface.decodeFunctionResult(method,await rpc('eth_call',[{to:binding.address,data:iface.encodeFunctionData(method,args)},'latest']));
  for(const [key,iface]of [['safety',safety],['principalWitness',witness]]){
    const binding=manifest.contracts[key];if(!binding||!binding.codeHash||ethers.keccak256(await rpc('eth_getCode',[binding.address,'latest'])).toLowerCase()!==binding.codeHash.toLowerCase())throw Error('Unauthenticated witness contracts');
  }
  const source=await call(manifest.contracts.safety,safety,'sources',[vault]);
  if(!source.supported)throw Error('Unsupported source layout');
  const receipt=await rpc('eth_getTransactionReceipt',[transactionHash]);if(!receipt||n(receipt.status)!==1n||n(receipt.transactionIndex)>32n)throw Error('No supported successful withdrawal');
  const block=await rpc('eth_getBlockByHash',[receipt.blockHash,false]),parent=await rpc('eth_getBlockByHash',[block.parentHash,false]);
  const header=encodeHeader(block),parentHeader=encodeHeader(parent);
  const vi=new ethers.Interface(['event Withdraw(address indexed wallet,uint256 amount0,uint256 amount1,uint256 sharesBurned)']);
  const withdrawals=receipt.logs.filter(l=>l.address.toLowerCase()===vault.toLowerCase()).flatMap(l=>{try{const event=vi.parseLog(l);return event?[event]:[];}catch{return[];}});
  if(withdrawals.length!==1)throw Error('Choose one canonical LP withdrawal');
  let receipts;try{receipts=await rpc('eth_getBlockReceipts',[block.hash]);}catch{receipts=[];for(const tx of block.transactions){if(receipts.length>=512)throw Error('Too many receipts');receipts.push(await rpc('eth_getTransactionReceipt',[tx]));}}
  if(!Array.isArray(receipts)||receipts.length!==block.transactions.length)throw Error('Incomplete receipt set');
  receipts.sort((a,b)=>Number(n(a.transactionIndex)-n(b.transactionIndex)));
  receipts.forEach((r,i)=>{if(Number(n(r.transactionIndex))!==i||r.blockHash.toLowerCase()!==block.hash.toLowerCase()||r.transactionHash.toLowerCase()!==block.transactions[i].toLowerCase())throw Error('Mixed receipt set');});
  const raw=receipts.map(encodeReceipt),trie=receiptTrie(raw);if(trie.root.toLowerCase()!==block.receiptsRoot.toLowerCase())throw Error('Receipts root mismatch');
  const sharesSlot=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['address','uint256'],[withdrawals[0].args.wallet,3]));
  const positionSlot=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['uint256','uint256'],[0,16]));
  const share=await rpc('eth_getProof',[vault,[sharesSlot],parent.number]),position=await rpc('eth_getProof',[source.manager,[positionSlot],parent.number]);
  if(share.address.toLowerCase()!==vault.toLowerCase()||position.address.toLowerCase()!==source.manager.toLowerCase()||share.storageProof.length!==1||position.storageProof.length!==1)throw Error('Wrong storage proof subjects');
  const index=Number(n(receipt.transactionIndex)),proof={header,parentHeader,receipt:raw[index],transactionIndex:index,tokenIndex,receiptProof:trie.proof(index),vaultAccountProof:share.accountProof,sharesProof:share.storageProof[0].proof,managerAccountProof:position.accountProof,positionProof:position.storageProof[0].proof,precedingReceipts:raw.slice(0,index),precedingProofs:Array.from({length:index},(_,i)=>trie.proof(i))};
  const jobs=[];
  if(!(await call(manifest.contracts.principalWitness,witness,'anchored',[block.hash]))[0]){
    // Fresh recent anchor, then authenticated parent links, at most 64 per call.
    const tip=await rpc('eth_getBlockByNumber',['latest',false]);let child=await rpc('eth_getBlockByHash',[tip.parentHash,false]);
    const distance=n(child.number)-n(block.number);if(distance<0n||distance>BigInt(maxBackfill))throw Error('Backfill exceeds the explicit read budget');
    jobs.push({command:'incident/anchor',args:[encodeHeader(child)]});
    while(n(child.number)>n(block.number)){
      const childRaw=encodeHeader(child),ancestors=[];
      while(ancestors.length<64&&n(child.number)>n(block.number)){child=await rpc('eth_getBlockByHash',[child.parentHash,false]);ancestors.push(encodeHeader(child));}
      jobs.push({command:'incident/anchor-ancestors',args:[childRaw,ancestors]});
    }
    if(child.hash.toLowerCase()!==block.hash.toLowerCase())throw Error('Incident is not an ancestor of the anchor');
  }
  jobs.push({command:'incident/principal',args:[vault,proof]});
  return{schema:'liquidhub.lp-principal-witness.v1',chainId:manifest.chainId,transactionHash,vault,proof,jobs,notice:'Calldata preparation only. Submit the recent native header anchor within its 256-block window, or prepare again. Arbitrum uses ArbSys; other received EVM networks use BLOCKHASH. Backfill and proof jobs are retryable after the anchor. The contract remains the authority on acceptance.'};
}
async function main(argv=process.argv.slice(2)){
  const o={};for(let i=0;i<argv.length;i+=2){if(!['--manifest','--transaction','--vault','--token-index','--output','--max-backfill'].includes(argv[i])||!argv[i+1])throw Error('Invalid options');o[argv[i].slice(2)]=argv[i+1];}
  if(!o.output||!ethers.isHexString(o.transaction,32)||!ethers.isAddress(o.vault)||!process.env.GOVERNANCE_RPC_URL)throw Error('Manifest, transaction, vault, output and operator RPC required');
  const provider=new ethers.JsonRpcProvider(process.env.GOVERNANCE_RPC_URL);try{
    const manifest=JSON.parse(fs.readFileSync(o.manifest||process.env.GOVERNANCE_MANIFEST,'utf8'));
    const result=await prepare({rpc:(m,p)=>provider.send(m,p),manifest,transactionHash:o.transaction,vault:o.vault,tokenIndex:Number(o['token-index']||0),maxBackfill:Number(o['max-backfill']||4096)});
    fs.writeFileSync(o.output,JSON.stringify(result,null,2)+'\n',{flag:'wx'});
  }finally{provider.destroy();}
}
if(require.main===module)main().catch(()=>{process.stderr.write('LP principal proof preparation failed. Check the public source, RPC proof capability, receipt and read budget. No transaction was sent; credentials are not logged.\n');process.exitCode=1;});
module.exports={receiptTrie,encodeReceipt,encodeHeader,prepare};

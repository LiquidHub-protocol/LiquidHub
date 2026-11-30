'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),os=require('node:os'),path=require('node:path');
const {ethers,preparedWitnessArgs,buildCommand}=require('../contract_commands');
const {receiptTrie,encodeReceipt,encodeHeader,prepare}=require('./prepare-principal-witness');
const nativeFixture=path.join(__dirname,'../test/fixtures/principal-witness.json');
const fixture=require(fs.existsSync(nativeFixture)?nativeFixture:path.join(__dirname,'../test-fixtures/principal-witness.json')),abis=require('../abi.json');
const hash=n=>'0x'+n.toString(16).padStart(64,'0'),address=n=>'0x'+n.toString(16).padStart(40,'0');
function block(raw){const a=ethers.decodeRlp(raw),keys=['parentHash','sha3Uncles','miner','stateRoot','transactionsRoot','receiptsRoot','logsBloom','difficulty','number','gasLimit','gasUsed','timestamp','extraData','mixHash','nonce'];const value=Object.fromEntries(keys.map((k,i)=>[k,a[i]==='0x'&&['difficulty','number','gasLimit','gasUsed','timestamp'].includes(k)?'0x0':a[i]]));return {...value,hash:ethers.keccak256(raw)};}
function receipt(raw,index,blockHash){const typed=parseInt(raw.slice(2,4),16)<128;const body=ethers.decodeRlp(typed?'0x'+raw.slice(4):raw);return {status:body[0],cumulativeGasUsed:body[1],logsBloom:body[2],logs:body[3].map(l=>({address:l[0],topics:l[1],data:l[2]})),type:typed?'0x'+raw.slice(2,4):'0x0',transactionIndex:ethers.toBeHex(index),blockHash,transactionHash:hash(index+100)};}
function setup(){const p=fixture.valid[0],b=block(p.header),parent=block(p.parentHeader);const raw=[...p.precedingReceipts,p.receipt];b.transactions=raw.map((_,i)=>hash(i+100));const receipts=raw.map((r,i)=>receipt(r,i,b.hash));const si=new ethers.Interface(abis.ObjectivePoolSafety),wi=new ethers.Interface(abis.LPPrincipalWitness);const runtime='0x6000',manifest={chainId:42161,contracts:{safety:{address:address(50),codeHash:ethers.keccak256(runtime)},principalWitness:{address:address(51),codeHash:ethers.keccak256(runtime)}}};let anchored=true;let mutation=false;
 const rpc=async(method,args)=>{
  if(method==='eth_chainId')return '0xa4b1';if(method==='eth_getCode')return runtime;
  if(method==='eth_call'){
   if(args[0].to===address(51))return wi.encodeFunctionResult('anchored',[anchored]);
   const outputs=si.getFunction('sources').outputs.map(o=>o.name==='manager'?fixture.binding.manager:o.name==='supported'?true:o.type==='address'?address(0):o.type==='bytes32'?hash(0):0);return si.encodeFunctionResult('sources',outputs);
  }
  if(method==='eth_getTransactionReceipt')return receipts.at(-1);
  if(method==='eth_getBlockByHash')return args[0]===b.hash?b:parent;
  if(method==='eth_getBlockByNumber')return {number:'0x65',parentHash:b.hash};
  if(method==='eth_getBlockReceipts')return mutation?receipts.slice(1):receipts;
  if(method==='eth_getProof')return args[0]===fixture.binding.vault?{address:fixture.binding.vault,accountProof:p.vaultAccountProof,storageProof:[{proof:p.sharesProof}]}:{address:fixture.binding.manager,accountProof:p.managerAccountProof,storageProof:[{proof:p.positionProof}]};
  throw Error('Unexpected RPC method '+method);
 };return {rpc,manifest,transactionHash:receipts.at(-1).transactionHash,vault:fixture.binding.vault,setUnanchored:()=>{anchored=false;},setMissingReceipt:()=>{mutation=true;}};
}
test('Node receipt trie exactly matches independent Python/HexaryTrie roots and proof nodes',()=>{
 for(const p of [...fixture.valid,...fixture.invalid].filter(p=>p.name!=='forged receipt bytes'&&p.name!=='wrong transaction index'&&p.name!=='missing receipt prefix')){
  const raw=[...p.precedingReceipts,p.receipt],trie=receiptTrie(raw);assert.equal(trie.root,ethers.decodeRlp(p.header)[5],p.name);assert.deepEqual(trie.proof(raw.length-1),p.receiptProof,p.name);
 }
 const p=fixture.valid[0];assert.equal(encodeHeader(block(p.header)),p.header);for(const [i,r]of [...p.precedingReceipts,p.receipt].entries())assert.equal(encodeReceipt(receipt(r,i,hash(1))),r);
});
test('read-only preparation reproduces the cryptographic contract fixture including Nitro prefix',async()=>{
 const f=setup(),result=await prepare(f);assert.deepEqual(result.proof,Object.fromEntries(Object.entries(fixture.valid[0]).filter(([key])=>key!=='name')));assert.equal(result.jobs.length,1);assert.equal(result.jobs[0].command,'incident/principal');
 f.setUnanchored();const pending=await prepare(f);assert.equal(pending.jobs[0].command,'incident/anchor');assert.equal(pending.jobs.at(-1).command,'incident/principal');
 f.setMissingReceipt();await assert.rejects(prepare(f),/Incomplete receipt/);
});
test('prepared jobs only select typed witness actions, never arbitrary destinations or governance votes',()=>{
 const dir=fs.mkdtempSync(path.join(os.tmpdir(),'lp-witness-command-'));try{
  const filename=path.join(dir,'proof.json'),proof=fixture.valid[0],file={schema:'liquidhub.lp-principal-witness.v1',chainId:42161,jobs:[{command:'incident/anchor',args:[proof.header]}]};fs.writeFileSync(filename,JSON.stringify(file));
  const args=preparedWitnessArgs(filename,0,'incident/anchor');assert.deepEqual(args,[proof.header]);assert.equal(buildCommand('incident/anchor',args,{contracts:{principalWitness:{name:'LPPrincipalWitness',address:address(51)}}},abis).method,'anchor');
  assert.throws(()=>preparedWitnessArgs(filename,0,'vote'));assert.throws(()=>preparedWitnessArgs(filename,1,'incident/principal'));assert.throws(()=>preparedWitnessArgs(filename,-1,'incident/anchor'));
 }finally{fs.rmSync(dir,{recursive:true,force:true});}
});
test('OP deposit nonce and receipt version are committed to the actual receipt root',()=>{
 const opFile=path.join(__dirname,'../test/fixtures/principal-witness-op.json');
 const op=require(fs.existsSync(opFile)?opFile:path.join(__dirname,'../test-fixtures/principal-witness-op.json'));
 for(const p of op.valid){const r=receipt(p.precedingReceipts[0],0,hash(1));const fields=ethers.decodeRlp('0x'+p.precedingReceipts[0].slice(4));r.depositNonce=fields[4];if(fields[5])r.depositReceiptVersion=fields[5];assert.equal(encodeReceipt(r),p.precedingReceipts[0]);const trie=receiptTrie([encodeReceipt(r),p.receipt]);assert.equal(trie.root,ethers.decodeRlp(p.header)[5]);assert.deepEqual(trie.proof(1),p.receiptProof);}
 const bad=receipt(op.valid[0].precedingReceipts[0],0,hash(1));bad.depositReceiptVersion='0x1';assert.throws(()=>encodeReceipt(bad),/Missing OP deposit nonce/);
});

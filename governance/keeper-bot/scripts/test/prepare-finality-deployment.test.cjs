'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const{ethers}=require('../../contract_commands');const{prepare,FACTORY}=require('../prepare-finality-deployment.cjs');
test('future Ethereum observer is fixed before the first Arbitrum seal without spending gas or depending on a wallet nonce',()=>{
 const oracle={abi:[{type:'constructor',inputs:[]}],bytecode:{object:'0x60006000'}},observer={abi:[{type:'constructor',inputs:[{name:'oracle',type:'address'},{name:'router',type:'address'}]}],bytecode:{object:'0x60016000'}},router='0x'+'1'.repeat(40);
 const p=prepare({oracle,observer,router});assert.deepEqual(prepare({oracle,observer,router}),p);assert.equal(p.networkBroadcast,false);assert.equal(p.jobs.length,2);
 for(const j of p.jobs){assert.equal(j.address,ethers.getCreate2Address(FACTORY,j.salt,ethers.keccak256(j.initCode)));assert.equal(j.transaction.chainId,1);assert.equal(j.transaction.data,ethers.concat([j.salt,j.initCode]));}
 assert.equal(p.stateVerifier,ethers.getCreateAddress({from:p.ethereumStateOracle,nonce:1}));
 assert.notEqual(prepare({oracle,observer,router:'0x'+'2'.repeat(40)}).ethereumStateOracle,p.ethereumStateOracle);
 assert.throws(()=>prepare({oracle,observer,router:ethers.ZeroAddress}));
});

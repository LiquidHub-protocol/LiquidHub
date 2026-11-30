// SPDX-License-Identifier: MIT
'use strict';
const test=require('node:test');const assert=require('node:assert/strict');
const {ethers}=require('../contract_commands');
const {initialState,discoverAccounts,authenticatedEscrow,maintainRebates,EXPOSURE_EVENT,ESCROW_ABI}=require('./rebate-settlement');
const A=n=>ethers.getAddress('0x'+n.toString(16).padStart(40,'0'));
const iface=new ethers.Interface(ESCROW_ABI);
function fixture(){
 const vault=A(1),wallet=A(2),rebate=A(3),gov=A(4),journal=A(5),registryAddress=A(6),manager=A(7),treasury=A(8);
 const manifest={chainId:42161,confirmations:12,deploymentBlock:80,contracts:{governance:{address:gov},exposure:{address:journal}}};
 const state={sends:[],calls:0,processed:2n,historyKnown:true,branch:0,latest:100,cursors:new Map(),logs:[],requests:[]};
 const hash=n=>ethers.id(`block-${n}-${state.branch}`);
 const log=(v,w,n=85)=>{const data=EXPOSURE_EVENT.encodeEventLog(EXPOSURE_EVENT.getEvent('ExposureRecorded'),[v,w,100,500e8,1]);return{...data,address:journal,blockNumber:n,blockHash:hash(n),removed:false};};
 state.logs=[log(vault,wallet)];
 const source={feeRebate:async()=>rebate,rangeManager:async()=>manager,treasuryAddress:async()=>treasury};
 const escrow={pool:async()=>vault,governance:async()=>gov,feeCollector:async()=>manager,treasury:async()=>treasury,nextLot:async w=>state.cursors.get(`${rebate}:${w}`)||1n,lotCount:async()=>2n};
 const registry={isRegistered:async()=>true};
 const sources=new Map([[vault,source]]),escrows=new Map([[rebate,escrow]]);
 const contract=(address)=>{if(sources.has(address))return sources.get(address);if(escrows.has(address))return escrows.get(address);if(address===registryAddress)return registry;throw Error('Unexpected contract');};
 const provider={getBlock:async n=>{n=n==='latest'?state.latest:Number(n);return{number:n,timestamp:10000,hash:hash(n)};},getLogs:async args=>{state.requests.push(args);return state.logs.filter(x=>x.blockNumber>=args.fromBlock&&x.blockNumber<=args.toBlock);},getCode:async()=> '0x6000',call:async tx=>{state.calls++;const parsed=iface.parseTransaction(tx);assert.equal(parsed.name,'settle');assert.equal(parsed.args[1],32n);return iface.encodeFunctionResult('settle',[state.historyKnown?state.processed:0]);}};
 const sender={execute:async(label,prepare)=>{assert.equal(label,'rebate:settle');const tx=await prepare();if(!tx)return{skipped:'No useful transition after signer lock'};const parsed=iface.parseTransaction(tx);assert.equal(parsed.name,'settle');state.cursors.set(`${tx.to}:${parsed.args[0]}`,3n);state.sends.push(tx);return{transactionHash:ethers.id('sent'+state.sends.length)};}};
 const options={manifest,provider,governance:{registry:async()=>registryAddress},sender,contract,send:true};
 return {vault,wallet,rebate,gov,journal,registryAddress,manager,treasury,manifest,state,provider,sender,registry,source,escrow,sources,escrows,contract,log,options,hash};
}
test('confirmed event pages discover historical holders plus burned shares, never unconfirmed accounts',async()=>{
 const f=fixture();f.state.logs.push(f.log(f.vault,A(99),95));
 const r=await maintainRebates(f.options);assert.equal(r.observedBlock,88);assert.equal(r.state.nextBlock,89);
 assert.deepEqual(new Set(r.state.accounts.map(x=>x.wallet.toLowerCase())),new Set([f.wallet.toLowerCase(),A(0xdead).toLowerCase()]));
 assert.equal(f.state.sends.length,2);assert.ok(f.state.sends.every(x=>x.to===f.rebate));
});
test('a repeated cycle sends nothing once the authentic on-chain settlement cursor is complete',async()=>{
 const f=fixture();const one=await maintainRebates(f.options);assert.equal(f.state.sends.length,2);
 const two=await maintainRebates({...f.options,state:one.state});assert.equal(f.state.sends.length,2);assert.deepEqual(two.results,[]);
});
for(const profile of ['EXPOSED','DN','STABLE'])test(`a new ${profile} factory source is discovered after the cached cursor, without a manifest pool list`,async()=>{
 const f=fixture();const first=await maintainRebates(f.options);
 assert.equal(first.state.nextBlock,89);assert.equal(f.state.sends.length,2);
 const vault=A(101),rebate=A(103);
 f.sources.set(vault,{...f.source,feeRebate:async()=>rebate});
 f.escrows.set(rebate,{...f.escrow,pool:async()=>vault,nextLot:async w=>f.state.cursors.get(`${rebate}:${w}`)||1n});
 f.registry.isRegistered=async source=>source===f.vault||source===vault;
 f.state.latest=110;
 f.state.logs.push(f.log(vault,f.wallet,91),f.log(vault,A(999),105));
 const next=await maintainRebates({...f.options,state:first.state});
 assert.equal(next.state.nextBlock,99);
 assert.ok(next.state.accounts.some(item=>item.vault===vault&&item.wallet===f.wallet));
 assert.ok(!next.state.accounts.some(item=>item.wallet===A(999)));
 assert.deepEqual(f.state.sends.slice(2).map(tx=>tx.to),[rebate,rebate]);
 assert.ok(f.state.sends.slice(2).every(tx=>iface.parseTransaction(tx).name==='settle'));
 const repeated=await maintainRebates({...f.options,state:next.state});
 assert.equal(f.state.sends.length,4);assert.deepEqual(repeated.results,[]);
 assert.equal(f.manifest.pools,undefined);
});
test('unknown history/no-op never creates a transaction or consumes a reward',async()=>{
 const f=fixture();f.state.historyKnown=false;const r=await maintainRebates(f.options);assert.equal(f.state.sends.length,0);assert.equal(r.results.length,0);
 assert.ok(f.state.calls>0); // settle static-call returns0 and leaves its real cursor intact
});
test('the remote runner discovers the exact pending proof request and settles it after receipt',async()=>{
 const f=fixture();f.state.historyKnown=false;
 f.manifest.contracts.coordinator=f.manifest.contracts.governance;
 const coordinator=f.manifest.contracts.coordinator.address;
 delete f.manifest.contracts.governance;
 Object.assign(f.escrow,{lots:async()=>({endBlock:86n}),sharesAt:async wallet=>wallet===f.wallet?100n:0n,effectiveRate:async()=>[false,1000n]});
 const first=await maintainRebates({...f.options,governanceAddress:coordinator});
 assert.deepEqual(first.results.map(row=>row.proofRequest),[{mode:'eligibility',escrow:f.rebate,lot:'1',wallet:f.wallet}]);
 assert.equal(f.state.sends.length,0);
 f.state.historyKnown=true;
 const second=await maintainRebates({...f.options,state:first.state,governanceAddress:coordinator});
 assert.ok(second.results.every(row=>row.transactionHash));
 assert.equal(f.state.sends.length,2);
});
test('two-transaction cap and round-robin cursor prevent a large holder set starving its tail',async()=>{
 const f=fixture();f.state.logs=Array.from({length:20},(_,i)=>f.log(f.vault,A(100+i)));
 const first=await maintainRebates(f.options);assert.equal(f.state.sends.length,2);
 const next=await maintainRebates({...f.options,state:first.state});assert.equal(f.state.sends.length,4);
 const wallets=f.state.sends.map(tx=>iface.parseTransaction(tx).args[0]);assert.equal(new Set(wallets).size,4);
 assert.equal(first.state.cursor,2);assert.equal(next.state.cursor,4);
});
test('a source with an unexpected escrow/collector cannot receive a prepared transaction',async()=>{
 const f=fixture();f.escrow.feeCollector=async()=>A(999);const r=await maintainRebates(f.options);
 assert.equal(f.state.sends.length,0);assert.equal(r.results.length,2);assert.ok(r.results.every(x=>x.skipped));
});
test('a reorg discards the projection and rediscovers canonical logs instead of trusting cached wallets',async()=>{
 const f=fixture();const block=await f.provider.getBlock(88);const one=await discoverAccounts({...f.options,block});
 f.state.branch++;f.state.logs=[f.log(f.vault,A(200))];const next=await discoverAccounts({...f.options,state:one,block:await f.provider.getBlock(88)});
 assert.ok(next.accounts.some(x=>x.wallet===A(200)));assert.ok(!next.accounts.some(x=>x.wallet===f.wallet));
});
test('log address/range/removal and oversized pages fail closed without a signing action',async()=>{
 for(const mutate of [logs=>{logs[0].removed=true;},logs=>{logs[0].address=A(999);},logs=>{logs[0].blockNumber=100;}]){
  const f=fixture();mutate(f.state.logs);f.provider.getLogs=async()=>f.state.logs;
  await assert.rejects(maintainRebates(f.options));assert.equal(f.state.sends.length,0);
 }
 const f=fixture();f.provider.getLogs=async()=>Array(4097).fill(f.state.logs[0]);await assert.rejects(maintainRebates(f.options),/too large/);assert.equal(f.state.sends.length,0);
});
test('signer revalidation prevents sending when another keeper settled after the first simulation',async()=>{
 const f=fixture();f.sender.execute=async(_label,prepare)=>{f.state.historyKnown=false;const tx=await prepare();assert.equal(tx,null);return{skipped:'No useful transition after signer lock'};};
 const r=await maintainRebates(f.options);assert.equal(f.state.sends.length,0);assert.ok(r.results.every(x=>x.skipped));
});
test('an uncertain signer journal stops the settlement cycle and cannot allocate another nonce',async()=>{
 const f=fixture();let calls=0;f.sender.execute=async()=>{calls++;const e=Error('unknown');e.code='GOVERNANCE_TRANSACTION_UNCERTAIN';throw e;};
 await assert.rejects(maintainRebates(f.options),{code:'GOVERNANCE_TRANSACTION_UNCERTAIN'});assert.equal(calls,1);
});
test('simulation and bounded catchup never claim, vote or broadcast',async()=>{
 const f=fixture();const r=await maintainRebates({...f.options,send:false,logBlocks:1,logPages:4});
 assert.equal(r.state.nextBlock,84);assert.equal(f.state.sends.length,0);assert.equal(f.state.requests.length,4);
 const next=await maintainRebates({...f.options,state:r.state,send:false,logBlocks:1,logPages:4});
 assert.equal(next.results.length,2);assert.ok(next.results.every(x=>x.simulated));assert.equal(f.state.sends.length,0);
});
test('there is no account-controlled recipient or bounty interface and limits cannot be expanded',async()=>{
 const f=fixture();await assert.rejects(maintainRebates({...f.options,maxSettlements:3}),/cap/);
 assert.equal(iface.hasFunction('claimFor'),false);assert.equal(iface.hasFunction('payGovernanceBounty'),false);
 assert.throws(()=>initialState({...f.manifest,deploymentBlock:undefined}),/deploymentBlock/);
 await assert.rejects(authenticatedEscrow({...f.options,vault:f.vault,registry:{isRegistered:async()=>false},at:{blockTag:88}}),/not registered/);
});

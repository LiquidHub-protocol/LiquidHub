'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),vm=require('node:vm');
const {ethers}=require('ethers');const {prepareFeeConversion}=require('../src/revenue-maintenance');
function fixture({unpaid=true,amount=100n,gas=100n,failFirst=false,reward=true}={}){
 const text=fs.readFileSync(path.join(__dirname,'../src/keeper.js'),'utf8');
 const source=text.slice(text.indexOf('async function processTreasury('),text.indexOf('// ===== One polling pass'));
 const submitted=[],estimates=[],previews=[];let verified=0;const address='0x'+'1'.repeat(40);
 class Treasury{
  async usdc(){return address;}
  async previewSourceFeeConversion(source,token){previews.push(token);if(failFirst&&token==='tokenA')throw Error('Stale oracle');return[amount,50_000_000n,0n];}
  convertSourceFeeChunk={populateTransaction:async(source,token,quantity)=>({to:address,data:token,quantity})};
  async lastConversionBountyAt(){return 0n;}async conversionBountyCooldown(){return 21600n;}async conversionBountyMinRatio(){return 100n;}
  async sourceBountyReserve(){return 500000n;}
 }
 const provider={call:async()=> '0x',estimateGas:async request=>{estimates.push(request);return gas;},getBlock:async()=>({timestamp:86400})};
 class RpcPool{async verifyChains(){verified++;}async execute(fn){return fn(provider);}async sendSigned(_,fn){const tx=await fn(provider);submitted.push(tx.request);return{status:1,logs:[]};}}
 const run=vm.runInNewContext(source+';processTreasury;',{
  ethers:{...ethers,Contract:Treasury,Wallet:class{address='keeper';}},RpcPool,TREASURY_ABI:[],prepareFeeConversion,prepareNativeWrap:async()=>null,
  authenticateTreasuryUsdc:require('../src/keeper').authenticateTreasuryUsdc,
  discoverTreasuryConversions:async()=>({conversions:[],nextOffset:0}),sourceDiscoveryOffsets:new WeakMap(),
  readConversionBounty:async()=>({enabled:reward,amount:500000n,cap:2_000_000n}),decodeConversionBounty:()=>0n,safeErrorMessage:e=>e.message,console:{log(){}}
 });
 return{run:()=>run({address,usdc:address,tokens:['tokenA','tokenB']},{privateKey:'unused',enableUnpaidFeeConversions:unpaid,conversionMaxGas:300000n}),submitted,previews,estimates,verified:()=>verified};
}
test('public Treasury cycle authenticates chain/token and converts only installed source/token tranches',async()=>{const f=fixture();const result=await f.run();assert.equal(f.verified(),1);assert.equal(result.localSettlement,true);assert.deepEqual(f.submitted.map(t=>t.data),['tokenA','tokenB']);for(const r of f.estimates)assert.equal(r.from,'keeper');for(const r of f.submitted)assert.equal(r.gasLimit,300000n);});
test('unavailable or over-budget routes never broadcast',async()=>{for(const options of [{amount:0n},{gas:300001n}]){const f=fixture(options);await f.run();assert.equal(f.submitted.length,0);}});
test('a stale route does not block another token',async()=>{const f=fixture({failFirst:true});await f.run();assert.deepEqual(f.submitted.map(r=>r.data),['tokenB']);});
test('paid-only mode skips inactive rewards, voluntary conversion remains possible',async()=>{const paid=fixture({unpaid:false,reward:false});await paid.run();assert.equal(paid.submitted.length,0);const f=fixture({unpaid:true,reward:false});await f.run();assert.equal(f.submitted.length,2);});
test('bounded quote exposes proportional output when reducing a tranche',async()=>{let calls=0;const c={previewFeeConversion:async()=>[100n,80n,0n],convertFeeChunk:{populateTransaction:async(_,amount)=>({amount})}};const result=await prepareFeeConversion(c,{estimateGas:async()=>{if(!calls++)throw Error('too large');return 100n;}},'keeper',{token:'fee'});assert.equal(result.amount,50n);assert.equal(result.minOut,40n);});
test('keeper contains no revenue transport calls or cross-chain fee budget',()=>{const s=fs.readFileSync(path.join(__dirname,'../src/keeper.js'),'utf8');assert.doesNotMatch(s,/bridgeRevenue|forwardRevenue|estimateBridgeFee|STARGATE|BRIDGE_ENABLED/);});

test('the keeper estimates and sends the same bounded calldata for late route failover', async () => {
 const {MAX_CONVERSION_GAS} = require('../src/revenue-maintenance');
 assert.equal(MAX_CONVERSION_GAS, 1_600_000n);
 const treasury = {
   previewSourceFeeConversion: async () => [100n, 50_000_000n, 0n],
   convertSourceFeeChunk: {populateTransaction: async (source, token, amount) => ({source, token, amount})},
 };
 for (const estimate of [1_248_597n, 1_254_809n, MAX_CONVERSION_GAS]) {
   const provider = {estimateGas: async request => {
     assert.equal(request.from, 'keeper');
     assert.equal(request.source, 'source');
     assert.equal(request.gasLimit, MAX_CONVERSION_GAS);
     return estimate;
   }};
   const selected = await prepareFeeConversion(treasury, provider, 'keeper', {token: 'fee', source: 'source'});
   assert.equal(selected.amount, 100n);
   assert.equal(selected.request.gasLimit, MAX_CONVERSION_GAS);
   assert.equal(selected.minOut, 50_000_000n);
 }
 await assert.rejects(prepareFeeConversion(treasury, {estimateGas: async () => MAX_CONVERSION_GAS + 1n},
   'keeper', {token: 'fee', source: 'source'}), /gas budget/);
});

test('native wrap uses the live policy, preserves its errors, and supports an older sealed Treasury',async()=>{
 const {conversionFeed}=require('../src/revenue-maintenance');
 const t={conversionFallback:async()=> 'policy',effectiveConversionFeed:async()=> 'backup',swapFeeds:async()=> 'primary'};
 assert.equal(await conversionFeed(t,'token'),'backup');
 t.effectiveConversionFeed=async()=>{throw Error('Unavailable');};
 await assert.rejects(conversionFeed(t,'token'),/Unavailable/);
 t.conversionFallback=async()=>{throw Object.assign(Error('Unknown selector'),{code:'CALL_EXCEPTION',data:'0x'});};
 assert.equal(await conversionFeed(t,'token'),'primary');
 t.conversionFallback=async()=>{throw Error('RPC unavailable');};
 await assert.rejects(conversionFeed(t,'token'),/RPC unavailable/);
});

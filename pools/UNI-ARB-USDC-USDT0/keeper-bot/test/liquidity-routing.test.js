'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),{ethers}=require('ethers');
const {buildResidualQuote,validatePayload,AUGUSTUS_ABI,isLiquidityRouteError}=require('../src/utils/liquidity-routing');
const address = n => ethers.getAddress('0x'+BigInt(n).toString(16).padStart(40,'0'));
const receiver=address(1), moduleAddress=address(2), input=address(3), output=address(4), augustus=address(5), executor=address(6);
const route={curve:ethers.ZeroAddress,fluid:ethers.ZeroAddress,augustus,executor,alternativeFee:3000,minVeloraTvlUsd:500000n,fluidToken0:ethers.ZeroAddress,maxExternalSwapUsd:0n,maxExternalTvlBps:0n,hedgeAlternativeFee:0n,executor2:ethers.ZeroAddress,executor3:ethers.ZeroAddress,executor4:ethers.ZeroAddress,hedgeBridgeToken:ethers.ZeroAddress,hedgeBridgeFee0:0n,hedgeBridgeFee1:0n};
const amount=9000n*10n**6n, minimum=amount*99n/100n;
const iface=new ethers.Interface(AUGUSTUS_ABI);
function transaction(overrides={}) {
 const q={srcToken:input,destToken:output,fromAmount:amount,toAmount:minimum-1n,quotedAmount:amount,metadata:ethers.ZeroHash,beneficiary:receiver,...overrides};
 return {to:augustus,value:'0',data:iface.encodeFunctionData('swapExactAmountIn',[executor,q,123,'0x','0x1234'])};
}
const quote={network:42161,srcToken:input,destToken:output,srcAmount:String(amount),destAmount:String(amount)};
const parameters={route,chainId:42161,input,output,decimalsIn:6,decimalsOut:6,amount,minimum,receiver,slippageBps:100,nowSeconds:10000};

test('quote minimum is raised to oracle floor, without permitting a partner transfer',()=>{
 const d=iface.decodeFunctionData('swapExactAmountIn',validatePayload(transaction(),route,input,output,amount,minimum,receiver));
 assert.equal(d.swapData.toAmount,minimum);assert.equal(d.partnerAndFee,0n);
});
for(const [label,change] of [['recipient',{beneficiary:address(99)}],['input token',{srcToken:output}],['output token',{destToken:input}],['amount',{fromAmount:amount+1n}],['quoted value',{quotedAmount:minimum-2n}]]) {
 test(`reject API payload with wrong ${label}`,()=>assert.throws(()=>validatePayload(transaction(change),route,input,output,amount,minimum,receiver)));
}
test('wrong target, native transfer and wrong selector are rejected',()=>{
 for(const change of [{to:address(99)},{value:'1'},{data:'0x12345678'}])assert.throws(()=>validatePayload({...transaction(),...change},route,input,output,amount,minimum,receiver));
});
test('only a liquidity refusal activates residual quote fallback',()=>{
 assert.equal(isLiquidityRouteError({info:{error:{data:ethers.id('LiquidityPostGuard()').slice(0,10)}}}),true);
 assert.equal(isLiquidityRouteError({data:'0xd964f528'}),true);
 for(const error of [{message:'HF repair needed'},{code:'SAFE_BROADCAST_AMBIGUOUS'},{message:'progressive budget exhausted'},{message:'paused'}])assert.equal(isLiquidityRouteError(error),false);
});
test('build quote binds route, amount and recipient and excludes overlapping sources',async()=>{
 let reads=0;const deps={apiUrl:'https://keeper-velora.invalid',pause:async()=>{},fetch:async(url,options)=>{
  reads++;
  if(reads===1){const u=new URL(url);assert.equal(u.origin,'https://keeper-velora.invalid');assert.equal(u.searchParams.get('excludeDEXS'),'UniswapV3');assert.equal(u.searchParams.get('includeContractMethods'),'swapExactAmountIn');return{ok:true,json:async()=>({priceRoute:quote})};}
  const body=JSON.parse(options.body);assert.equal(body.receiver,receiver);assert.equal(body.userAddress,receiver);assert.equal(body.slippage,100);assert.equal(body.deadline,10120);return{ok:true,json:async()=>transaction()};
 }};
 const data=await buildResidualQuote({...parameters,route:{...route,fluid:address(8)}},deps);
 assert.equal(Number(BigInt(ethers.dataSlice(data,0,8))),10120);assert.equal(reads,2);
});
test('bad residual oracle price is rejected before transaction construction',async()=>{
 let calls=0;await assert.rejects(buildResidualQuote(parameters,{apiUrl:'https://keeper-velora.invalid',pause:async()=>{},fetch:async()=>{calls++;return{ok:true,json:async()=>({priceRoute:{...quote,destAmount:'1'}})};}}),/oracle floor/);assert.equal(calls,1);
});
test('API failure is bounded and cannot produce a transaction',async()=>{
 let calls=0;await assert.rejects(buildResidualQuote(parameters,{apiUrl:'https://keeper-velora.invalid',pause:async()=>{},fetch:async()=>{calls++;return{ok:false,status:503};}}),/503/);assert.equal(calls,1);
});


// Exercise the shared routing helper against the keeper's actual RPC retry API.
// A one-argument stub would miss label/options being coerced into NaN retries.
test('large direct routing cascades critical RPCs with the real keeper retry implementation',async()=>{
 const {RPCPool}=require('../src/utils/rpc');
 const {tryProgressiveLargeDirect,ROUTE_ABI}=require('../src/utils/liquidity-routing');
 const abi=new ethers.Interface(ROUTE_ABI),seen=[];
 const bigRoute={...route,maxExternalSwapUsd:2000000n,maxExternalTvlBps:5000n};
 const provider=id=>({id,getNetwork:async()=>({chainId:42161n}),getBlock:async()=>({timestamp:10000}),call:async tx=>{
  seen.push(id);
  if(id===1)throw Object.assign(new Error('RPC unavailable'),{code:'NETWORK_ERROR'});
  if(tx.data.startsWith(abi.getFunction('liquidityRoutes').selector))return abi.encodeFunctionResult('liquidityRoutes',[bigRoute]);
  if(tx.data.startsWith(abi.getFunction('pool').selector))return abi.encodeFunctionResult('pool',[address(9)]);
  assert.equal(abi.parseTransaction(tx).name,'continueProgressiveRebalanceWithRoute');return abi.encodeFunctionResult('continueProgressiveRebalanceWithRoute',[abi.parseTransaction(tx).args[0]]);
 }});
 const rpc=Object.assign(Object.create(RPCPool.prototype),{
  providers:[1,2,3].map(id=>({provider:provider(id),healthy:true,chainVerified:true,errorCount:0})),currentIndex:0,
  getProvider(){return this.providers.find(entry=>entry.healthy).provider;},
  executePublicRead:async()=>{throw Error('Critical routing must never use public RPC');},
 });
 let sent=0;
 const actor={config:{rangeManagerAddress:receiver,safeModuleAddress:moduleAddress},wallet:{address:address(20)},rpcPool:rpc,
  _sendProgressiveTransaction:async(method,args)=>{sent++;assert.equal(method,'continueProgressiveRebalanceWithRoute');assert.equal(args[0],100000n*10n**6n);return{hash:'0xlarge'};}};
 const state={plan:{zeroForOne:true,amountIn:100000n*10n**6n,currentBalance0:1000000n*10n**6n,currentBalance1:1000000n*10n**6n},
  cfg:{token0Decimals:6,token1Decimals:6,maxSlippageBps:100},priceCache:{price0:100000000n,price1:100000000n},capUsd:10000n,
  budgetUsd8:100000n*100000000n,cycleBudgetUsd8:100000n*100000000n,reverseBudgetUsd8:100000000n,initialZeroForOne:true};
 assert.equal((await tryProgressiveLargeDirect(actor,state)).hash,'0xlarge');assert.equal(sent,1);
 assert.deepEqual(seen,[1,1,2,2,2]);assert.equal(rpc.providers[0].healthy,false);
 let publicRead=0;
 rpc.executePublicRead=async()=>{publicRead++;return 7;};
 assert.equal(await rpc.executeWithRetry(()=>{throw Error('wrong tier');},'Ordinary read',{tier:'standard'}),7);
 assert.equal(publicRead,1);
 await assert.rejects(rpc.executeWithRetry(()=>7,'Invalid tier',{tier:'other'}),/Invalid keeper RPC tier/);
});

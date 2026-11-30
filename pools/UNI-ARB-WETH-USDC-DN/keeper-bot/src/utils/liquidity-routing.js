'use strict';
// Portable by design: this same file is shipped in each public keeper, with no DB, Telegram or RPC of its own.
const { ethers } = require('ethers');
const LIQUIDITY_ROUTES_TYPE='tuple(address curve,address fluid,address augustus,address executor,uint24 alternativeFee,uint64 minVeloraTvlUsd,address fluidToken0,uint32 maxExternalSwapUsd,uint16 maxExternalTvlBps,uint24 hedgeAlternativeFee,address executor2,address executor3,address executor4,address hedgeBridgeToken,uint24 hedgeBridgeFee0,uint24 hedgeBridgeFee1)';
const ROUTE_ABI=[`function liquidityRoutes() view returns (${LIQUIDITY_ROUTES_TYPE})`,
  'function protectionConfig() view returns(bool sandwichDetectionEnabled,bool mevProtectionEnabled,uint16 maxTwapDeviationTicks,uint16 maxOracleDeviationBps,uint32 maxAge0,uint32 maxAge1)',
  'function pool() view returns(address)',
  'function executeRoutedSwap(bool,uint256,uint256,uint8,bytes) returns(uint256)',
  'function continueProgressiveRebalanceWithRoute(uint256,uint256,uint8,bytes) returns(uint256)'];
const AUGUSTUS_ABI = ['function swapExactAmountIn(address executor,tuple(address srcToken,address destToken,uint256 fromAmount,uint256 toAmount,uint256 quotedAmount,bytes32 metadata,address beneficiary) swapData,uint256 partnerAndFee,bytes permit,bytes executorData)'];
const augustusInterface = new ethers.Interface(AUGUSTUS_ABI);
let nextRequestAt = 0;
const candidateCache=new Map();
// A size preference only, never a cached authorization, price or transaction.
// Keep one short-lived hint per rebalancer; periodically retry larger native/API capacity.
const residualSizeHints=new WeakMap();
const CACHED_AMMS=new Set(['fluiddex','curvev1','curvev2','curvev1factory','curvev1stableng',
  'uniswapv3','balancerv2','balancerv3','pancakeswapv3','sushiswapv3','uniswapv4','dodov2','camelotv3',
  'camelot','maverickv2','uniswapv2','sushiswap','ramses','solidlyv3']);
const pause = (ms) => new Promise(resolve => setTimeout(resolve, ms));

function veloraApiBase(dependencies) {
  const raw=dependencies.apiUrl??process.env.POOL_VELORA_API_URL;
  let url;try{url=new URL(raw);}catch{throw Error('POOL_VELORA_API_URL must be an explicit HTTPS endpoint');}
  if(url.protocol!=='https:'||url.username||url.password||url.search||url.hash||url.href.length>512)
    throw Error('Invalid POOL_VELORA_API_URL');
  return url.href.replace(/\/+$/,'');
}

async function requestJson(url, options, dependencies = {}) {
  const interval = Number(process.env.POOL_VELORA_REQUEST_INTERVAL_MS || 1500);
  if (!Number.isInteger(interval) || interval < 250 || interval > 60000) throw new Error('Invalid POOL_VELORA_REQUEST_INTERVAL_MS');
  await (dependencies.pause || pause)(Math.max(0, nextRequestAt - Date.now()));
  nextRequestAt = Date.now() + interval;
  await dependencies.beforeRequest?.();
  const response = await (dependencies.fetch || fetch)(url, { ...options, signal: AbortSignal.timeout(8000) });
  if (!response.ok) throw new Error(`Pool liquidity quote unavailable (${response.status})`);
  return response.json();
}

function boundPayload(tx, route, input, output, amount, minimum, receiver, stateProbe = false) {
  if(stateProbe&&(minimum<1n||minimum>(ethers.MaxUint256-11n)/2n))throw new Error('Invalid simulation quote bound');
  if (!tx || !ethers.isAddress(tx.to) || tx.to.toLowerCase() !== route.augustus.toLowerCase()
      || BigInt(tx.value || 0) !== 0n) throw new Error('Invalid pool swap target/value');
  const decoded = augustusInterface.decodeFunctionData('swapExactAmountIn', tx.data);
  const q = decoded.swapData;
  const bindings=[
    ['executor',[route.executor,route.executor2,route.executor3,route.executor4].filter(a=>a&&a!==ethers.ZeroAddress).some(a=>a.toLowerCase()===decoded.executor.toLowerCase())],['permit',decoded.permit==='0x'],
    ['input',q.srcToken.toLowerCase()===input.toLowerCase()],['output',q.destToken.toLowerCase()===output.toLowerCase()],
    ['amount',q.fromAmount===amount],['oracle floor',stateProbe||q.quotedAmount>=minimum],['quoted minimum',q.quotedAmount>=q.toAmount],
    ['beneficiary',q.beneficiary===ethers.ZeroAddress||q.beneficiary.toLowerCase()===receiver.toLowerCase()],
  ];
  const mismatch=bindings.find(([,ok])=>!ok);
  if(mismatch)throw new Error(`Invalid pool swap quote binding: ${mismatch[0]}`);
  return augustusInterface.encodeFunctionData('swapExactAmountIn', [decoded.executor,
    { srcToken:q.srcToken, destToken:q.destToken, fromAmount:q.fromAmount,
      toAmount:stateProbe?minimum+1n:q.toAmount < minimum ? minimum : q.toAmount,
      // During eth_call only, avoid an API estimate/positive-surplus fee rounding
      // that can turn an otherwise executable oracle minimum into minimum-1.
      // Augustus leaves one raw output unit as dust and checks its minimum before fees.
      // A bounded reference avoids overflowing its checked quotedAmount+11 arithmetic.
      // The broadcast reference is measured net output + that single dust unit, never this probe value.
      quotedAmount:stateProbe?minimum*2n:q.quotedAmount,
      metadata:q.metadata, beneficiary:receiver }, 0, '0x', decoded.executorData]);
}
function validatePayload(...args) { return boundPayload(...args); }
// Simulation candidate only. Every recipient/identity/amount restriction still applies,
// and the oracle minimum remains enforced. Never broadcast this intermediate payload.
function prepareSimulationPayload(...args) { return boundPayload(...args, true); }

async function prepareResidualQuoteCandidate({ route, chainId, input, output, decimalsIn, decimalsOut,primaryPool,
  amount, minimum, receiver, slippageBps, nowSeconds, quoteProfile='default' }, dependencies = {}) {
  if (!Number.isSafeInteger(chainId) || chainId <= 0 || !Number.isInteger(slippageBps)
      || slippageBps < 0 || slippageBps > 1000) throw new Error('Invalid pool quote bounds');
  const apiBase=veloraApiBase(dependencies);
  const key=JSON.stringify([apiBase,chainId,input,output,String(amount),receiver,decimalsIn,decimalsOut,slippageBps,
    route.augustus,route.executor,route.executor2,route.executor3,route.executor4,primaryPool,quoteProfile]);
  const cache=dependencies.candidateCache||candidateCache;
  const entry=dependencies.useCache&&!dependencies.forceFresh?cache.get(key):null;
  // The original inner and outer deadlines remain unchanged. A cache hit never renews a signature.
  if(entry&&Date.now()-entry.wallMs<20000&&nowSeconds>=entry.blockTime&&nowSeconds-entry.blockTime<20
      &&entry.deadline>=nowSeconds+15)return{...entry,cached:true,key};
  const query = new URLSearchParams({ srcToken: input, destToken: output, srcDecimals: String(decimalsIn),
    destDecimals: String(decimalsOut), amount: String(amount), side: 'SELL', network: String(chainId),
    version: '6.2', userAddress: receiver, includeContractMethods: 'swapExactAmountIn' });
  // The SDK officially supports excludePools. Keep unrelated V3 tiers/bridge pairs available.
  if(primaryPool&&ethers.isAddress(primaryPool)&&primaryPool!==ethers.ZeroAddress)query.set('excludePools',primaryPool);
  else query.set('excludeDEXS','UniswapV3');
  if(!['default','amm-only'].includes(quoteProfile))throw Error('Unsupported pool quote profile');
  if(quoteProfile==='amm-only'){
    query.set('includeDEXS','CurveV1,CurveV2,BalancerV2,BalancerV3,PancakeswapV3,SushiSwapV3,UniswapV4,DODOV2');
    query.set('excludeRFQ','true');
  }
  const touchesPrimary=p=>primaryPool&&p?.bestRoute?.some(b=>b.swaps.some(s=>s.swapExchanges.some(e=>
    e.poolAddresses?.some(pool=>String(pool).toLowerCase()===primaryPool.toLowerCase()))));
  let quoted = await requestJson(`${apiBase}/prices?${query}`, {}, dependencies);
  // Some API backends currently ignore excludePools. Verify the answer and use the
  // established protocol exclusion if needed; never accept the forbidden pool silently.
  if(touchesPrimary(quoted.priceRoute)){
    query.set('excludeDEXS','UniswapV3');
    quoted=await requestJson(`${apiBase}/prices?${query}`,{},dependencies);
  }
  const priceRoute = quoted.priceRoute;
  if (!priceRoute || Number(priceRoute.network) !== chainId || priceRoute.srcToken.toLowerCase() !== input.toLowerCase()
      || priceRoute.destToken.toLowerCase() !== output.toLowerCase() || BigInt(priceRoute.srcAmount) !== amount
      || (!dependencies.allowStateRequote && BigInt(priceRoute.destAmount) < minimum)) throw new Error('Residual quote below oracle floor or mismatched');
  if(touchesPrimary(priceRoute))throw new Error('Residual quote includes primary LP');
  const tx = await requestJson(`${apiBase}/transactions/${chainId}?ignoreChecks=true`, {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({
      srcToken: input, destToken: output, srcDecimals: decimalsIn, destDecimals: decimalsOut,
      srcAmount: String(amount), slippage: slippageBps, userAddress: receiver, receiver,
      priceRoute, deadline: nowSeconds + 120, ignoreChecks: true,
    }),
  }, dependencies);
  // A raw candidate is deliberately distinct from a verified quote.
  const result={tx,deadline:nowSeconds+120,blockTime:nowSeconds,wallMs:Date.now(),cached:false,key};
  const exchanges=priceRoute.bestRoute?.flatMap(b=>b.swaps.flatMap(s=>s.swapExchanges.map(e=>String(e.exchange).toLowerCase())));
  // Only known AMMs can be reused, and only callers which re-quote against current chain state opt in.
  if(dependencies.useCache&&exchanges?.length&&exchanges.every(x=>CACHED_AMMS.has(x))){
    if(cache.size>=32)cache.delete(cache.keys().next().value);cache.set(key,result);
  }
  return result;
}

async function buildResidualQuote(parameters, dependencies = {}) {
  const {route,input,output,amount,minimum,receiver,slippageBps,nowSeconds}=parameters;
  const quoteOnState=typeof dependencies.quoteOnState==='function'?dependencies.quoteOnState:null;
  for(let attempt=0;attempt<2;attempt++) {
   const candidateQuote=await prepareResidualQuoteCandidate(parameters,{...dependencies,
     allowStateRequote:Boolean(quoteOnState),useCache:Boolean(quoteOnState),forceFresh:attempt>0});
   const {tx,deadline,key,cached}=candidateQuote;
   let payload;
   try { if(quoteOnState) {
    const candidate=prepareSimulationPayload(tx,route,input,output,amount,minimum,receiver);
    const packed=ethers.solidityPacked(['uint64','bytes'],[deadline,candidate]);
    const executable=BigInt(await quoteOnState(packed));
    if(executable<minimum)throw new Error('Executable residual quote below oracle floor');
    const decoded=augustusInterface.decodeFunctionData('swapExactAmountIn',candidate),q=decoded.swapData;
    const quoteFloor=executable*(10000n-BigInt(slippageBps))/10000n;
    payload=augustusInterface.encodeFunctionData('swapExactAmountIn',[decoded.executor,
      {srcToken:q.srcToken,destToken:q.destToken,fromAmount:q.fromAmount,
        toAmount:(quoteFloor>minimum?quoteFloor:minimum)+1n,quotedAmount:executable+1n,
        metadata:q.metadata,beneficiary:receiver},0,'0x',decoded.executorData]);
    // Revalidate the final wire format. The original slippage percentage and oracle floor both remain.
    payload=validatePayload({...tx,data:payload},route,input,output,amount,minimum,receiver);
   } else payload=validatePayload(tx,route,input,output,amount,minimum,receiver);
   return ethers.solidityPacked(['uint64','bytes'], [deadline, payload]);
   } catch(error){
     (dependencies.candidateCache||candidateCache).delete(key);
     if(error.code==='PROGRESSIVE_STATE_REFRESH_REQUIRED'||!cached||attempt>0)throw error;
   }
  }
  throw new Error('Executable residual quote unavailable');
}

function routeErrorMatches(error,selectors,pattern) {
  const pending=[error], seen=new Set();
  for(let n=0;pending.length && n<64;n++) {
    const v=pending.shift();
    if(typeof v==='string' && (selectors.some(selector=>v.toLowerCase().includes(selector)) || pattern.test(v))) return true;
    if(v && typeof v==='object' && !seen.has(v)) {seen.add(v);for(const k of ['code','data','reason','message','shortMessage','error','info','cause']) if(v[k]!=null)pending.push(v[k]);}
  }
  return false;
}
function isLiquidityRouteError(error) {
  const selectors=['LiquidityPostGuard()','PartialFill(uint256,uint256)','ProgressiveUnfundedReversal()'].map(s=>ethers.id(s).slice(0,10).toLowerCase());
  selectors.push('0xd964f528'); // Existing RangeOperations partial-fill ABI.
  return routeErrorMatches(error,selectors,/liquiditypostguard|progressiveunfundedreversal|too little received|partial.fill|sqrt|price limit|\bspl\b/i);
}
function isFinalizationWaitError(error) {
  if(['SAFE_BROADCAST_AMBIGUOUS','KEEPER_STATE_REFRESH_REQUIRED','PROGRESSIVE_STATE_REFRESH_REQUIRED'].includes(error?.code))return false;
  if(routeErrorMatches(error,[],/SAFE_BROADCAST_AMBIGUOUS|KEEPER_STATE_REFRESH_REQUIRED|PROGRESSIVE_STATE_REFRESH_REQUIRED|broadcast.*ambiguous/i))return false;
  return routeErrorMatches(error,[ethers.id('LiquidityPostGuard()').slice(0,10).toLowerCase()],/liquiditypostguard/i);
}

async function readLiquiditySetup(actor) {
  const receiver = actor.config?.rangeManagerAddress || actor.rangeManager.target;
  const moduleAddress = actor.config?.safeModuleAddress || actor.secureBotModule?.target;
  if (!receiver || !moduleAddress) return null;
  const setup = await actor.rpcPool.executeWithRetry(async provider => {
    const rm = new ethers.Contract(receiver, ROUTE_ABI, provider);
    const [route, primaryPool, network, block] = await Promise.all([rm.liquidityRoutes(), rm.pool(),provider.getNetwork(), provider.getBlock('latest')]);
    return { route, primaryPool,chainId: Number(network.chainId), nowSeconds: Number(block.timestamp) };
  }, 'Pool residual liquidity configuration', { tier: 'critical' });
  return { ...setup, receiver, moduleAddress };
}

function externalTrancheAmount(state, route) {
  const pc=state.priceCache,cfg=state.cfg,plan=state.plan;
  const assets=BigInt(plan.currentBalance0??plan[3]??0)*BigInt(pc.price0)/10n**BigInt(cfg.token0Decimals)
    +BigInt(plan.currentBalance1??plan[4]??0)*BigInt(pc.price1)/10n**BigInt(cfg.token1Decimals);
  if(assets<BigInt(route.minVeloraTvlUsd)*100000000n)return 0n;
  let cap=BigInt(route.maxExternalSwapUsd||0)*100000000n;
  const fraction=assets*BigInt(route.maxExternalTvlBps||0)/10000n;
  if(cap>fraction)cap=fraction;
  const z=Boolean(plan.zeroForOne??plan[1]);
  // The main bot and public keepers expose the same on-chain budgets under
  // their historical E8 / 8 property names. Neither spelling may bypass sizing.
  for(const budget of [state.budgetUsdE8??state.budgetUsd8,state.cycleBudgetUsdE8??state.cycleBudgetUsd8,
      z!==Boolean(state.initialZeroForOne)?state.reverseBudgetUsdE8??state.reverseBudgetUsd8:undefined])
    if(budget!==undefined && cap>BigInt(budget))cap=BigInt(budget);
  const raw=cap*10n**BigInt(z?cfg.token0Decimals:cfg.token1Decimals)/BigInt(z?pc.price0:pc.price1);
  const needed=BigInt(plan.amountIn??plan[2]??0);
  return raw<needed?raw:needed;
}
function oracleMinimum(state, amount) {
  const z=Boolean(state.plan.zeroForOne??state.plan[1]),cfg=state.cfg,pc=state.priceCache;
  const theoretical=amount*BigInt(z?pc.price0:pc.price1)*10n**BigInt(z?cfg.token1Decimals:cfg.token0Decimals)
    /(BigInt(z?pc.price1:pc.price0)*10n**BigInt(z?cfg.token0Decimals:cfg.token1Decimals));
  return theoretical*(10000n-BigInt(cfg.maxSlippageBps))/10000n;
}
async function beforeExternalStep(actor) {
  const safety=actor.beforeProgressiveStep?await actor.beforeProgressiveStep():null;
  if(safety?.repaired){const error=new Error('HF repaired; refresh progressive inventory before another swap');
    error.code='PROGRESSIVE_STATE_REFRESH_REQUIRED';throw error;}
}
async function simulateRoute(actor, setup, args) {
  const sender=actor.safeProposer?.signer?.address||actor.wallet?.address;
  await actor.rpcPool.executeWithRetry(provider=>new ethers.Contract(setup.moduleAddress,ROUTE_ABI,provider)
    .continueProgressiveRebalanceWithRoute.staticCall(...args,{from:sender}),
    'Simulate external tranche with on-chain guards',{tier:'critical'});
}
async function tryProgressiveLargeDirect(actor,state) {
  const setup=await readLiquiditySetup(actor);if(!setup)return null;
  const initial=externalTrancheAmount(state,setup.route);
  const cfg=state.cfg,pc=state.priceCache,z=Boolean(state.plan.zeroForOne??state.plan[1]);
  const ordinary=BigInt(state.capUsd||0)*100000000n*10n**BigInt(z?cfg.token0Decimals:cfg.token1Decimals)/BigInt(z?pc.price0:pc.price1);
  if(initial<=ordinary||ordinary<=0n)return null;
  // A large venue can reject an amount while its ordinary tranche still works.
  // Exhaust those direct, fully simulated choices before paying for an API route.
  const amounts=[...new Set([initial,initial/2n,initial/4n,ordinary].filter(n=>n>=ordinary))];
  for(const amount of amounts) {
    for(const [route,enabled]of [[3,setup.route.fluid!==ethers.ZeroAddress],[2,setup.route.curve!==ethers.ZeroAddress],[1,BigInt(setup.route.alternativeFee)!==0n]]) {
      if(!enabled)continue;
      await beforeExternalStep(actor);
      const args=[amount,oracleMinimum(state,amount),route,'0x'];
      try{await simulateRoute(actor,setup,args);}catch(error){
        if(error.code==='CALL_EXCEPTION'||isLiquidityRouteError(error))continue;
        throw error;
      }
      return actor._sendProgressiveTransaction('continueProgressiveRebalanceWithRoute',args,'Large external progressive tranche');
    }
  }
  return null;
}
// Keep price room for the subsequent mint/hedge. Small primary swaps can all
// pass separately yet exhaust the oracle band needed to finish a large cycle.
// This is a client routing preference: no on-chain price, HF or budget check changes.
async function tryProgressivePriceReserve(actor,state,ordinaryAmount,dependencies={}) {
  const pc=state.priceCache,cfg=state.cfg,plan=state.plan;
  const sqrt=BigInt(pc.poolSqrtPriceX96??pc.sqrtP??pc[2]??0);
  if(sqrt<=0n||ordinaryAmount<=0n||BigInt(plan.amountIn??plan[2]??0)<=ordinaryAmount)return null;
  const p0=BigInt(pc.price0),p1=BigInt(pc.price1);
  if(p0<=0n||p1<=0n)return null;
  const spot=sqrt*sqrt*p1*10n**BigInt(cfg.token0Decimals);
  const oracle=(1n<<192n)*p0*10n**BigInt(cfg.token1Decimals);
  const z=Boolean(plan.zeroForOne??plan[1]);
  if(z?spot>=oracle:spot<=oracle)return null; // An ordinary swap towards fair price keeps priority.
  await beforeExternalStep(actor);
  const receiver=actor.config?.rangeManagerAddress||actor.rangeManager.target;
  const maximum=await actor.rpcPool.executeWithRetry(async provider=>
    BigInt((await new ethers.Contract(receiver,ROUTE_ABI,provider).protectionConfig()).maxOracleDeviationBps),
    'Primary oracle price margin',{tier:'critical'});
  const delta=spot>oracle?spot-oracle:oracle-spot;
  if(maximum===0n||delta*20000n<oracle*maximum)return null;
  // The caller already exhausted the direct external venues, including their
  // ordinary tranche. Velora remains a last resort for the configured large TVL.
  return tryProgressiveResidual(actor,state,ordinaryAmount,oracleMinimum(state,ordinaryAmount),dependencies);
}
async function tryProgressiveResidual(actor,state,amount,minimum,dependencies={}) {
  const setup=await readLiquiditySetup(actor);if(!setup)return null;
  const {receiver,moduleAddress}=setup;
  const { route } = setup;
  if (route.augustus === ethers.ZeroAddress) return null;
  const pc = state.priceCache; const cfg = state.cfg; const plan = state.plan;
  const assets = BigInt(plan.currentBalance0 ?? plan[3] ?? 0) * BigInt(pc.price0) / 10n**BigInt(cfg.token0Decimals)
    + BigInt(plan.currentBalance1 ?? plan[4] ?? 0) * BigInt(pc.price1) / 10n**BigInt(cfg.token1Decimals);
  if (assets < BigInt(route.minVeloraTvlUsd)*100000000n) return null;
  if(amount<=0n)return null;
  const ordinaryAmount=amount;
  const externalAmount=externalTrancheAmount(state,route);
  const candidates=externalAmount>amount?[externalAmount,externalAmount/2n,externalAmount/4n,amount]:[amount];
  const amounts=[...new Set(candidates.filter(value=>value>=ordinaryAmount))];
  const z=Boolean(plan.zeroForOne??plan[1]);
  const [input,output]=await actor.rpcPool.executeWithRetry(async provider=>{
    const rm=actor.rangeManager.connect(provider);
    return Promise.all([z?rm.token0():rm.token1(),z?rm.token1():rm.token0()]);
  },'Pool residual tokens',{tier:'critical'});
  let lastError;
  const key=[setup.chainId,receiver,input,output].join(':').toLowerCase();
  const hint=residualSizeHints.get(actor);
  const preferHint=hint&&hint.key===key&&Date.now()-hint.at<120000&&hint.successes<8
    &&hint.amount>=ordinaryAmount&&hint.amount<=amounts[0];
  const attempts=amounts.flatMap(candidate=>['default','amm-only'].map(quoteProfile=>({candidate,quoteProfile})));
  if(preferHint){
    const index=attempts.findIndex(a=>a.candidate===hint.amount&&a.quoteProfile===hint.profile);
    attempts.unshift(...(index>=0?attempts.splice(index,1):[{candidate:hint.amount,quoteProfile:hint.profile}]));
  }
  for(const {candidate,quoteProfile} of attempts) {
    // Every API attempt is bounded, and live HF is rechecked between requests and before submission.
    await beforeExternalStep(actor);
    const floor=candidate===ordinaryAmount?minimum:oracleMinimum(state,candidate);
    let data;
    try {
      data=await buildResidualQuote({...setup,input,output,quoteProfile,amount:candidate,minimum:floor,receiver,
        decimalsIn:Number(z?cfg.token0Decimals:cfg.token1Decimals),decimalsOut:Number(z?cfg.token1Decimals:cfg.token0Decimals),
        slippageBps:Number(cfg.maxSlippageBps)}, {...dependencies,beforeRequest:()=>beforeExternalStep(actor),quoteOnState:async packed=>{
          await beforeExternalStep(actor);
          // eth_call only: the complete module path enforces its status, budgets, HF and LP guards.
          // Its returned amount measures the net output; no signature or write is sent by this probe.
          const sender=actor.safeProposer?.signer?.address||actor.wallet?.address;
          return actor.rpcPool.executeWithRetry(provider=>new ethers.Contract(moduleAddress,ROUTE_ABI,provider)
            .continueProgressiveRebalanceWithRoute.staticCall(candidate,floor,4,packed,{from:sender}),
            'Quote executable residual output',{tier:'critical'});
        }});
    } catch(error){if(error.code==='PROGRESSIVE_STATE_REFRESH_REQUIRED')throw error;lastError=error;continue;}
    await beforeExternalStep(actor);
    const args=[candidate,floor,4,data];
    try {await simulateRoute(actor,setup,args);}catch(error){
      if(/\bhf\b|health.factor/i.test(error.message||''))throw error;
      if(error.code!=='CALL_EXCEPTION'&&!isLiquidityRouteError(error))throw error;
      lastError=error;continue;
    }
    // A broadcast failure must escape; never build another transaction after an ambiguous send.
    const receipt=await actor._sendProgressiveTransaction('continueProgressiveRebalanceWithRoute',args,'Residual liquidity via Velora');
    if(receipt)residualSizeHints.set(actor,{key,amount:candidate,profile:quoteProfile,at:Date.now(),
      successes:preferHint&&hint.amount===candidate&&hint.profile===quoteProfile?hint.successes+1:1});
    return receipt;
  }
  throw lastError||new Error('No residual tranche meets the unchanged oracle minimum');
}
// Resume promptly only while making progress; an exhausted route must not poll APIs/RPC every second.
function progressiveRetryDelay(result, ordinaryIntervalMs) {
  if(result?.finalizationDeferred)return Math.min(ordinaryIntervalMs,60000);
  return result?.swapsExecuted > 0 ? 1000 : Math.min(ordinaryIntervalMs, 60000);
}
module.exports={progressiveRetryDelay,LIQUIDITY_ROUTES_TYPE,isLiquidityRouteError,isFinalizationWaitError,ROUTE_ABI,AUGUSTUS_ABI,buildResidualQuote,validatePayload,
  prepareResidualQuoteCandidate,prepareSimulationPayload,tryProgressiveResidual,tryProgressiveLargeDirect,tryProgressivePriceReserve,externalTrancheAmount,oracleMinimum};

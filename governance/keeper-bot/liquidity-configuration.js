'use strict';
let ethers;try{({ethers}=require('ethers'));}catch{({ethers}=require('./factory/ARB/contract_commands'));}
// ABI data only: no runtime/API helper dependency in offline/public factory tools.
const LIQUIDITY_ROUTES_TYPE='tuple(address curve,address fluid,address augustus,address executor,uint24 alternativeFee,uint64 minVeloraTvlUsd,address fluidToken0,uint32 maxExternalSwapUsd,uint16 maxExternalTvlBps,uint24 hedgeAlternativeFee,address executor2,address executor3,address executor4,address hedgeBridgeToken,uint24 hedgeBridgeFee0,uint24 hedgeBridgeFee1)';
const ADDRESS_FIELDS = {curve:'SWAP_CURVE_POOL',fluid:'SWAP_FLUID_POOL',augustus:'SWAP_VELORA_ROUTER',executor:'SWAP_VELORA_EXECUTOR',executor2:'SWAP_VELORA_EXECUTOR_2',executor3:'SWAP_VELORA_EXECUTOR_3',executor4:'SWAP_VELORA_EXECUTOR_4',hedgeBridgeToken:'SWAP_HEDGE_BRIDGE_TOKEN'};
function liquidityRoutesFromEnv(env) {
  if(![...Object.values(ADDRESS_FIELDS),'SWAP_ALTERNATIVE_FEE','SWAP_VELORA_MIN_TVL_USD','SWAP_EXTERNAL_MAX_USD','SWAP_EXTERNAL_MAX_TVL_BPS','SWAP_HEDGE_ALTERNATIVE_FEE','SWAP_HEDGE_BRIDGE_FEE_0','SWAP_HEDGE_BRIDGE_FEE_1'].some(k=>env[k]!==undefined&&env[k]!==''))return null;
  const routes={};
  for(const [field,key]of Object.entries(ADDRESS_FIELDS)) {
    const value=env[key]||ethers.ZeroAddress;
    if(!ethers.isAddress(value))throw new Error(`${key}: invalid external liquidity identity`);
    routes[field]=ethers.getAddress(value);
  }
  const unsigned=(key,fallback,max)=>{const text=String(env[key]??fallback);if(!/^(0|[1-9][0-9]*)$/.test(text)||BigInt(text)>max)throw new Error(`${key}: invalid liquidity bound`);return BigInt(text);};
  routes.alternativeFee=unsigned('SWAP_ALTERNATIVE_FEE',0,10000n);
  routes.minVeloraTvlUsd=unsigned('SWAP_VELORA_MIN_TVL_USD',500000,2n**64n-1n);
  if(![0n,100n,500n,3000n,10000n].includes(routes.alternativeFee))throw new Error('Unsupported alternative fee tier');
  if(routes.alternativeFee!==0n && (!/^[0-9]+$/.test(env.FEE||'') || routes.alternativeFee===BigInt(env.FEE)))throw new Error('Alternative fee must differ from the primary fee');
  if((routes.augustus===ethers.ZeroAddress)!==(routes.executor===ethers.ZeroAddress) || routes.augustus===ethers.ZeroAddress&&[routes.executor2,routes.executor3,routes.executor4].some(a=>a!==ethers.ZeroAddress))throw new Error('Incomplete Velora routing identity');
  if(routes.augustus!==ethers.ZeroAddress && routes.minVeloraTvlUsd<10000n)throw new Error('Velora fallback TVL gate too low');
  routes.maxExternalSwapUsd=unsigned('SWAP_EXTERNAL_MAX_USD',0,10000000n);
  routes.maxExternalTvlBps=unsigned('SWAP_EXTERNAL_MAX_TVL_BPS',0,5000n);
  if((routes.maxExternalSwapUsd===0n)!==(routes.maxExternalTvlBps===0n))throw new Error('Incomplete external tranche bounds');
  if(routes.maxExternalSwapUsd!==0n&&routes.minVeloraTvlUsd<10000n)throw new Error('External tranche TVL gate too low');
  routes.hedgeAlternativeFee=unsigned('SWAP_HEDGE_ALTERNATIVE_FEE',0,10000n);
  if(![0n,100n,500n,3000n,10000n].includes(routes.hedgeAlternativeFee))throw new Error('Unsupported hedge alternative fee');
  routes.hedgeBridgeFee0=unsigned('SWAP_HEDGE_BRIDGE_FEE_0',0,10000n);
  routes.hedgeBridgeFee1=unsigned('SWAP_HEDGE_BRIDGE_FEE_1',0,10000n);
  if(routes.hedgeBridgeToken===ethers.ZeroAddress){if(routes.hedgeBridgeFee0||routes.hedgeBridgeFee1)throw Error('Incomplete hedge bridge');}
  else if(![100n,500n,3000n,10000n].includes(routes.hedgeBridgeFee0)||![100n,500n,3000n,10000n].includes(routes.hedgeBridgeFee1)
    ||[env.TOKEN0_ADDRESS,env.TOKEN1_ADDRESS].some(t=>t?.toLowerCase()===routes.hedgeBridgeToken.toLowerCase()))throw Error('Invalid hedge bridge');
  routes.fluidToken0=ethers.ZeroAddress; // Derived and validated by the contract from constantsView().
  return routes;
}
function encodeLiquidityRoutes(routes){return ethers.AbiCoder.defaultAbiCoder().encode([LIQUIDITY_ROUTES_TYPE],[routes]);}
function liquidityRoutesToEnv(encoded) {
  if(encoded===undefined)return {}; // Legacy receipt: never borrow another pair's identities.
  // Without a routing payload the installer leaves every RangeManager routing field at zero.
  const r=encoded==='0x'?{}:ethers.AbiCoder.defaultAbiCoder().decode([LIQUIDITY_ROUTES_TYPE],encoded)[0];
  const out={};for(const[field,key]of Object.entries(ADDRESS_FIELDS))out[key]=r[field]||ethers.ZeroAddress;
  for(const[field,key]of Object.entries({alternativeFee:'SWAP_ALTERNATIVE_FEE',minVeloraTvlUsd:'SWAP_VELORA_MIN_TVL_USD',
    maxExternalSwapUsd:'SWAP_EXTERNAL_MAX_USD',maxExternalTvlBps:'SWAP_EXTERNAL_MAX_TVL_BPS',hedgeAlternativeFee:'SWAP_HEDGE_ALTERNATIVE_FEE',
    hedgeBridgeFee0:'SWAP_HEDGE_BRIDGE_FEE_0',hedgeBridgeFee1:'SWAP_HEDGE_BRIDGE_FEE_1'}))out[key]=String(r[field]??0);
  return out;
}
function factoryLiquidityFromEnv(configuration,env,chainId) {
  for(const[field,key]of [['token0','TOKEN0_ADDRESS'],['token1','TOKEN1_ADDRESS']])
    if(!ethers.isAddress(env[key])||ethers.getAddress(env[key])!==ethers.getAddress(configuration[field]))throw Error(`${key}: factory pair mismatch`);
  if(String(env.FEE)!==String(configuration.fee))throw Error('FEE: factory market mismatch');
  if(chainId!==undefined&&String(env.CHAINID)!==String(chainId))throw Error('CHAINID: factory chain mismatch');
  const cap=String(env.MAX_POOL_TVL_USD??'');
  if(!/^[1-9][0-9]*$/.test(cap)||BigInt(cap)<50000n||BigInt(cap)>1000000000n)throw Error('Invalid MAX_POOL_TVL_USD');
  const routes=liquidityRoutesFromEnv(env);
  return {...configuration,liquidityRoutes:routes?encodeLiquidityRoutes(routes):'0x',maxPoolTvlUsd:cap};
}
module.exports={liquidityRoutesFromEnv,encodeLiquidityRoutes,liquidityRoutesToEnv,factoryLiquidityFromEnv,LIQUIDITY_ROUTES_TYPE,ADDRESS_FIELDS};

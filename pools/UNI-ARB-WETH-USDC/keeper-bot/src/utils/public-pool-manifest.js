// SPDX-License-Identifier: MIT
'use strict';
const fs=require('node:fs'),path=require('node:path');
const {ethers}=require('ethers');
const {LIQUIDITY_ROUTES_TYPE}=require('./liquidity-routing');
const ROUTE_ENV={SWAP_CURVE_POOL:'curve',SWAP_FLUID_POOL:'fluid',SWAP_VELORA_ROUTER:'augustus',SWAP_VELORA_EXECUTOR:'executor',
 SWAP_VELORA_EXECUTOR_2:'executor2',SWAP_VELORA_EXECUTOR_3:'executor3',SWAP_VELORA_EXECUTOR_4:'executor4',
 SWAP_ALTERNATIVE_FEE:'alternativeFee',SWAP_VELORA_MIN_TVL_USD:'minVeloraTvlUsd',SWAP_EXTERNAL_MAX_USD:'maxExternalSwapUsd',
 SWAP_EXTERNAL_MAX_TVL_BPS:'maxExternalTvlBps',SWAP_HEDGE_ALTERNATIVE_FEE:'hedgeAlternativeFee',
 SWAP_HEDGE_BRIDGE_TOKEN:'hedgeBridgeToken',SWAP_HEDGE_BRIDGE_FEE_0:'hedgeBridgeFee0',SWAP_HEDGE_BRIDGE_FEE_1:'hedgeBridgeFee1'};
const COMPONENTS={vault:'VAULT_ADDRESS',rangeManager:'RANGEMANAGER_ADDRESS',engine:'RANGE_STRATEGY_ENGINE_ADDRESS',module:'SAFE_MODULE_ADDRESS',treasury:'TREASURY_ADDRESS',pause:'PAUSE_CONTROLLER_ADDRESS',hedge:'AAVE_HEDGE_MANAGER_ADDRESS',rebate:'GOVERNANCE_FEE_REBATE_ADDRESS'};
const PUBLIC_KEYS=new Set(['CHAINID','CHAIN_ID','POOL_TYPE','STRATEGY_PROFILE','POOL_ADDRESS','POSITION_MANAGER_ADDRESS','FACTORY_ADDRESS','SWAP_ROUTER_ADDRESS','TOKEN0_ADDRESS','TOKEN1_ADDRESS','TOKEN0_DECIMALS','TOKEN1_DECIMALS','TOKEN0_ORACLE_ADDRESS','TOKEN1_ORACLE_ADDRESS','NATIVE_ORACLE_ADDRESS','FEE','TREASURY_USDC_ADDRESS','VARIABLE_DEBT_TOKEN0_ADDRESS','AAVE_POOL_ADDRESS','HEDGE_MANAGER_ADDRESS','TAUX_PRELEV_BPS','REGISTRY_ADDRESS',...Object.values(COMPONENTS)]);
let selected=null;
for(const key of [...Object.keys(ROUTE_ENV),'MAX_POOL_TVL_USD'])PUBLIC_KEYS.add(key);
const same=(a,b)=>String(a).toLowerCase()===String(b).toLowerCase();
function companyIdentity(chainId,vault){
 const coder=ethers.AbiCoder.defaultAbiCoder();
 const instanceId=ethers.keccak256(coder.encode(['string','uint256','address'],['company-manual',chainId,vault]));
 const canonicalPool=ethers.keccak256(coder.encode(['uint256','address','bytes32'],[chainId,vault,instanceId]));
 return {instanceId,canonicalPool};
}
// The trusted Registry determines the authority and chain, never a descriptor-supplied ABI.
async function companyReceipt(provider,anchor,chainId,vault){
 const registry=new ethers.Contract(anchor,['function deploymentChainId() view returns(uint256)','function owner() view returns(address)'],provider);
 const [chain,owner]=await Promise.all([registry.deploymentChainId(),registry.owner()]);
 if(chain!==BigInt(chainId)||owner===ethers.ZeroAddress)throw Error('Company registry chain or owner mismatch');
 const {canonicalPool}=companyIdentity(chain,vault);
 const remote=chain!==42161n;
 const authority=new ethers.Contract(owner,[
  'function companyInstalled(address) view returns(bool)',
  remote?'function companyInstallationHash(bytes32) view returns(bytes32)':'function companyInstallationHash(address) view returns(bytes32)',
  'function poolVault(bytes32) view returns(address)','function sourceChainId() view returns(uint256)',
  'function registry() view returns(address)','function installationSealed() view returns(bool)'
 ],provider);
 if(!await authority.companyInstalled(vault))throw Error('Company vault is not installed');
 if(remote){
  const [source,sealed,registered,boundVault]=await Promise.all([
   authority.sourceChainId(),authority.installationSealed(),authority.registry(),authority.poolVault(canonicalPool)]);
  if(source!==42161n||!sealed||!same(registered,anchor)||!same(boundVault,vault))throw Error('Remote company pool binding mismatch');
 }
 const receipt=await authority.companyInstallationHash(remote?canonicalPool:vault);
 if(receipt===ethers.ZeroHash)throw Error('Missing company integration receipt');
 return receipt;
}
function validateManifest(manifest,local={}){
 if(manifest?.schema!=='liquidhub.public-pool.v1'||manifest.schemaVersion!==1||!/^\d+$/.test(String(manifest.chainId))||BigInt(manifest.chainId)<=0n||!['EXPOSED','STABLE','DN'].includes(manifest.profile)||!ethers.isHexString(manifest.modelId,32)||!ethers.isHexString(manifest.instanceId,32)||!ethers.isHexString(manifest.configurationHash,32)||!ethers.isHexString(manifest.rawConfiguration)||ethers.keccak256(manifest.rawConfiguration)!==manifest.configurationHash)throw Error('Unsupported public pool manifest');
 if(manifest.origin!==undefined&&!['factory','company'].includes(manifest.origin)||manifest.origin==='company'&&(!ethers.isHexString(manifest.companyInstallationHash,32)||/^0x0{64}$/i.test(manifest.companyInstallationHash)))throw Error('Unsupported pool origin or company installation binding');
 const anchor=local.KEEPER_TRUSTED_REGISTRY_ADDRESS||local.REGISTRY_ADDRESS;
 if(!ethers.isAddress(anchor)||same(anchor,ethers.ZeroAddress))throw Error('Set a public KEEPER_TRUSTED_REGISTRY_ADDRESS in your own keeper configuration');
 const env={};
 for(const [key,value]of Object.entries(manifest.publicEnv||{})){
  // The export records the company's signer at its observation block. It never configures this keeper.
  if (key === 'BOT_ADDRESS') {
    if (typeof value !== 'string' || !ethers.isAddress(value)) throw Error('Invalid company signer snapshot');
    continue;
  }
  if(!PUBLIC_KEYS.has(key)&&!/^STRATEGY_[A-Z0-9_]+$/.test(key))throw Error(`Manifest may not control local operational setting ${key}`);
  if(!['string','number'].includes(typeof value)||String(value).length>256)throw Error('Invalid public manifest value');env[key]=String(value);
 }
 if(!same(env.REGISTRY_ADDRESS,anchor))throw Error('Manifest registry differs from the keeper trusted public registry');
 if(env.MAX_POOL_TVL_USD!==undefined&&(!/^[1-9][0-9]*$/.test(env.MAX_POOL_TVL_USD)
    ||BigInt(env.MAX_POOL_TVL_USD)<50000n||BigInt(env.MAX_POOL_TVL_USD)>1000000000n))throw Error('Invalid pool admission snapshot');
 for(const [kind,key]of Object.entries(COMPONENTS)){
  const component=manifest.contracts?.[kind];if(kind==='hedge'&&manifest.profile!=='DN'){if(component)throw Error('Unexpected Hedge on a non-DN manifest');continue;}
  if(!ethers.isAddress(component?.address)||same(component.address,ethers.ZeroAddress)||!Array.isArray(component.abi))throw Error(`Missing ${kind} contract/ABI`);
  if(env[key]&&!same(env[key],component.address))throw Error(`Manifest ${key} does not match its contract`);env[key]=ethers.getAddress(component.address);
 }
 if(env.CHAINID&&BigInt(env.CHAINID)!==BigInt(manifest.chainId))throw Error('Manifest chain mismatch');
 const poolType={EXPOSED:'exposed',DN:'deltaneutral',STABLE:'stable'}[manifest.profile];
 if(env.POOL_TYPE&&env.POOL_TYPE!==poolType)throw Error('Manifest pool type differs from its profile');
 env.POOL_TYPE=poolType;
 env.CHAINID=String(manifest.chainId);env.CHAIN_ID=String(manifest.chainId);env.STRATEGY_PROFILE=manifest.profile==='DN'?'DELTA_NEUTRAL':manifest.profile;
 env.POOL_NAME=`pool-${manifest.instanceId.slice(2).toLowerCase()}`;
 return {manifest,env,anchor:ethers.getAddress(anchor)};
}
function applyFromArgv(argv=process.argv.slice(2),env=process.env){
 const positions=argv.flatMap((arg,i)=>arg==='--pool-manifest'?[i]:[]);if(!positions.length)return null;
 if(positions.length!==1||!argv[positions[0]+1])throw Error('Provide exactly one --pool-manifest <export.json>');
 const file=path.resolve(argv[positions[0]+1]);if(fs.statSync(file).size>4*1024*1024)throw Error('Public manifest too large');
 selected=validateManifest(JSON.parse(fs.readFileSync(file,'utf8')),env);Object.assign(env,selected.env);return selected;
}
function manifestAbi(kind,fallback){return selected?.manifest.contracts?.[kind]?.abi||fallback;}
const AUTHORIZATION_ABI='function authorization(bytes32) view returns(((bytes32 instanceId,bytes32 modelId,bytes32 configurationHash,bytes32 economicHash,bytes32 installationHash,bytes32 evidenceDigest,uint256 chainId,uint24 dexFeePips,bytes32 rpcReportDigest) request,bytes32 decisionId,bytes32 suiteId,address vault,uint64 eta,uint64 startedAt,uint64 activatedAt,uint64 modelAdmission,uint64 factoryAdmission,uint64 receiverAdmission,uint8 state))';
// A receipt is historical. Only the exact installed-to-live transition recorded by
// this vault's controller may explain a mismatch. Never trust a manifest module address.
const ROTATION_ROLE={TOKEN0_ORACLE_ADDRESS:0,TOKEN1_ORACLE_ADDRESS:1,SWAP_ROUTER_ADDRESS:2,SWAP_CURVE_POOL:3,
 SWAP_FLUID_POOL:4,SWAP_VELORA_ROUTER:5,SWAP_VELORA_EXECUTOR:6,SWAP_VELORA_EXECUTOR_2:7,SWAP_VELORA_EXECUTOR_3:8,SWAP_VELORA_EXECUTOR_4:9};
async function assertReplacement(provider,c,key,original,live){
 const role=ROTATION_ROLE[key];
 if(role===undefined||!ethers.isAddress(original)||!ethers.isAddress(live)||same(original,ethers.ZeroAddress)||same(live,ethers.ZeroAddress))throw Error('Unsupported replacement');
 const gate=await new ethers.Contract(c.pause.address,['function marketRiskGate() view returns(address)'],provider).marketRiskGate();
 const moduleAddress=await new ethers.Contract(gate,['function dependencyRotation() view returns(address)'],provider).dependencyRotation();
 if(!same(moduleAddress,ethers.getCreateAddress({from:gate,nonce:1})))throw Error('Unexpected module');
 const moduleContract=new ethers.Contract(moduleAddress,['function validator() view returns(address)','function NOTICE() view returns(uint64)','function changes(address,uint8) view returns(address,address)'],provider);
 const [parent,delay,[initial,current]]=await Promise.all([moduleContract.validator(),moduleContract.NOTICE(),moduleContract.changes(c.vault.address,role)]);
 if(!same(parent,gate)||delay!==172800n||!same(initial,original)||!same(current,live))throw Error('Replacement is not confirmed');
 if(role===2&&c.hedge&&!same(await new ethers.Contract(c.hedge.address,['function swapRouter() view returns(address)'],provider).swapRouter(),live))throw Error('Hedge router mismatch');
}
async function verifyManifestOnProvider(selection,provider){
 const rotations=[];
 async function verifyBinding(key,live){
  if(env[key]&&same(env[key],live))return;
  try{await assertReplacement(provider,c,key,env[key],live);}catch{throw Error(`Manifest ${key} differs from the sealed RangeManager`);}
  rotations.push(key+'='+live.toLowerCase());
 }
 const m=selection.manifest,c=m.contracts,env=selection.env;
 const vault=new ethers.Contract(c.vault.address,['function governanceRegistry() view returns(address)','function rangeManager() view returns(address)','function treasuryAddress() view returns(address)','function botModule() view returns(address)','function pauseController() view returns(address)','function feeRebate() view returns(address)','function commissionRate() view returns(uint256)'],provider);
 const registry=new ethers.Contract(selection.anchor,['function owner() view returns(address)','function poolCatalogue() view returns(address)','function isDepositorVotingPool(address,address,address,bytes32) view returns(bool)'],provider);
 const values=await Promise.all([vault.governanceRegistry(),vault.rangeManager(),vault.treasuryAddress(),vault.botModule(),vault.pauseController(),vault.feeRebate(),registry.isDepositorVotingPool(c.vault.address,c.engine.address,c.hedge?.address||ethers.ZeroAddress,m.modelId)]);
 const expected=[selection.anchor,c.rangeManager.address,c.treasury.address,c.module.address,c.pause.address,c.rebate.address];
 if(values.slice(0,6).some((v,i)=>!same(v,expected[i]))||values[6]!==true)throw Error('Manifest is not an authenticated installed pool of the trusted registry');
 if(env.TAUX_PRELEV_BPS!==undefined&&await vault.commissionRate()!==BigInt(env.TAUX_PRELEV_BPS))throw Error('Manifest fee policy mismatch');
 if(m.origin==='company'){
  if(!same(m.instanceId,companyIdentity(m.chainId,c.vault.address).instanceId))throw Error('Invalid company instance ID');
  const receipt=await companyReceipt(provider,selection.anchor,m.chainId,c.vault.address);
  if(!same(receipt,m.companyInstallationHash))throw Error('Manifest differs from the company integration receipt');
  for(const component of Object.values(c).filter(Boolean)){
   const code=await provider.getCode(component.address);
   if(code==='0x'||!ethers.isHexString(component.codeHash,32)||!same(ethers.keccak256(code),component.codeHash))throw Error('Company pool component runtime differs from its public manifest');
  }
  const engine=new ethers.Contract(c.engine.address,['function profile() view returns(uint8)'],provider);
  if(Number(await engine.profile())!=={EXPOSED:0,DN:1,STABLE:2}[m.profile])throw Error('Company pool strategy profile mismatch');
 }else{
 const catalogueAddress=await registry.poolCatalogue();if(same(catalogueAddress,ethers.ZeroAddress))throw Error('Trusted registry has no catalogue');
 const catalogue=new ethers.Contract(catalogueAddress,[AUTHORIZATION_ABI],provider);const a=await catalogue.authorization(m.instanceId);
 if(a.state!==3n||!same(a.vault,c.vault.address)||a.request.instanceId!==m.instanceId||a.request.modelId!==m.modelId||a.request.configurationHash!==m.configurationHash||a.request.chainId!==BigInt(m.chainId))throw Error('Manifest differs from the activated catalogue receipt');
 }
 const rm=new ethers.Contract(c.rangeManager.address,['function token0() view returns(address)','function token1() view returns(address)','function pool() view returns(address)','function positionManager() view returns(address)','function factory() view returns(address)','function swapRouter() view returns(address)','function strategyEngine() view returns(address)','function oracleFeeds() view returns(address,address)','function config() view returns(uint24,uint8,uint8,uint16,uint24,uint64,bool,uint32)'],provider);
 const [token0,token1,pool,npm,factory,router,engine,feeds,config]=await Promise.all([rm.token0(),rm.token1(),rm.pool(),rm.positionManager(),rm.factory(),rm.swapRouter(),rm.strategyEngine(),rm.oracleFeeds(),rm.config()]);
 const bindings={TOKEN0_ADDRESS:token0,TOKEN1_ADDRESS:token1,POOL_ADDRESS:pool,POSITION_MANAGER_ADDRESS:npm,FACTORY_ADDRESS:factory,SWAP_ROUTER_ADDRESS:router,RANGE_STRATEGY_ENGINE_ADDRESS:engine,TOKEN0_ORACLE_ADDRESS:feeds[0],TOKEN1_ORACLE_ADDRESS:feeds[1]};
 for(const [key,value]of Object.entries(bindings))await verifyBinding(key,value);
 for(const [key,value]of [['FEE',config[0]],['TOKEN0_DECIMALS',config[1]],['TOKEN1_DECIMALS',config[2]]])if(env[key]===undefined||BigInt(env[key])!==value)throw Error(`Manifest ${key} differs from the sealed RangeManager`);
 if(Object.keys(ROUTE_ENV).some(key=>env[key]!==undefined)){
  const routed=new ethers.Contract(c.rangeManager.address,[`function liquidityRoutes() view returns (${LIQUIDITY_ROUTES_TYPE})`],provider);
  const actual=await routed.liquidityRoutes();
  for(const[key,field]of Object.entries(ROUTE_ENV))if(env[key]!==undefined)await verifyBinding(key,actual[field]);
 }
 // MAX_POOL_TVL_USD is a receipt snapshot, not an immutable binding. The Safe
 // may change the live cap without invalidating keepers; the Vault enforces it.
 const treasury=new ethers.Contract(c.treasury.address,['function usdc() view returns(address)','function wrappedNative() view returns(address)','function swapFeeds(address) view returns(address)','function assetSealed(address) view returns(bool)'],provider);
 if(!same(await treasury.usdc(),env.TREASURY_USDC_ADDRESS))throw Error('Manifest settlement token mismatch');
 if(env.NATIVE_ORACLE_ADDRESS){const wrapped=await treasury.wrappedNative();if(!await treasury.assetSealed(wrapped)||!same(await treasury.swapFeeds(wrapped),env.NATIVE_ORACLE_ADDRESS))throw Error('Manifest native oracle mismatch');}
 if(c.hedge){const hedge=new ethers.Contract(c.hedge.address,['function pool() view returns(address)','function variableDebtWeth() view returns(address)'],provider);if(!same(await hedge.pool(),env.AAVE_POOL_ADDRESS)||!same(await hedge.variableDebtWeth(),env.VARIABLE_DEBT_TOKEN0_ADDRESS))throw Error('Manifest Aave binding mismatch');}
 return [m.instanceId,m.configurationHash,...values,...rotations].map(String).join(':');
}
async function assertManifestAuthenticity(rpcPool){
 if(!selected)return;
 await rpcPool.executeConsensusRead(provider=>verifyManifestOnProvider(selected,provider),value=>value,'public pool manifest');
}
module.exports={validateManifest,applyFromArgv,manifestAbi,assertManifestAuthenticity,verifyManifestOnProvider,companyIdentity,companyReceipt,AUTHORIZATION_ABI,PUBLIC_KEYS,COMPONENTS};

'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const {ethers}=require('ethers');
const {validateManifest,verifyManifestOnProvider,AUTHORIZATION_ABI}=require('../src/utils/public-pool-manifest');
const address=n=>ethers.getAddress(ethers.zeroPadValue(ethers.toBeHex(n),20));
const hash=n=>ethers.zeroPadValue(ethers.toBeHex(n),32);
function fixture(dn=false){
 const names=['vault','rangeManager','engine','module','treasury','pause','rebate',...(dn?['hedge']:[])];
 const contracts=Object.fromEntries(names.map((name,i)=>[name,{address:address(i+10),abi:[]}]));
 if(!dn)contracts.hedge=null;
 const rawConfiguration='0x123456';
 const m={schema:'liquidhub.public-pool.v1',schemaVersion:1,chainId:42161,modelId:hash(4),profile:dn?'DN':'EXPOSED',instanceId:hash(7),rawConfiguration,configurationHash:ethers.keccak256(rawConfiguration),contracts,publicEnv:{REGISTRY_ADDRESS:address(1),TOKEN0_ADDRESS:address(30),TOKEN1_ADDRESS:address(31),POOL_ADDRESS:address(32),POSITION_MANAGER_ADDRESS:address(33),FACTORY_ADDRESS:address(34),SWAP_ROUTER_ADDRESS:address(35),TOKEN0_ORACLE_ADDRESS:address(36),TOKEN1_ORACLE_ADDRESS:address(37),NATIVE_ORACLE_ADDRESS:address(38),TREASURY_USDC_ADDRESS:address(31),FEE:'500',TAUX_PRELEV_BPS:'1000',TOKEN0_DECIMALS:'18',TOKEN1_DECIMALS:'6',AAVE_POOL_ADDRESS:address(40),VARIABLE_DEBT_TOKEN0_ADDRESS:address(41)}};
 const selection=()=>validateManifest(m,{KEEPER_TRUSTED_REGISTRY_ADDRESS:address(1),RPC_URL:'local operator RPC',PRIVATE_KEY:'local operator key'});
 const interfaces={},values={};
 const add=(to,abi,result)=>{interfaces[to]=new ethers.Interface(abi);values[to]=result;};
 add(contracts.vault.address,['function governanceRegistry() view returns(address)','function rangeManager() view returns(address)','function treasuryAddress() view returns(address)','function botModule() view returns(address)','function pauseController() view returns(address)','function feeRebate() view returns(address)','function commissionRate() view returns(uint256)'],{governanceRegistry:address(1),rangeManager:contracts.rangeManager.address,treasuryAddress:contracts.treasury.address,botModule:contracts.module.address,pauseController:contracts.pause.address,feeRebate:contracts.rebate.address,commissionRate:1000n});
 add(address(1),['function poolCatalogue() view returns(address)','function isDepositorVotingPool(address,address,address,bytes32) view returns(bool)'],{poolCatalogue:address(2),isDepositorVotingPool:true});
 const authorization=[[m.instanceId,m.modelId,m.configurationHash,hash(8),hash(9),hash(10),42161,500,hash(13)],hash(11),hash(12),contracts.vault.address,0,0,1,1,1,7,3];
 const canonicalAuthorization='function authorization(bytes32) view returns(((bytes32 instanceId,bytes32 modelId,bytes32 configurationHash,bytes32 economicHash,bytes32 installationHash,bytes32 evidenceDigest,uint256 chainId,uint24 dexFeePips,bytes32 rpcReportDigest) request,bytes32 decisionId,bytes32 suiteId,address vault,uint64 eta,uint64 startedAt,uint64 activatedAt,uint64 modelAdmission,uint64 factoryAdmission,uint64 receiverAdmission,uint8 state))';
 // Encode the current catalogue independently: a receiver admission is not the state.
 add(address(2),[canonicalAuthorization],{authorization});
 add(contracts.rangeManager.address,['function token0() view returns(address)','function token1() view returns(address)','function pool() view returns(address)','function positionManager() view returns(address)','function factory() view returns(address)','function swapRouter() view returns(address)','function strategyEngine() view returns(address)','function oracleFeeds() view returns(address,address)','function config() view returns(uint24,uint8,uint8,uint16,uint24,uint64,bool,uint32)'],{token0:address(30),token1:address(31),pool:address(32),positionManager:address(33),factory:address(34),swapRouter:address(35),strategyEngine:contracts.engine.address,oracleFeeds:[address(36),address(37)],config:[500,18,6,50,100,0,true,32]});
 add(contracts.treasury.address,['function usdc() view returns(address)','function wrappedNative() view returns(address)','function swapFeeds(address) view returns(address)','function assetSealed(address) view returns(bool)'],{usdc:address(31),wrappedNative:address(30),swapFeeds:address(38),assetSealed:true});
 if(dn)add(contracts.hedge.address,['function pool() view returns(address)','function variableDebtWeth() view returns(address)'],{pool:address(40),variableDebtWeth:address(41)});
 const provider={call:async({to,data})=>{const i=interfaces[to];assert.ok(i,`Unknown target ${to}`);const p=i.parseTransaction({data}),v=values[to]?.[p.name];assert.notEqual(v,undefined,p.name);return i.encodeFunctionResult(p.name,i.getFunction(p.name).outputs.length>1?v:[v]);}};
 return {m,contracts,selection,provider,values,authorization,add};
}
test('manifest supplies public pool bindings while local RPC, wallet and transaction policy stay local',()=>{
 const f=fixture(),{env}=f.selection();assert.equal(env.CHAINID,'42161');assert.equal(env.STRATEGY_PROFILE,'EXPOSED');assert.equal(env.VAULT_ADDRESS,f.contracts.vault.address);assert.equal(env.RPC_URL,undefined);assert.equal(env.PRIVATE_KEY,undefined);assert.equal(env.POOL_NAME,`pool-${f.m.instanceId.slice(2)}`);
});
for(const key of ['RPC_URL','PRIVATE_KEY','GAS_MARGIN_BPS','AWS_SECRET_NAME','KEEPER_TRUSTED_REGISTRY_ADDRESS'])test(`manifest cannot override local ${key}`,()=>{const f=fixture();f.m.publicEnv[key]='malicious';assert.throws(f.selection,/may not control/);});
for(const mutate of [f=>{f.m.publicEnv.REGISTRY_ADDRESS=address(99);},f=>{f.m.rawConfiguration='0x9876';},f=>{f.m.publicEnv.VAULT_ADDRESS=address(99);},f=>{f.m.publicEnv.CHAINID='1';}])test('rejects an inconsistent receipt, component or chain before actions',()=>{const f=fixture();mutate(f);assert.throws(f.selection);});
for(const dn of [false,true])test(`authenticates ${dn?'DN':'Standard'} receipt and every immutable operational binding before a keeper can sign`,async()=>{const f=fixture(dn);assert.match(await verifyManifestOnProvider(f.selection(),f.provider),/^0x/);});
for(const [label,mutate]of [
 ['inactive receipt',f=>{f.authorization[10]=2;}],
 ['wrong configuration',f=>{f.authorization[0][2]=hash(999);}],
 ['wrong model',f=>{f.authorization[0][1]=hash(999);}],
 ['wrong vault',f=>{f.authorization[3]=address(99);}],
 ['not installed',f=>{f.values[address(1)].isDepositorVotingPool=false;}],
 ['wrong token',f=>{f.values[f.contracts.rangeManager.address].token0=address(99);}],
 ['wrong router',f=>{f.values[f.contracts.rangeManager.address].swapRouter=address(99);}],
 ['wrong USD oracle',f=>{f.values[f.contracts.rangeManager.address].oracleFeeds[1]=address(99);}],
 ['unsealed native asset',f=>{f.values[f.contracts.treasury.address].assetSealed=false;}],
 ['wrong commission',f=>{f.values[f.contracts.vault.address].commissionRate=2000n;}],
 ['wrong native USD oracle',f=>{f.values[f.contracts.treasury.address].swapFeeds=address(99);}],
 ['wrong fee',f=>{f.values[f.contracts.rangeManager.address].config[0]=3000;}],
 ['wrong Aave market',f=>{f.values[f.contracts.hedge.address].pool=address(99);}],
])test(`rejects ${label} even with a genuine vault address`,async()=>{const f=fixture(true);mutate(f);await assert.rejects(verifyManifestOnProvider(f.selection(),f.provider));});

test('a factory signer snapshot survives rotation without taking over any local keeper setting', async () => {
 const f = fixture();
 for (const snapshot of [ethers.ZeroAddress, address(100), address(101)]) {
  f.m.publicEnv.BOT_ADDRESS = snapshot;
  const local = {REGISTRY_ADDRESS: address(1), BOT_ADDRESS: address(88)};
  const selected = validateManifest(f.m, local);
  assert.equal(selected.env.BOT_ADDRESS, undefined);
  assert.equal(Object.assign({}, local, selected.env).BOT_ADDRESS, address(88));
  assert.match(await verifyManifestOnProvider(selected, f.provider), /^0x/);
 }
 f.m.publicEnv.BOT_ADDRESS = 'unverified signer';
 assert.throws(f.selection, /Invalid company signer snapshot/);
 f.m.publicEnv.BOT_ADDRESS = address(100);
 f.m.publicEnv.KEEPER_PRIVATE_KEY = 'unexpected';
 assert.throws(f.selection, /may not control/);
});

test('routing metadata is authenticated but a Safe-adjustable cap snapshot cannot disable a keeper',async()=>{
 const f=fixture();f.m.publicEnv.MAX_POOL_TVL_USD='7500000';
 assert.match(await verifyManifestOnProvider(f.selection(),f.provider),/^0x/);
 f.m.publicEnv.POOL_VELORA_API_URL='https://malicious.invalid';assert.throws(f.selection,/may not control/);delete f.m.publicEnv.POOL_VELORA_API_URL;
 f.m.publicEnv.SWAP_CURVE_POOL=address(99);
 // The fixture deliberately has no matching on-chain routing getter: accepting
 // only the manifest field without a real read would incorrectly pass here.
 await assert.rejects(verifyManifestOnProvider(f.selection(),f.provider));
 f.m.publicEnv.MAX_POOL_TVL_USD='0';assert.throws(f.selection,/admission snapshot/);
});

function companyFixture(){
 const f=fixture();f.m.origin='company';f.m.companyInstallationHash=hash(500);
 f.m.instanceId=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['string','uint256','address'],['company-manual',42161,f.contracts.vault.address]));
 for(const c of Object.values(f.contracts).filter(Boolean))c.codeHash=ethers.keccak256('0x6000');
 f.provider.getCode=async()=> '0x6000';
 f.add(address(1),['function deploymentChainId() view returns(uint256)','function owner() view returns(address)','function isDepositorVotingPool(address,address,address,bytes32) view returns(bool)'],{deploymentChainId:42161n,owner:address(50),isDepositorVotingPool:true});
 f.add(address(50),['function companyInstalled(address) view returns(bool)','function companyInstallationHash(address) view returns(bytes32)'],{companyInstalled:true,companyInstallationHash:hash(500)});
 f.add(f.contracts.engine.address,['function profile() view returns(uint8)'],{profile:0});
 return f;
}
test('company descriptor uses the frozen Governor receipt without catalogue admission',async()=>{
 const f=companyFixture();assert.match(await verifyManifestOnProvider(f.selection(),f.provider),/^0x/);
 assert.throws(()=>validateManifest({...f.m,origin:'unknown'},{REGISTRY_ADDRESS:address(1)}),/origin/);
 assert.throws(()=>validateManifest({...f.m,companyInstallationHash:hash(0)},{REGISTRY_ADDRESS:address(1)}),/installation/);
});
function remoteCompany(chain=8453){
 const f=companyFixture(),vault=f.contracts.vault.address;
 const encode=(types,values)=>ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(types,values));
 f.m.chainId=chain;
 f.m.instanceId=encode(['string','uint256','address'],['company-manual',chain,vault]);
 const canonical=encode(['uint256','address','bytes32'],[chain,vault,f.m.instanceId]);
 f.values[address(1)].deploymentChainId=BigInt(chain);
 const abi=['function sourceChainId() view returns(uint256)','function installationSealed() view returns(bool)',
  'function registry() view returns(address)','function poolVault(bytes32) view returns(address)',
  'function companyInstalled(address) view returns(bool)','function companyInstallationHash(bytes32) view returns(bytes32)'];
 f.authority={sourceChainId:42161n,installationSealed:true,registry:address(1),poolVault:vault,companyInstalled:true,companyInstallationHash:hash(500)};
 f.add(address(50),abi,f.authority);
 const call=f.provider.call,i=new ethers.Interface(abi);
 f.provider.call=async tx=>{
  if(tx.to===address(50)){
   const {name,args}=i.parseTransaction(tx);
   if(name==='poolVault'||name==='companyInstallationHash')assert.equal(args[0],canonical);
   if(name==='companyInstalled')assert.equal(args[0],vault);
  }
  return call(tx);
 };
 return f;
}
for(const chain of [8453,999])test('company receipt uses canonical ID on remote chain '+chain,async()=>{
 const f=remoteCompany(chain);await verifyManifestOnProvider(f.selection(),f.provider);
});
for(const [field,value] of Object.entries({sourceChainId:8453n,installationSealed:false,registry:address(4),
 poolVault:address(99),companyInstalled:false,companyInstallationHash:hash(0)})){
 test('remote company receipt rejects wrong '+field,async()=>{
  const f=remoteCompany();f.authority[field]=value;
  await assert.rejects(verifyManifestOnProvider(f.selection(),f.provider),/company/i);
 });
}
test('company receipt rejects a substituted instance or registry chain',async()=>{
 const f=remoteCompany();f.m.instanceId=hash(40);
 await assert.rejects(verifyManifestOnProvider(f.selection(),f.provider),/instance/);
 const g=remoteCompany();g.values[address(1)].deploymentChainId=42161n;
 await assert.rejects(verifyManifestOnProvider(g.selection(),g.provider),/chain/);
});
for(const change of [f=>{f.values[address(50)].companyInstalled=false;},f=>{f.values[address(50)].companyInstallationHash=hash(501);},f=>{f.values[f.contracts.engine.address].profile=2;},f=>{f.contracts.module.codeHash=hash(2);},f=>{f.values[address(1)].isDepositorVotingPool=false;}])test('company descriptor rejects missing receipt, substituted runtime, profile or Registry',async()=>{const f=companyFixture();change(f);await assert.rejects(verifyManifestOnProvider(f.selection(),f.provider));});

test('only a completed 48h rotation on the original validator explains a changed router',async()=>{
 const f=fixture(),gate=address(123),moduleAddress=ethers.getCreateAddress({from:gate,nonce:1});
 f.values[f.contracts.rangeManager.address].swapRouter=address(90);
 f.add(f.contracts.pause.address,['function marketRiskGate() view returns(address)'],{marketRiskGate:gate});
 f.add(gate,['function dependencyRotation() view returns(address)'],{dependencyRotation:moduleAddress});
 f.add(moduleAddress,['function validator() view returns(address)','function NOTICE() view returns(uint64)','function changes(address,uint8) view returns(address,address)'],{validator:gate,NOTICE:172800,changes:[address(35),address(90)]});
 assert.match(await verifyManifestOnProvider(f.selection(),f.provider),/SWAP_ROUTER_ADDRESS=/);
 for(const invalid of [{NOTICE:0},{validator:address(8)},{changes:[address(35),address(89)]},{changes:[address(33),address(90)]}]){
  const before=f.values[moduleAddress];f.values[moduleAddress]={...before,...invalid};
  await assert.rejects(verifyManifestOnProvider(f.selection(),f.provider),/SWAP_ROUTER_ADDRESS/);
  f.values[moduleAddress]=before;
 }
});

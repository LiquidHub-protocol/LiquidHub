'use strict';
const fs=require('node:fs'),path=require('node:path');const{ethers}=require('../contract_commands');
const{discoverLibraries,selectRuntimeLayout}=require('./runtime-layout');
const {liquidityRoutesToEnv}=require('../../../liquidity-configuration');
const toJson=value=>JSON.parse(JSON.stringify(value,(_,v)=>typeof v==='bigint'?v.toString():v));
const names={vault:'MultiUserVault',rangeManager:'RangeManager',engine:'RangeStrategyEngine',module:'SecureBotModule',treasury:'Treasury',pause:'PauseController',hedge:'AaveHedgeManager',rebate:'GovernanceFeeRebate'};
function strategyProfile(value){const raw=String(value);const result=/^[012]$/.test(raw)?['EXPOSED','DELTA_NEUTRAL','STABLE'][Number(raw)]:raw==='DN'?'DELTA_NEUTRAL':raw;if(!['EXPOSED','DELTA_NEUTRAL','STABLE'].includes(result))throw Error('Unknown strategy profile');return result;}
function publicEnvironment(c,s,b,chainId,strategy){const env={CHAINID:String(chainId),CHAIN_ID:String(chainId),STRATEGY_PROFILE:strategyProfile(c.profile),POOL_TYPE:({EXPOSED:'exposed',DELTA_NEUTRAL:'deltaneutral',STABLE:'stable'})[strategyProfile(c.profile)],VAULT_ADDRESS:s.vault,RANGEMANAGER_ADDRESS:s.rangeManager,RANGE_STRATEGY_ENGINE_ADDRESS:s.engine,SAFE_MODULE_ADDRESS:s.module,TREASURY_ADDRESS:b.treasury,PAUSE_CONTROLLER_ADDRESS:s.pause,GOVERNANCE_FEE_REBATE_ADDRESS:s.rebate,REGISTRY_ADDRESS:b.registry,POOL_ADDRESS:c.dexPool,POSITION_MANAGER_ADDRESS:b.positionManager,FACTORY_ADDRESS:b.uniswapFactory,SWAP_ROUTER_ADDRESS:b.swapRouter,TOKEN0_ADDRESS:c.token0,TOKEN1_ADDRESS:c.token1,TOKEN0_DECIMALS:String(c.decimals0),TOKEN1_DECIMALS:String(c.decimals1),TOKEN0_ORACLE_ADDRESS:c.feed0,TOKEN1_ORACLE_ADDRESS:c.feed1,NATIVE_ORACLE_ADDRESS:b.nativeUsdFeed,TREASURY_USDC_ADDRESS:b.settlementUsdc,FEE:String(c.fee),TAUX_PRELEV_BPS:String(c.commissionBps)};
 Object.assign(env,liquidityRoutesToEnv(c.liquidityRoutes));
 if(c.maxPoolTvlUsd!==undefined)env.MAX_POOL_TVL_USD=String(c.maxPoolTvlUsd);
 if(s.hedge!==ethers.ZeroAddress){env.AAVE_HEDGE_MANAGER_ADDRESS=s.hedge;env.HEDGE_MANAGER_ADDRESS=s.hedge;env.AAVE_POOL_ADDRESS=c.aavePool;env.VARIABLE_DEBT_TOKEN0_ADDRESS=c.variableDebtVolatile;}
 for(const[name,value]of Object.entries(strategy))env['STRATEGY_'+name.replace(/([a-z0-9])([A-Z])/g,'$1_$2').toUpperCase()]=String(value);
 return env;}
function materialize(type,value){if(type.baseType==='array')return Array.from(value,item=>materialize(type.arrayChildren,item));if(type.baseType==='tuple')return Object.fromEntries(type.components.map((field,index)=>[field.name,materialize(field,value[index])]));return value;}
function decodeTuple(paramType,raw){return materialize(paramType,ethers.AbiCoder.defaultAbiCoder().decode([paramType],raw)[0]);}
function loadPoolAbis(root,profile){const file=path.join(root,'pool-abis.json');const result=JSON.parse(fs.readFileSync(file,'utf8'));const variant=profile===1?'DN':'Standard';if(!result[variant])throw new Error('Native ABIs not exported');return result[variant];}
async function exportPool(instanceId,manifest,provider,root=path.resolve(__dirname,'..'),options={}){
 const governorAbis=JSON.parse(fs.readFileSync(path.resolve(root,'../../governance/ARB/abi.json'),'utf8'));
 const factoryAbis=JSON.parse(fs.readFileSync(path.join(root,'abi.json'),'utf8'));
 if((await provider.getNetwork()).chainId!==BigInt(manifest.chainId))throw new Error('Wrong chain');
 const reference=await provider.getBlock(options.blockTag??'latest');
 if(!reference?.hash||!Number.isSafeInteger(reference.number))throw new Error('Canonical reference block unavailable');
 const at={blockTag:reference.number};const codeAt=address=>provider.getCode(address,reference.number);
 const catalogue=new ethers.Contract(manifest.contracts.catalogue.address,governorAbis.PoolCatalogue,provider);
 const auth=await catalogue.authorization(instanceId,at);if(Number(auth.state)!==3)throw new Error('Only activated pool instances can be exported');
 const model=(await catalogue.model(auth.request.modelId,at))[0];
 if(!ethers.isHexString(model.protocolId,32)||model.protocolId===ethers.ZeroHash)throw new Error('Missing received DEX identity');
 const factory=new ethers.Contract(model.factory,factoryAbis.ApprovedPoolFactory,provider);
 if(ethers.keccak256(await codeAt(model.factory)).toLowerCase()!==String(model.factoryCodeHash).toLowerCase())throw new Error('Factory runtime differs from its received model');
 if(await new ethers.Contract(model.factory,['function familyVersion() view returns(bytes32)'],provider).familyVersion(at)!==ethers.id('LIQUIDHUB_NATIVE_V3_FACTORY_V1'))throw new Error('Unsupported received execution family; use its published adapter');
 const installer=await factory.installers(instanceId,at);
 const workspace=new ethers.Contract(installer,factoryAbis.PoolSuiteInstaller,provider);
 const raw=await workspace.configuration(at);
 if(ethers.keccak256(raw)!==auth.request.configurationHash)throw new Error('Configuration does not match decision');
 const received=await catalogue.configuration(auth.request.configurationHash,at);if(received!==raw)throw new Error('Missing canonical public configuration');
 const v=new ethers.Contract(model.validator,factoryAbis.UniswapV3SuiteValidator,provider);
 const b=(await v.chainBindings(at)).toObject(true);const suite=(await workspace.suite(at)).toObject(true);
 if(suite.vault.toLowerCase()!==auth.vault.toLowerCase()||!await factory.verifyInstallation(instanceId,suite.vault,auth.request.installationHash,at))throw new Error('Unverified native suite');
 const configType=new ethers.Interface(factoryAbis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
 const c=decodeTuple(configType,raw);const profile=Number(model.profile);const poolAbis=loadPoolAbis(root,profile);
 const cfgType=new ethers.Interface(poolAbis.engine).deploy.inputs[4];const strategy=decodeTuple(cfgType,c.strategyConfig);
 const contracts={},runtimes={};
 for(const[kind,name]of Object.entries(names)){
  const address=kind==='treasury'?b.treasury:suite[kind];if(kind==='hedge'&&profile!==1){contracts.hedge=null;continue;}
  const abi=poolAbis[kind];if(!Array.isArray(abi)||!ethers.isAddress(address))throw new Error(`Missing ${name} ABI/binding`);
  const runtime=await codeAt(address);if(runtime==='0x')throw new Error(`Missing ${name} runtime`);
  runtimes[address.toLowerCase()]=runtime;
  contracts[kind]={address,abi,codeHash:ethers.keccak256(runtime)};
 }
 const variant=profile===1?'DN':'Standard'; // EXPOSED and STABLE share the native factory template.
 const layouts=['pool-layout.json','pool-layout.previous.json'].map(file=>{
  const received=JSON.parse(fs.readFileSync(path.join(root,file),'utf8'));
  if(received.schema!=='liquidhub.pool-runtime-layout.v1'||received.schemaVersion!==1||!received[variant])throw new Error('Missing received native runtime layout');
  return received[variant];
 });
 const layout=selectRuntimeLayout(layouts,contracts,runtimes);
 const libraries=await discoverLibraries({contracts,layout,provider,blockTag:reference.number,runtimes});
 // Admission is mutable by the Safe; export the observed cap, not just the original proposal.
 let currentCap=c.maxPoolTvlUsd;
 if(currentCap!==undefined){
  const controller=new ethers.Contract(suite.pause,poolAbis.pause,provider);
  currentCap=await controller.maxPoolTvlUsd(at);
 }
 // The proposal commits the bootstrap signer. Every module version exposes the active signer at this block.
 const botSigner=await new ethers.Contract(suite.module,poolAbis.module,provider).botAddress(at);
 const installerRuntime=await codeAt(installer);
 const installationContract=installationBinding(installer,installerRuntime);
 const registry=new ethers.Contract(b.registry,['function isDepositorVotingPool(address,address,address,bytes32) view returns(bool)'],provider);
 if(!await registry.isDepositorVotingPool(suite.vault,suite.engine,suite.hedge,auth.request.modelId,at))throw new Error('Instance not in trusted registry');
 // Every read is pinned to one block; a reorg during the export fails rather
 // than combining constructor data, receipts and code from different histories.
 if((await provider.getBlock(reference.number))?.hash!==reference.hash)throw new Error('Canonical reference changed during export');
 return toJson({schema:'liquidhub.public-pool.v1',schemaVersion:1,chainId:manifest.chainId,modelId:auth.request.modelId,
  profile:['EXPOSED','DN','STABLE'][profile],instanceId,configurationHash:auth.request.configurationHash,
  observedBlock:reference.number,observedBlockHash:reference.hash,rawConfiguration:raw,authorTerms:require('../contract_commands').readAuthorTerms(raw),configuration:c,strategyConfig:strategy,
  chainBindings:b,contracts,libraries,installationContract,publicEnv:{BOT_ADDRESS:botSigner,...publicEnvironment({...c,maxPoolTvlUsd:currentCap,profile:['EXPOSED','DN','STABLE'][profile]},suite,b,manifest.chainId,strategy)}});
}
function installationBinding(address,runtime){if(!ethers.isAddress(address)||address===ethers.ZeroAddress||!ethers.isHexString(runtime)||runtime==='0x')throw new Error('Installer runtime missing');return{name:'PoolSuiteInstaller',address:ethers.getAddress(address),codeHash:ethers.keccak256(runtime)};}
async function main(argv=process.argv.slice(2),env=process.env){const o={};for(let i=0;i<argv.length;i+=2)o[argv[i].replace(/^--/,'')]=argv[i+1];if(!o.instance||!o.output)throw new Error('instance/output required');const m=JSON.parse(fs.readFileSync(o.manifest||env.GOVERNANCE_MANIFEST,'utf8'));const p=new ethers.JsonRpcProvider(env.GOVERNANCE_RPC_URL);const result=await exportPool(o.instance,m,p);fs.writeFileSync(o.output,JSON.stringify(result,null,2)+'\n');}
if(require.main===module)main().catch(()=>{process.stderr.write('Public pool export failed: verify activation, canonical manifest, ABIs and RPC. No credentials are logged.\n');process.exitCode=1;});module.exports={publicEnvironment,decodeTuple,exportPool,installationBinding};

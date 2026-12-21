'use strict';
const fs=require('node:fs');const path=require('node:path');const {createRequire}=require('node:module');
let ethers;try{ethers=require('ethers');}catch{const calibration=path.join(__dirname,'../../../calibration/package.json');ethers=createRequire(fs.existsSync(calibration)?calibration:path.join(__dirname,'../../../package.json'))('ethers');}
const CONTRACTS={factory:'ApprovedPoolFactory',validator:'UniswapV3SuiteValidator',marketRisk:'UniswapV3MarketRisk'};
const COMMANDS=Object.freeze({'keeper/attest':['factory','attestKeeper'],'keeper/observation':['factory','keeperObservation'],'start':['factory','start'],'advance':['factory','advance'],'finish':['factory','finish'],'installer':['factory','installers'],'installation/digest':['factory','installationDigest'],'source/preparing':['factory','isPreparingSource'],'source/actors':['factory','sourceActors'],'source/rebate':['factory','sourceRebate'],'source/asset':['factory','sourceAsset'],'source/limits':['factory','sourceAssetLimits'],'validate-config':['validator','validateConfiguration'],'capacity':['marketRisk','capacity'],'qualify-external-route':['validator','setExternalRouteEnvelope'],'nominate-company-runner':['validator','nominateCompanyRunner'],'accept-company-runner':['validator','acceptCompanyRunner']});
const VENUE_FIELDS=['curve','fluid','augustus','executor','executor2','executor3','executor4','hedgeBridgeToken'];
function venueIdentity(config,chainId){
 if(!Number.isSafeInteger(Number(chainId))||Number(chainId)<=0||!ethers.isAddress(config.token0)||!ethers.isAddress(config.token1))throw new Error('Invalid venue chain or pair');
 const venues=Object.fromEntries(VENUE_FIELDS.map(field=>[field,ethers.ZeroAddress]));
 if(config.liquidityRoutes&&config.liquidityRoutes!=='0x'){
  const {LIQUIDITY_ROUTES_TYPE}=require('../../liquidity-configuration');
  const routes=ethers.AbiCoder.defaultAbiCoder().decode([LIQUIDITY_ROUTES_TYPE],config.liquidityRoutes)[0];
  for(const field of VENUE_FIELDS)venues[field]=ethers.getAddress(routes[field]);
 }
 const selected=VENUE_FIELDS.some(field=>venues[field]!==ethers.ZeroAddress);
 const leaf=selected?ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(
  ['string','uint256','address','address',...VENUE_FIELDS.map(()=> 'address')],
  ['LIQUIDHUB_EXTERNAL_VENUES_V1',chainId,config.token0,config.token1,...VENUE_FIELDS.map(field=>venues[field])]
 )):ethers.ZeroHash;
 return{leaf,chainId:Number(chainId),token0:ethers.getAddress(config.token0),token1:ethers.getAddress(config.token1),venues};
}
function tupleType(abis){return new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];}
const AUTHOR_MARKER = ethers.id('LIQUIDHUB_POOL_AUTHOR_V1');
function readAuthorTerms(raw) {
 const bytes = ethers.getBytes(raw);
 if (bytes.length < 128 || ethers.hexlify(bytes.slice(-32)) !== AUTHOR_MARKER) return null;
 const [beneficiary,keeper,nativeGasBudget] = ethers.AbiCoder.defaultAbiCoder().decode(['address','address','uint256'], bytes.slice(-128,-32));
 if (beneficiary === ethers.ZeroAddress || keeper === ethers.ZeroAddress || !nativeGasBudget) throw Error('Incomplete pool author terms');
 return {beneficiary,keeper,nativeGasBudget:nativeGasBudget.toString()};
}
function commissionBps(value) {
 if (!['string','number','bigint'].includes(typeof value) || !/^\d+$/.test(String(value)) ||
     !Number.isSafeInteger(Number(value)) || Number(value)<1000 || Number(value)>2000)
   throw Error('Protocol commission must be a whole number from 1000 to 2000 bps');
 return Number(value);
}
function economicHash(chainId, bindings, config) {
 return ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(
   ['string','uint256','address','address','uint16','uint16','uint16','uint16','uint16','uint16','uint32','uint64'],
   ['LIQUIDHUB_ECONOMICS_V4',chainId,bindings.founder,bindings.treasury,1000,2000,200,100,300,
     config.hedgeCriticalBps,config.hedgeAdjustCooldown,config.maxPoolTvlUsd]));
}
function encodeConfiguration(config,abis) {
 config = {liquidityRoutes:'0x',maxPoolTvlUsd:5000000,...config,commissionBps:commissionBps(config.commissionBps === undefined ? 1000 : config.commissionBps)};
 const coder = ethers.AbiCoder.defaultAbiCoder();
 let configuration = coder.encode([tupleType(abis)],[config]);
 if (config.authorTerms) {
  const {beneficiary,keeper,nativeGasBudget} = config.authorTerms;
  if (config.botOperator !== ethers.ZeroAddress) throw Error('Member pools start with no privileged bot signer');
  const tail = coder.encode(['address','address','uint256','bytes32'],[beneficiary,keeper,nativeGasBudget,AUTHOR_MARKER]);
  configuration = ethers.concat([configuration,tail]);
  readAuthorTerms(configuration);
 }
 return {configuration,configurationHash:ethers.keccak256(configuration)};
}
// A new-chain model commits to the received candidate IDs. Publishing these bytes is permissionless.
function prepareNetworkPoolPlan(plan) {
 const names=['sourceModel','network','economicHash','receiverCandidate','targetTemplateRoot','verifierCandidate','policyCandidate'];
 const chain=BigInt(plan.chainId);
 if(chain<=0n||names.some(key=>!ethers.isHexString(plan[key],32))||
   names.slice(0,5).some(key=>plan[key]===ethers.ZeroHash)||
   ['targetFactory','targetValidator','settlementUsdc'].some(key=>!ethers.isAddress(plan[key])||addressEqual(plan[key],ethers.ZeroAddress))||
   addressEqual(plan.targetFactory,plan.targetValidator))throw Error('Invalid network pool plan');
 const coder=ethers.AbiCoder.defaultAbiCoder();
 const encoded=coder.encode(['bytes32','bytes32','uint256','bytes32','bytes32','bytes32','bytes32','bytes32','bytes32','address','address','address'],
   [ethers.id('LIQUIDHUB_POOL_NETWORK_PLAN_V2'),plan.sourceModel,chain,plan.network,plan.economicHash,
    plan.receiverCandidate,plan.verifierCandidate,plan.policyCandidate,plan.targetTemplateRoot,plan.targetFactory,plan.targetValidator,plan.settlementUsdc]);
 return {schema:'liquidhub.network-pool-plan.v2',modelId:ethers.keccak256(encoded),configuration:encoded,
   publication:{method:'publishConfiguration',args:[encoded]}};
}
const SUITE_ROLES=['pause','vault','rangeManager','hedge','engine','module','rebate'];
const SUITE_ABI='tuple('+SUITE_ROLES.map(role=>'address '+role).join(',')+')';
const layoutPortAbi=['function predictInstallation(bytes32,address,address,bytes32,uint8,bytes) view returns(address installer,'+SUITE_ABI+' suite)',
 'function dossierTerms(uint256,address,address,address,uint8,bytes) view returns(bool,bytes32,bytes32)'];
const publicationAbi='tuple(bytes32 modelId,uint256 chainId,bytes32 protocolId,address factory,bytes32 factoryCodeHash,address validator,bytes32 validatorCodeHash,bytes32 templateRoot,bytes32 economicHash,bytes32 configurationDomain,bytes32 technicalFingerprint,bytes32 auditDigest,uint8 profile)';
const bytesEqual=(a,b)=>typeof a==='string'&&typeof b==='string'&&a.toLowerCase()===b.toLowerCase();
const addressEqual=(a,b)=>ethers.isAddress(a)&&ethers.isAddress(b)&&ethers.getAddress(a)===ethers.getAddress(b);
function installationDigest(chain,factory,id,configurationHash,suite){
 return ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['uint256','address','bytes32','bytes32',SUITE_ABI],[chain,factory,id,configurationHash,suite]));
}
function selectInstallerPort(model){
 if(model.installerPort===undefined && Number(model.chainId)!==42161 && model.protocolId.toLowerCase()!==ethers.encodeBytes32String('UNISWAP_V3'))
  throw Error('Declare the received installerPort for this remote family (zero for the native layout)');
 if(model.installerPort===undefined || addressEqual(model.installerPort,ethers.ZeroAddress))return undefined;
 if(!ethers.isAddress(model.installerPort)||!ethers.isHexString(model.installerPortCodeHash,32)||model.installerPortCodeHash===ethers.ZeroHash)throw Error('Missing pinned installer port address or runtime hash');
 return ethers.getAddress(model.installerPort);
}
function readCapturedLayout(layout,config,model,factory,validator,encoded,port){
 if(!layout||layout.schema!=='liquidhub.installation-layout.v1'||!addressEqual(layout.port,port)||!bytesEqual(layout.portCodeHash,model.installerPortCodeHash)
  ||!bytesEqual(layout.instanceId,config.instanceId)||!bytesEqual(layout.modelId,config.modelId)||!bytesEqual(layout.configurationHash,encoded.configurationHash)
  ||!bytesEqual(layout.templateRoot,model.templateRoot)||Number(layout.chainId)!==Number(model.chainId)||Number(layout.profile)!==Number(model.profile)
  ||!addressEqual(layout.factory,factory)||!addressEqual(layout.validator,validator)||!ethers.isAddress(layout.installer)||addressEqual(layout.installer,ethers.ZeroAddress)
  ||!ethers.isAddress(layout.catalogue)||addressEqual(layout.catalogue,ethers.ZeroAddress)||!ethers.isAddress(layout.mirror)
  ||!Number.isSafeInteger(layout.blockNumber)||layout.blockNumber<1||!ethers.isHexString(layout.blockHash,32)||layout.blockHash===ethers.ZeroHash)throw Error('Missing or mismatched captured installer layout');
 if(layout.phase==='network-plan'){
  if(!model.networkPlan||!addressEqual(layout.mirror,ethers.ZeroAddress)||!bytesEqual(prepareNetworkPoolPlan(model.networkPlan).modelId,config.modelId))throw Error('Unbound initial network layout');
 }else if(layout.phase!=='admitted-mirror'||addressEqual(layout.mirror,ethers.ZeroAddress))throw Error('Missing admitted family mirror');
 const installer=ethers.getAddress(layout.installer);
 const suite=Object.fromEntries(SUITE_ROLES.map(role=>[role,ethers.getAddress(layout.suite[role])]));
 const used=new Set([installer]);
 for(const role of SUITE_ROLES){
  if(role==='hedge'&&Number(model.profile)!==1){if(suite.hedge!==ethers.ZeroAddress)throw Error('Unexpected hedge in captured layout');continue;}
  if(suite[role]===ethers.ZeroAddress||used.has(suite[role]))throw Error('Missing or duplicate captured suite role');
  used.add(suite[role]);
 }
 if(!bytesEqual(layout.installationHash,installationDigest(model.chainId,factory,config.instanceId,encoded.configurationHash,suite)))throw Error('Captured suite digest mismatch');
 return {installer,suite};
}
async function receiveNetworkPlanPort(provider,at,catalogue,config,model,factory,validator){
 const plan=model.networkPlan;
 if(!plan||!bytesEqual(prepareNetworkPoolPlan(plan).modelId,config.modelId)||Number(plan.chainId)!==Number(model.chainId)||
  !addressEqual(plan.targetFactory,factory)||!addressEqual(plan.targetValidator,validator)||
  !bytesEqual(plan.targetTemplateRoot,model.templateRoot)||!bytesEqual(plan.economicHash,model.economicHash))throw Error('Missing exact initial network pool plan');
 const [source,active]=await catalogue.model(plan.sourceModel,at);
 if(!active||!bytesEqual(source.modelId,plan.sourceModel)||source.chainId===BigInt(plan.chainId)||Number(source.profile)!==Number(model.profile)||
  !bytesEqual(source.protocolId,model.protocolId)||await catalogue.protectedNow(plan.sourceModel,at)||await catalogue.isQuarantined(plan.sourceModel,at))throw Error('Unreceived initial DEX source family');
 const directory=new ethers.Contract(await catalogue.admissionRegistry(at),['function networkAdmissions() view returns(address)','function founder() view returns(address)',
  'function protectedTemplates(bytes32) view returns(bool)','function chains(uint256) view returns(address,address,bytes32,address,bytes32)'],provider);
 const [chain,networkAdmissions]=await Promise.all([directory.chains(model.chainId,at),directory.networkAdmissions(at)]);
 if(addressEqual(chain[0],ethers.ZeroAddress)||!bytesEqual(chain[2],plan.network))throw Error('Network plan disagrees with its registered Safe or network');
 if(!bytesEqual(source.templateRoot,model.templateRoot)&&!(await directory.protectedTemplates(source.templateRoot,at)&&await directory.protectedTemplates(model.templateRoot,at)))throw Error('Unreceived portable template');
 if(!bytesEqual(ethers.keccak256(await provider.getCode(source.factory,at.blockTag)),source.factoryCodeHash)
  ||!bytesEqual(ethers.keccak256(await provider.getCode(source.validator,at.blockTag)),source.validatorCodeHash))throw Error('Initial source model runtime mismatch');
 const module=new ethers.Contract(networkAdmissions,['function mirrorDeployer() view returns(address)'],provider);
 const deployer=new ethers.Contract(await module.mirrorDeployer(at),['function companyPolicy() view returns(address)'],provider);
 const policy=new ethers.Contract(await deployer.companyPolicy(at),['function installerPorts(bytes32) view returns(address,bytes32)'],provider);
 const [port,codeHash]=await policy.installerPorts(model.protocolId,at);
 return [port,codeHash,await directory.founder(at),chain[1]];
}
// Pin every RPC read to one Arbitrum block. Before the first mirror, use the
// source model and its published port; after admission corroborate the mirror.
async function captureInstallationLayout(provider,blockNumber,catalogueAddress,config,model,factory,validator,abis,prior){
 if(!Number.isSafeInteger(blockNumber)||blockNumber<1||!ethers.isAddress(catalogueAddress)||addressEqual(catalogueAddress,ethers.ZeroAddress)||(await provider.getNetwork()).chainId!==42161n)throw Error('Use the Arbitrum catalogue and an explicit Arbitrum block number');
 const block=await provider.getBlock(blockNumber);if(!block?.hash)throw Error('Missing Arbitrum block');
 const at={blockTag:blockNumber}, encoded=encodeConfiguration(config,abis);
 const catalogue=new ethers.Contract(catalogueAddress,['function model(bytes32) view returns('+publicationAbi+',bool,uint64)',
  'function admissionRegistry() view returns(address)','function protectedNow(bytes32) view returns(bool)','function isQuarantined(bytes32) view returns(bool)'],provider);
 const [publication,active]=await catalogue.model(config.modelId,at);
 let port,portCodeHash,mirror,founder,treasury;
 if(active){
  if(!addressEqual(publication.factory,publication.validator)||!bytesEqual(publication.modelId,config.modelId)||publication.chainId!==BigInt(model.chainId)
   ||!bytesEqual(publication.templateRoot,model.templateRoot)||Number(publication.profile)!==Number(model.profile)||!bytesEqual(publication.protocolId,model.protocolId)
   ||!bytesEqual(publication.economicHash,model.economicHash)||!bytesEqual(ethers.keccak256(await provider.getCode(publication.factory,blockNumber)),publication.factoryCodeHash))throw Error('Unreceived factory mirror');
  mirror=new ethers.Contract(publication.factory,['function installerPort() view returns(address)','function installerPortCodeHash() view returns(bytes32)',
   'function remoteModel(bytes32) view returns('+publicationAbi+')','function dossierConfigurationValid(bytes,uint8) view returns(bool)',
   'function previewInstallationHash(bytes32,address,bytes32,uint8,bytes) view returns(bytes32)'],provider);
  let remote;[port,portCodeHash,remote]=await Promise.all([mirror.installerPort(at),mirror.installerPortCodeHash(at),mirror.remoteModel(config.modelId,at)]);
  if(!addressEqual(remote.factory,factory)||!addressEqual(remote.validator,validator))throw Error('Source factory or validator mismatch');
 } else {
  if(!bytesEqual(publication.modelId,ethers.ZeroHash))throw Error('The received target model is inactive');
  [port,portCodeHash,founder,treasury]=await receiveNetworkPlanPort(provider,at,catalogue,config,model,factory,validator);
 }
 if(!addressEqual(port,selectInstallerPort(model))||!bytesEqual(portCodeHash,model.installerPortCodeHash)||
  !bytesEqual(ethers.keccak256(await provider.getCode(port,blockNumber)),portCodeHash))throw Error('Installer port or Source binding mismatch');
 const args=[config.instanceId,factory,validator,model.templateRoot,model.profile,encoded.configuration];
 const receivedPort=new ethers.Contract(port,layoutPortAbi,provider);
 if(mirror){
  if(!await mirror.dossierConfigurationValid(encoded.configuration,model.profile,at))throw Error('Received family rejected the dossier terms');
 }else{
  const [valid,economics]=await receivedPort.dossierTerms(model.chainId,founder,treasury,model.networkPlan.settlementUsdc,model.profile,encoded.configuration,at);
  if(!valid||!bytesEqual(economics,model.economicHash))throw Error('Received family rejected the dossier terms');
 }
 const prediction=await receivedPort.predictInstallation(...args,at);
 const suite=Object.fromEntries(SUITE_ROLES.map(role=>[role,prediction.suite[role]]));
 const installationHash=mirror?await mirror.previewInstallationHash(config.instanceId,publication.validator,model.templateRoot,model.profile,encoded.configuration,at)
  :installationDigest(model.chainId,factory,config.instanceId,encoded.configurationHash,suite);
 const layout={schema:'liquidhub.installation-layout.v1',phase:mirror?'admitted-mirror':'network-plan',catalogue:catalogueAddress,mirror:mirror?publication.factory:ethers.ZeroAddress,blockNumber,blockHash:block.hash,chainId:Number(model.chainId),profile:Number(model.profile),templateRoot:model.templateRoot,
  instanceId:config.instanceId,modelId:config.modelId,configurationHash:encoded.configurationHash,factory,validator,port,portCodeHash,installer:prediction.installer,suite,installationHash};
 readCapturedLayout(layout,config,model,factory,validator,encoded,port);
 if(prior){
  readCapturedLayout(prior,config,model,factory,validator,encoded,port);
  if(!mirror||prior.phase!=='network-plan'||!addressEqual(prior.catalogue,catalogueAddress)||!addressEqual(prior.installer,layout.installer)||
   !bytesEqual(prior.installationHash,layout.installationHash))throw Error('Admitted mirror differs from the initial network capture');
 }
 if((await provider.getBlock(blockNumber))?.hash!==block.hash)throw Error('Arbitrum block changed during capture');
 return layout;
}
function prepareInstance(config,model,factory,validator,installerCreationCode,abis,layout){
 if(!ethers.isHexString(model.protocolId,32)||model.protocolId===ethers.ZeroHash)throw new Error('Missing received DEX identity');
 const encoded=encodeConfiguration(config,abis);const p=Number(model.profile);if(![0,1,2].includes(p)||!ethers.isAddress(factory)||!ethers.isAddress(validator))throw new Error('Invalid received model');
 if(Number(config.fee)>(p===0?3000:1000)||Number(config.fee)<=0)throw new Error('Fee exceeds profile limit');
 const port=selectInstallerPort(model);
 if(!port&&(model.networkPlan||model.chainBindings)){
  const bindings=model.chainBindings;
  if(!bindings||![bindings.founder,bindings.treasury].every(a=>ethers.isAddress(a)&&!addressEqual(a,ethers.ZeroAddress)))throw Error('Missing received founder and Treasury bindings');
  const terms=economicHash(model.chainId,bindings,config);
  if(!bytesEqual(terms,model.economicHash)||(model.networkPlan&&!addressEqual(bindings.settlementUsdc,model.networkPlan.settlementUsdc)))
   throw Error('The native pool terms differ from the received family');
 }
 let installer,suite;
 if(port)({installer,suite}=readCapturedLayout(layout,config,model,factory,validator,encoded,port));
 else{
  if(layout||!ethers.isHexString(installerCreationCode))throw Error('Unexpected layout or missing native installer bytecode');
  const ctor=ethers.AbiCoder.defaultAbiCoder().encode(['address','bytes32','uint8','bytes'],[validator,model.templateRoot,p,encoded.configuration]);
  installer=ethers.getCreate2Address(factory,config.instanceId,ethers.keccak256(ethers.concat([installerCreationCode,ctor])));
  const addr=n=>ethers.getCreateAddress({from:installer,nonce:n});const offset=p===1?1:0;
  suite={pause:addr(1),vault:addr(2),rangeManager:addr(3),hedge:offset?addr(4):ethers.ZeroAddress,engine:addr(4+offset),module:addr(5+offset),rebate:addr(6+offset)};
 }
 const installationHash=installationDigest(model.chainId,factory,config.instanceId,encoded.configurationHash,suite);
 const request={instanceId:config.instanceId,modelId:config.modelId,configurationHash:encoded.configurationHash,economicHash:model.economicHash,installationHash,evidenceDigest:config.calibrationDigest,chainId:model.chainId,dexFeePips:config.fee,rpcReportDigest:ethers.ZeroHash};
 const networkPlan=model.networkPlan?prepareNetworkPoolPlan(model.networkPlan):undefined;
 if(networkPlan && (networkPlan.modelId.toLowerCase()!==request.modelId.toLowerCase() ||
    !addressEqual(model.networkPlan.targetFactory,factory)||!addressEqual(model.networkPlan.targetValidator,validator)||
    BigInt(model.networkPlan.chainId)!==BigInt(request.chainId) ||
    model.networkPlan.economicHash.toLowerCase()!==model.economicHash.toLowerCase() ||
    model.networkPlan.targetTemplateRoot.toLowerCase()!==model.templateRoot.toLowerCase()))
   throw Error('The pool model, chain, economics or template differs from its network plan');
 const nativeDossier=!port&&Number(model.chainId)!==42161?require('./scripts/prepare-native-dossier.cjs').prepareSourceDossier(model.chainId,validator,encoded.configuration,p):undefined;
 const authorTerms=readAuthorTerms(encoded.configuration);
 const keeperAttestation=authorTerms ? {chainId:Number(model.chainId),from:authorTerms.keeper,to:factory,
  requiresRpcReport:true,value:'0'} : undefined;
 return{...encoded,...(authorTerms?{authorTerms,keeperAttestation}:{}),...(nativeDossier?{nativeDossier}:{}),...(port?{...(layout.phase==='admitted-mirror'?{catalogueFactory:layout.mirror,catalogueValidator:layout.mirror}:{}),installerLayout:{phase:layout.phase,port,portCodeHash:model.installerPortCodeHash,profile:p}}:{}),...(networkPlan?{networkPlan:networkPlan.configuration}:{}),factory,validator,installer,suite,request,dependencyApprovalArgs:[request.modelId,request.configurationHash]};
}
function withTemplate(prepared,template,model){
 const custom=Boolean(model.installerPort&&!addressEqual(model.installerPort,ethers.ZeroAddress));
 if(template.templateRoot!==model.templateRoot||Number(template.profile)!==Number(model.profile)||!Array.isArray(template.components)||
  (custom?template.components.length<1||template.components.length>255:template.components.length!==(Number(model.profile)===1?7:6)))throw new Error('Received template/model mismatch');
 const coder=ethers.AbiCoder.defaultAbiCoder();
 for(let index=0;index<template.components.length;index++){
  const c=template.components[index];if(c.index!==index||!ethers.isHexString(c.creationCode)||!Array.isArray(c.proof))throw new Error('Invalid component bundle');
  const schema=custom?c.argumentSchema:ethers.keccak256(coder.encode(['string','uint8','uint8'],['LIQUIDHUB_NATIVE_V3_CONSTRUCTOR_V1',Number(model.profile),index]));
  if(!ethers.isHexString(schema,32)||schema===ethers.ZeroHash)throw Error('Missing received component argument schema');
  let leaf=ethers.keccak256(coder.encode(['uint8','bytes32','bytes32'],[index,ethers.keccak256(c.creationCode),schema]));
  for(const item of c.proof){if(!ethers.isHexString(item,32))throw new Error('Invalid Merkle proof');leaf=ethers.keccak256(ethers.concat(leaf.toLowerCase()<item.toLowerCase()?[leaf,item]:[item,leaf]));}
  if(leaf.toLowerCase()!==model.templateRoot.toLowerCase())throw new Error('Unreceived creation code');
 }
 return{...prepared,templateRoot:template.templateRoot,components:template.components};
}
function buildCommand(command,args,manifest,abis){const spec=COMMANDS[command];if(!spec||!Array.isArray(args))throw new Error('Unknown typed command');const[target,method]=spec;const entry=manifest.contracts?.[target];if(entry?.name!==CONTRACTS[target]||!ethers.isAddress(entry.address)||entry.address===ethers.ZeroAddress)throw new Error('Manifest target missing');const iface=new ethers.Interface(abis[entry.name]);const fragment=iface.getFunction(method);return{target,method,iface,fragment,to:ethers.getAddress(entry.address),data:iface.encodeFunctionData(fragment,args),readOnly:['view','pure'].includes(fragment.stateMutability)};}
function parseArgs(argv){const opts={command:argv[0]||'help',args:[]};for(let i=1;i<argv.length;i++){const key=argv[i];if(key==='--send')opts.send=true;else if(key==='--simulate')opts.simulate=true;else if(key==='--args')opts.args=JSON.parse(argv[++i]);else if(['--manifest','--rpc','--from','--file','--env','--model','--template','--output','--chain','--layout','--catalogue','--block','--prior-layout'].includes(key))opts[key==='--prior-layout'?'priorLayout':key.slice(2)]=argv[++i];else throw new Error('Invalid option');}return opts;}
async function run(argv=process.argv.slice(2),env=process.env,dependencies={}){const opts=parseArgs(argv);if(opts.command==='help'){process.stdout.write('Offline: prepare-network-pool-plan --file network-pool-plan.json\nOffline: encode-config --file pool-config.json [--env reviewed-pool.env]\nOffline: venue-leaf --file pool-config.json --chain 42161 [--env reviewed-pool.env]\nRead-only: capture-installation-layout --file pool-config.json --model model.json --manifest target.json --catalogue ARBITRUM_CATALOGUE --rpc ARBITRUM_RPC --block N [--prior-layout initial-layout.json] --output layout.json\nOffline: prepare-instance --file pool-config.json [--env reviewed-pool.env] --model model.json [--layout layout.json] --template template.json --manifest manifest.json\nTyped: '+Object.keys(COMMANDS).join(', ')+'\nWrites prepare calldata by default; --simulate uses eth_call; only explicit --send broadcasts.\n');return;}const abis=JSON.parse(fs.readFileSync(path.join(__dirname,'abi.json'),'utf8'));let result;
 const configured = chainId => {
  const config = JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ opts.file,'utf8'));
  if (!opts.env) return config;
  const poolEnv = require('node:util').parseEnv(fs.readFileSync(/* turbopackIgnore: true */ opts.env,'utf8'));
  if (poolEnv.TAUX_PRELEV_BPS !== undefined) {
   const rate = commissionBps(poolEnv.TAUX_PRELEV_BPS);
   if (config.commissionBps !== undefined && commissionBps(config.commissionBps) !== rate)
    throw Error('The proposed commission differs from TAUX_PRELEV_BPS in the pool environment');
   config.commissionBps = rate;
  }
  return require('../../liquidity-configuration').factoryLiquidityFromEnv(config,poolEnv,chainId);
 };
 if(opts.command==='prepare-network-pool-plan')result=prepareNetworkPoolPlan(JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ opts.file,'utf8')));
 else if(opts.command==='encode-config')result=encodeConfiguration(configured(),abis);
 else if(opts.command==='venue-leaf'){
  const chainId=opts.chain||env.CHAINID;
  result=venueIdentity(configured(chainId),chainId);
 }
 else if(opts.command==='prepare-instance'||opts.command==='capture-installation-layout'){
  const manifest=JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ opts.manifest||env.GOVERNANCE_MANIFEST,'utf8')),model=JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ opts.model,'utf8'));
  if(Number(model.chainId)!==Number(manifest.chainId))throw Error('Source manifest chain mismatch');
  const config=configured(manifest.chainId),factory=manifest.contracts.factory.address,validator=manifest.contracts.validator.address;
  if(opts.command==='capture-installation-layout'){
   result=await captureInstallationLayout(dependencies.provider||new ethers.JsonRpcProvider(opts.rpc||env.GOVERNANCE_RPC_URL),Number(opts.block),opts.catalogue,config,model,factory,validator,abis,opts.priorLayout?JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ opts.priorLayout,'utf8')):undefined);
  } else {
   const layout=opts.layout?JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ opts.layout,'utf8')):undefined;
   const bytecode=selectInstallerPort(model)?undefined:JSON.parse(fs.readFileSync(path.join(__dirname,'out/PoolSuiteInstaller.sol/PoolSuiteInstaller.json'),'utf8')).bytecode.object;
   result=prepareInstance(config,model,factory,validator,bytecode,abis,layout);
   if(opts.template)result=withTemplate(result,JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ opts.template,'utf8')),model);
  }
 }
 if(result){const out=JSON.stringify(result,null,2)+'\n';if(opts.output)fs.writeFileSync(opts.output,out);else process.stdout.write(out);return;}
 const manifest=JSON.parse(fs.readFileSync(/* turbopackIgnore: true */ opts.manifest||env.GOVERNANCE_MANIFEST,'utf8'));if(manifest.schemaVersion!==1||!Number.isSafeInteger(manifest.chainId))throw new Error('Invalid manifest');
 const cmd=buildCommand(opts.command,opts.args,manifest,abis);if(!cmd.readOnly&&!opts.send&&!opts.simulate){process.stdout.write(JSON.stringify({chainId:manifest.chainId,to:cmd.to,data:cmd.data,value:'0'},null,2)+'\n');return;}
 const provider=dependencies.provider||new ethers.JsonRpcProvider(opts.rpc||env.GOVERNANCE_RPC_URL);if((await provider.getNetwork()).chainId!==BigInt(manifest.chainId))throw new Error('RPC chain mismatch');const runtime=await provider.getCode(cmd.to);if(runtime==='0x'||(manifest.contracts[cmd.target].codeHash&&ethers.keccak256(runtime)!==manifest.contracts[cmd.target].codeHash))throw new Error('Runtime mismatch');
 if(cmd.readOnly||opts.simulate){const output=await provider.call({to:cmd.to,data:cmd.data,...(opts.from?{from:ethers.getAddress(opts.from)}:{})});process.stdout.write(JSON.stringify(cmd.iface.decodeFunctionResult(cmd.fragment,output),(_,v)=>typeof v==='bigint'?v.toString():v,2)+'\n');return;}
 if(!env.GOVERNANCE_PRIVATE_KEY)throw new Error('Explicit --send requires operator key');const signer=dependencies.signer||new ethers.Wallet(env.GOVERNANCE_PRIVATE_KEY,provider);
 const{GovernanceTransactions,stateDirectory}=require('../../governance/ARB/automation/signer-transactions');
 const sender=new GovernanceTransactions({provider,signer,ethers,chainId:manifest.chainId,stateDir:stateDirectory(env)});
 const tx=await sender.execute(`factory/${opts.command}`,async()=>{await provider.call({from:signer.address,to:cmd.to,data:cmd.data});return{to:cmd.to,data:cmd.data};});
 (dependencies.write||process.stdout.write.bind(process.stdout))(JSON.stringify({transactionHash:tx.transactionHash})+'\n');
}
if(require.main===module)run().catch(()=>{process.stderr.write('Factory command failed: check typed inputs, model, manifest and RPC. No credentials are logged.\n');process.exitCode=1;});module.exports={commissionBps,economicHash,readAuthorTerms,COMMANDS,CONTRACTS,encodeConfiguration,venueIdentity,captureInstallationLayout,prepareNetworkPoolPlan,prepareInstance,withTemplate,buildCommand,parseArgs,run,ethers};

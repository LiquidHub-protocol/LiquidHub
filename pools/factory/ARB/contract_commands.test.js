'use strict';const test=require('node:test');const assert=require('node:assert/strict');const{COMMANDS,CONTRACTS,encodeConfiguration,buildCommand,parseArgs,ethers}=require('./contract_commands');const abis=require('./abi.json');
const manifest={contracts:Object.fromEntries(Object.entries(CONTRACTS).map(([key,name],i)=>[key,{name,address:`0x${(i+1).toString(16).padStart(40,'0')}`}]))};
test('factory command surface is typed and defaults to no broadcast',()=>{assert.equal(parseArgs(['finish','--args','["0x'+'01'.repeat(32)+'"]']).send,undefined);assert.equal(buildCommand('finish',['0x'+'01'.repeat(32)],manifest,abis).readOnly,false);assert.throws(()=>buildCommand('execute-anything',[],manifest,abis));});
test('all published methods exist in compiled native factory ABIs',()=>{for(const[target,name]of Object.values(COMMANDS))assert.ok(abis[CONTRACTS[target]].some(x=>x.type==='function'&&x.name===name),name);});
test('route qualification prepares a Safe call without broadcasting',()=>{
 const manifest={contracts:{validator:{name:'UniswapV3SuiteValidator',address:'0x0000000000000000000000000000000000000010'}}};
 const args=['0x0000000000000000000000000000000000000011','0x0000000000000000000000000000000000000012',500,'0x1234',5000000,2000000,5000,'0x'+'12'.repeat(32)];
 const prepared=buildCommand('qualify-external-route',args,manifest,abis);
 assert.equal(prepared.target,'validator');assert.equal(prepared.readOnly,false);
 assert.equal(prepared.iface.parseTransaction({data:prepared.data}).args[4],5000000n);
 assert.equal(parseArgs(['qualify-external-route','--args','[]']).send,undefined);
});
test('profile fee limits are separate public calldata fields',()=>{const fragment=new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash');assert.equal(fragment.inputs[0].components.find(x=>x.name==='fee').type,'uint24');assert.equal(fragment.inputs[0].components.find(x=>x.name==='conversionSlippageBps').type,'uint16[2]');});
test('DN critical and ordinary cooldown are explicit typed instance fields',()=>{const fields=new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0].components;assert.equal(fields.find(x=>x.name==='hedgeCriticalBps').type,'uint16');assert.equal(fields.find(x=>x.name==='hedgeAdjustCooldown').type,'uint32');});

test('founder-reviewed venue leaf binds chain, pair and every external target without fixing economic limits',()=>{
 const {venueIdentity}=require('./contract_commands');
 const {liquidityRoutesFromEnv,encodeLiquidityRoutes}=require('../../liquidity-configuration');
 const address=n=>'0x'+n.toString(16).padStart(40,'0');
 const env={FEE:'500',SWAP_CURVE_POOL:address(10),SWAP_EXTERNAL_MAX_USD:'1000000',SWAP_EXTERNAL_MAX_TVL_BPS:'5000'};
 const routes=liquidityRoutesFromEnv(env),config={token0:address(1),token1:address(2),liquidityRoutes:encodeLiquidityRoutes(routes)};
 const base=venueIdentity(config,42161);
 assert.notEqual(base.leaf,ethers.ZeroHash);
 assert.equal(base.venues.curve,ethers.getAddress(address(10)));
 assert.notEqual(venueIdentity(config,8453).leaf,base.leaf);
 assert.notEqual(venueIdentity({...config,token1:address(3)},42161).leaf,base.leaf);
 assert.equal(venueIdentity({...config,liquidityRoutes:encodeLiquidityRoutes({...routes,maxExternalSwapUsd:2000000n})},42161).leaf,base.leaf);
 for(const field of ['curve','fluid','augustus','executor','executor2','executor3','executor4','hedgeBridgeToken'])
  assert.notEqual(venueIdentity({...config,liquidityRoutes:encodeLiquidityRoutes({...routes,[field]:address(11)})},42161).leaf,base.leaf,field);
 assert.equal(venueIdentity({...config,liquidityRoutes:'0x'},42161).leaf,ethers.ZeroHash);
});

test('offline encode-config imports its own reviewed env without exporting credentials',async()=>{
 const fs=require('node:fs'),path=require('node:path'),os=require('node:os'),{run}=require('./contract_commands');
 const {parseEnv}=require('node:util');const dir=fs.mkdtempSync(path.join(os.tmpdir(),'factory-env-import-'));
 try{
  // Portable public fixture: no dependency on the private workspace's pool samples.
  const envText='CHAINID=42161\nTOKEN0_ADDRESS=0x'+'11'.repeat(20)+'\nTOKEN1_ADDRESS=0x'+'22'.repeat(20)+'\nFEE=500\nSWAP_ALTERNATIVE_FEE=3000\nMAX_POOL_TVL_USD=5000000\n';
  const env=parseEnv(envText),type=new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
  const zero=p=>p.baseType==='tuple'?Object.fromEntries(p.components.map(c=>[c.name,zero(c)])):p.baseType==='array'?Array.from({length:p.arrayLength<0?0:p.arrayLength},()=>zero(p.arrayChildren)):p.type==='address'?ethers.ZeroAddress:p.type==='bytes32'?ethers.ZeroHash:p.type==='bytes'?'0x':0;
  const c={...zero(type),commissionBps:1000,token0:env.TOKEN0_ADDRESS,token1:env.TOKEN1_ADDRESS,fee:env.FEE};
  fs.writeFileSync(path.join(dir,'input.json'),JSON.stringify(c));fs.writeFileSync(path.join(dir,'pool.env'),envText+'\nPRIVATE_KEY=fixture-private-source-must-not-appear\n');
  await run(['encode-config','--file',path.join(dir,'input.json'),'--env',path.join(dir,'pool.env'),'--output',path.join(dir,'out.json')]);
  const output=fs.readFileSync(path.join(dir,'out.json'),'utf8');assert.equal(output.includes('fixture-private-source'),false);
  const decoded=ethers.AbiCoder.defaultAbiCoder().decode([type],JSON.parse(output).configuration)[0];
  assert.equal(decoded.maxPoolTvlUsd,5000000n);assert.notEqual(decoded.liquidityRoutes,'0x');
  fs.appendFileSync(path.join(dir,'pool.env'),'TAUX_PRELEV_BPS=1500\n');
  const encode=()=>run(['encode-config','--file',path.join(dir,'input.json'),'--env',path.join(dir,'pool.env'),'--output',path.join(dir,'out.json')]);
  await assert.rejects(encode(),/differs from TAUX_PRELEV_BPS/);
  delete c.commissionBps;
  fs.writeFileSync(path.join(dir,'input.json'),JSON.stringify(c));
  await encode();
  assert.equal(ethers.AbiCoder.defaultAbiCoder().decode([type],JSON.parse(fs.readFileSync(path.join(dir,'out.json'))).configuration)[0].commissionBps,1500n);
 }finally{fs.rmSync(dir,{recursive:true,force:true});}
});

test('native preparation rejects missing DEX identity before encoding',()=>{
 const {prepareInstance}=require('./contract_commands');
 for(const protocolId of [undefined,ethers.ZeroHash])assert.throws(()=>prepareInstance({}, {protocolId}, '', '', '0x',abis),/Missing received DEX identity/);
});

test('native preparation accepts equivalent hexadecimal DEX identity casing',()=>{
 const {prepareInstance}=require('./contract_commands'),type=new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
 const zero=p=>p.baseType==='array'?Array.from({length:p.arrayLength<0?0:p.arrayLength},()=>zero(p.arrayChildren)):p.baseType==='tuple'?Object.fromEntries(p.components.map(x=>[x.name,zero(x)])):p.type==='address'?ethers.ZeroAddress:p.type==='bytes32'?ethers.ZeroHash:p.type==='bytes'?'0x':0;
 const config={...zero(type),commissionBps:1000,fee:500},model={chainId:42161,profile:0,templateRoot:ethers.id('template'),economicHash:ethers.id('economics'),protocolId:ethers.encodeBytes32String('UNISWAP_V3')},address='0x'+'1'.repeat(40);
 const expected=prepareInstance(config,model,address,address,'0x6000',abis);
 assert.deepEqual(expected.dependencyApprovalArgs,[expected.request.modelId,expected.request.configurationHash]);
 assert.deepEqual(prepareInstance(config,{...model,protocolId:'0x'+model.protocolId.slice(2).toUpperCase()},address,address,'0x6000',abis),expected);
});

test('native first-pool preparation derives the actual destination economics from its founder, Treasury and pool terms',()=>{
 const {prepareInstance,prepareNetworkPoolPlan}=require('./contract_commands');
 const type=new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
 const zero=p=>p.baseType==='array'?Array.from({length:Math.max(0,p.arrayLength)},()=>zero(p.arrayChildren)):p.baseType==='tuple'?
  Object.fromEntries(p.components.map(x=>[x.name,zero(x)])):p.type==='address'?ethers.ZeroAddress:p.type==='bytes32'?ethers.ZeroHash:p.type==='bytes'?'0x':0;
 const addr=n=>ethers.getAddress('0x'+n.toString(16).padStart(40,'0'));
 const chainBindings={founder:addr(1),treasury:addr(2),settlementUsdc:addr(3)},factory=addr(4),validator=addr(5);
 const config={...zero(type),commissionBps:1000,hedgeCriticalBps:2500,hedgeAdjustCooldown:900,maxPoolTvlUsd:5000000,fee:500};
 const economicHash=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(
  ['string','uint256','address','address','uint16','uint16','uint16','uint16','uint16','uint32','uint64'],
  ['LIQUIDHUB_ECONOMICS_V3',8453,chainBindings.founder,chainBindings.treasury,1000,2000,200,100,2500,900,5000000]));
 const plan={sourceModel:ethers.id('source'),chainId:8453,network:ethers.id('target'),economicHash,
  targetFactory:factory,targetValidator:validator,settlementUsdc:chainBindings.settlementUsdc,receiverCandidate:ethers.id('receiver'),
  verifierCandidate:ethers.ZeroHash,policyCandidate:ethers.ZeroHash,targetTemplateRoot:ethers.id('portable')};
 const model={chainId:8453,profile:1,protocolId:ethers.encodeBytes32String('V3'),templateRoot:plan.targetTemplateRoot,economicHash,networkPlan:plan,chainBindings,installerPort:ethers.ZeroAddress};
 config.modelId=prepareNetworkPoolPlan(plan).modelId;
 const prepare=(c,m)=>prepareInstance(c,m,factory,validator,'0x6000',abis);
 const prepared=prepare(config,model);
 assert.throws(()=>prepare({...config,maxPoolTvlUsd:4999999},model),/terms differ from the received family/i);
 assert.equal(prepared.request.economicHash,economicHash);
 for (const rate of [1001, 1500, 1725, 2000]) {
   const candidate = prepare({...config,commissionBps:rate},model);
   assert.equal(candidate.request.economicHash,economicHash);
   assert.notEqual(candidate.request.configurationHash,prepared.request.configurationHash);
   assert.notEqual(candidate.request.installationHash,prepared.request.installationHash);
 }
 for(const rate of [null, 0, 999, 2001, 1500.5]) assert.throws(()=>prepare({...config,commissionBps:rate},model),/commission/i);
 assert.equal(prepared.nativeDossier.configurationHash,prepared.request.configurationHash);
 assert.equal(prepared.nativeDossier.transaction.to,ethers.getAddress(validator));
 assert.equal(prepared.nativeDossier.profile,1);
 assert.throws(()=>prepare({...config,hedgeAdjustCooldown:901},model),/native pool terms/);
 assert.throws(()=>prepare(config,{...model,chainBindings:{...chainBindings,treasury:addr(11)}}),/native pool terms/);
 assert.throws(()=>prepare(config,{...model,chainBindings:{...chainBindings,settlementUsdc:addr(11)}}),/native pool terms/);
 assert.throws(()=>prepare(config,{...model,chainBindings:undefined}),/Missing received founder and Treasury/);
});

test('received V3 tooling supports a separately admitted compatible DEX without a brand-specific bypass',()=>{
 const {prepareInstance}=require('./contract_commands'),type=new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
 const zero=p=>p.baseType==='array'?Array.from({length:p.arrayLength<0?0:p.arrayLength},()=>zero(p.arrayChildren)):p.baseType==='tuple'?Object.fromEntries(p.components.map(x=>[x.name,zero(x)])):p.type==='address'?ethers.ZeroAddress:p.type==='bytes32'?ethers.ZeroHash:p.type==='bytes'?'0x':0;
 const config={...zero(type),commissionBps:1000,fee:500},address='0x'+'1'.repeat(40),model={chainId:8453,profile:0,templateRoot:ethers.id('template'),economicHash:ethers.id('economics'),protocolId:ethers.encodeBytes32String('SUSHISWAP_V3')};
 assert.throws(()=>prepareInstance(config,model,address,address,'0x6000',abis),/Declare the received installerPort/);
 const prepared=prepareInstance(config,{...model,installerPort:ethers.ZeroAddress},address,address,'0x6000',abis);assert.equal(prepared.request.chainId,8453);assert.equal(prepared.factory,address);assert.equal(prepared.request.dexFeePips,500);
});

test('public network plan binds the same pool prerequisites for both electorates',()=>{
 const {prepareNetworkPoolPlan,ethers}=require('./contract_commands');
 const plan={sourceModel:ethers.id('standard'),targetTemplateRoot:ethers.id('portable'),chainId:8453,network:ethers.id('base'),
   targetFactory:'0x'+'1'.repeat(40),targetValidator:'0x'+'2'.repeat(40),settlementUsdc:'0x'+'3'.repeat(40),
   economicHash:ethers.id('economics'),receiverCandidate:ethers.id('receiver'),
   verifierCandidate:ethers.ZeroHash,policyCandidate:ethers.id('resources')};
 const result=prepareNetworkPoolPlan(plan);
 assert.equal(ethers.dataLength(result.configuration),384);
 assert.equal(result.modelId,ethers.keccak256(result.configuration));
 assert.deepEqual(result.publication.args,[result.configuration]);
 assert.notEqual(prepareNetworkPoolPlan({...plan,receiverCandidate:ethers.id('second')}).modelId,result.modelId);
 assert.throws(()=>prepareNetworkPoolPlan({...plan,receiverCandidate:ethers.ZeroHash}));
 assert.throws(()=>prepareNetworkPoolPlan({...plan,targetValidator:plan.targetFactory}));
 assert.throws(()=>prepareNetworkPoolPlan({...plan,settlementUsdc:ethers.ZeroAddress}));
 assert.notEqual(prepareNetworkPoolPlan({...plan,targetFactory:'0x'+'4'.repeat(40)}).modelId,result.modelId);
});

test('a received alternate installer layout can be captured at one Arbitrum block and replayed offline',async()=>{
 const {captureInstallationLayout,prepareInstance}=require('./contract_commands');
 const address=n=>ethers.getAddress('0x'+n.toString(16).padStart(40,'0'));
 const catalogue=address(11),mirror=address(12),port=address(13),factory=address(14),validator=address(15);
 const model={profile:0,chainId:8453,protocolId:ethers.encodeBytes32String('FUTURE_DEX'),economicHash:ethers.id('economics'),
  modelId:ethers.id('model'),templateRoot:ethers.id('template'),installerPort:port,installerPortCodeHash:ethers.keccak256('0x61')};
 const empty=p=>p.baseType==='array'?Array.from({length:Math.max(0,p.arrayLength)},()=>empty(p.arrayChildren)):p.baseType==='tuple'?
  Object.fromEntries(p.components.map(x=>[x.name,empty(x)])):p.type==='address'?ethers.ZeroAddress:p.type==='bytes32'?ethers.ZeroHash:p.type==='bytes'?'0x':0;
 const config={...empty(new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0]),commissionBps:1000,instanceId:ethers.id('proposal'),modelId:model.modelId,fee:500};
 const roles=['pause','vault','rangeManager','hedge','engine','module','rebate'];
 const suite=Object.fromEntries(roles.map((r,i)=>[r,r==='hedge'?ethers.ZeroAddress:address(100-i)]));
 const suiteAbi='tuple('+roles.map(r=>'address '+r).join(',')+')';
 const {configurationHash}=encodeConfiguration(config,abis);
 const hash=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['uint256','address','bytes32','bytes32',suiteAbi],[8453,factory,config.instanceId,configurationHash,suite]));
 const governanceAbi=require('../../governance/ARB/abi.json');
 const contracts=new Map([[catalogue,new ethers.Interface(governanceAbi.PoolCatalogue)],[mirror,new ethers.Interface(governanceAbi.GovernanceRemoteFamilyMirror)],
  [port,new ethers.Interface(['function predictInstallation(bytes32,address,address,bytes32,uint8,bytes) view returns(address,'+suiteAbi+')',
   'function dossierTerms(uint256,address,address,address,uint8,bytes) view returns(bool,bytes32,bytes32)'])]]);
 const publication={...model,factory:mirror,validator:mirror,factoryCodeHash:ethers.keccak256('0x60'),validatorCodeHash:ethers.keccak256('0x60'),configurationDomain:ethers.id('domain'),technicalFingerprint:ethers.id('family'),auditDigest:ethers.ZeroHash};
 const blockNumber=100, blockHash=ethers.id('Arbitrum block');
 const provider={getNetwork:async()=>({chainId:42161n}),getBlock:async n=>{assert.equal(n,blockNumber);return {hash:blockHash};},
  getCode:async(a,n)=>{assert.equal(n,blockNumber);return a===mirror?'0x60':'0x61';},
  call:async tx=>{
   assert.equal(tx.blockTag,blockNumber);const iface=contracts.get(ethers.getAddress(tx.to)),fn=iface.getFunction(tx.data.slice(0,10));
   const values={model:[publication,true,1],remoteModel:[{...publication,factory,validator}],installerPort:[port],installerPortCodeHash:[model.installerPortCodeHash],
    dossierConfigurationValid:[true],predictInstallation:[address(40),suite],previewInstallationHash:[hash]};
   return iface.encodeFunctionResult(fn,values[fn.name]);
  }};
 const layout=await captureInstallationLayout(provider,blockNumber,catalogue,config,model,factory,validator,abis);
 const result=prepareInstance(config,model,factory,validator,undefined,abis,layout);
 assert.deepEqual(result.suite,suite);assert.equal(result.request.installationHash,hash);
 assert.throws(()=>prepareInstance(config,model,factory,validator,undefined,abis),/Missing or mismatched/);
 assert.throws(()=>prepareInstance({...config,fee:501},model,factory,validator,undefined,abis,layout),/mismatched/);
 assert.throws(()=>prepareInstance(config,model,factory,validator,undefined,abis,{...layout,suite:{...suite,pause:suite.vault}}),/duplicate/);
 assert.throws(()=>prepareInstance(config,model,factory,validator,undefined,abis,{...layout,installationHash:ethers.ZeroHash}),/digest mismatch/);
 await assert.rejects(captureInstallationLayout({...provider,getCode:async()=>'0x60'},blockNumber,catalogue,config,model,factory,validator,abis),/port or Source binding mismatch/);
 const fs=require('node:fs'),path=require('node:path'),os=require('node:os'),{run}=require('./contract_commands');
 const directory=fs.mkdtempSync(path.join(os.tmpdir(),'liquidhub-layout-'));
 try {
  const file=name=>path.join(directory,name+'.json');
  const input=['--file',file('config'),'--model',file('model'),'--manifest',file('source')];
  for(const [name,value] of Object.entries({config,model,source:{chainId:8453,contracts:{factory:{address:factory},validator:{address:validator}}}}))
   fs.writeFileSync(file(name),JSON.stringify(value));
  await run(['capture-installation-layout',...input,'--catalogue',catalogue,'--block',String(blockNumber),'--output',file('layout')],{},{provider});
  await run(['prepare-instance',...input,'--layout',file('layout'),'--output',file('instance')],{});
  assert.deepEqual(JSON.parse(fs.readFileSync(file('instance'),'utf8')).request,result.request);
 }finally{fs.rmSync(directory,{recursive:true,force:true});}

 // The very first proposal may need its network prerequisites before its
 // destination family mirror exists. Both captures must describe the same pool.
 const {prepareNetworkPoolPlan}=require('./contract_commands');
 const plan={sourceModel:ethers.id('approved source family'),chainId:8453,network:ethers.id('target network'),economicHash:model.economicHash,
  targetFactory:factory,targetValidator:validator,settlementUsdc:address(100),
  receiverCandidate:ethers.id('receiver'),verifierCandidate:ethers.ZeroHash,policyCandidate:ethers.ZeroHash,targetTemplateRoot:model.templateRoot};
 const modelId=prepareNetworkPoolPlan(plan).modelId,plannedConfig={...config,modelId},plannedModel={...model,modelId,networkPlan:plan};
 const proposedHash=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['uint256','address','bytes32','bytes32',suiteAbi],
  [8453,factory,config.instanceId,encodeConfiguration(plannedConfig,abis).configurationHash,suite]));
 const directoryAddress=address(60),module=address(61),deployer=address(62),policy=address(63);
 const source={...publication,modelId:plan.sourceModel,chainId:42161};
 const target={...publication,modelId};
 let admitted=false,registeredSafe=address(70),sourceProtected=false,visiblePort=port,validTerms=true,termEconomics=model.economicHash;
 contracts.set(directoryAddress,new ethers.Interface(['function chains(uint256) view returns(address,address,bytes32,address,bytes32)','function networkAdmissions() view returns(address)','function founder() view returns(address)','function protectedTemplates(bytes32) view returns(bool)']));
 contracts.set(module,new ethers.Interface(['function mirrorDeployer() view returns(address)']));
 contracts.set(deployer,new ethers.Interface(['function companyPolicy() view returns(address)']));
 contracts.set(policy,new ethers.Interface(['function installerPorts(bytes32) view returns(address,bytes32)']));
 const stages={...provider,call:async tx=>{
  assert.equal(tx.blockTag,blockNumber);const iface=contracts.get(ethers.getAddress(tx.to)),fn=iface.getFunction(tx.data.slice(0,10));
  const id=fn.name==='model'?iface.decodeFunctionData(fn,tx.data)[0]:undefined;
  const results={model:id===plan.sourceModel?[source,true,1]:admitted?[target,true,1]:[{...target,modelId:ethers.ZeroHash},false,0],
   remoteModel:[{...target,factory,validator}],protectedNow:[sourceProtected],isQuarantined:[false],admissionRegistry:[directoryAddress],
   chains:[registeredSafe,address(71),plan.network,ethers.ZeroAddress,ethers.ZeroHash],networkAdmissions:[module],founder:[address(72)],protectedTemplates:[true],
   mirrorDeployer:[deployer],companyPolicy:[policy],installerPorts:[visiblePort,model.installerPortCodeHash],installerPort:[port],
   installerPortCodeHash:[model.installerPortCodeHash],dossierTerms:[validTerms,termEconomics,ethers.ZeroHash],dossierConfigurationValid:[validTerms],
   predictInstallation:[address(40),suite],previewInstallationHash:[proposedHash]};
  if(fn.name==='dossierTerms'){
   const [chain,founder,treasury,settlement,profile,raw]=iface.decodeFunctionData(fn,tx.data);
   assert.deepEqual([chain,founder,treasury,settlement,profile,raw],[8453n,address(72),address(71),plan.settlementUsdc,0n,encodeConfiguration(plannedConfig,abis).configuration]);
  }
  return iface.encodeFunctionResult(fn,results[fn.name]);
 }};
 const capture=prior=>captureInstallationLayout(stages,blockNumber,catalogue,plannedConfig,plannedModel,factory,validator,abis,prior);
 const initial=await capture();
 assert.equal(initial.phase,'network-plan');assert.equal(initial.mirror,ethers.ZeroAddress);
 const draft=prepareInstance(plannedConfig,plannedModel,factory,validator,undefined,abis,initial);
 assert.equal(draft.networkPlan,prepareNetworkPoolPlan(plan).configuration);assert.equal(draft.catalogueFactory,undefined);
 sourceProtected=true;await assert.rejects(capture(),/Unreceived initial DEX source family/);sourceProtected=false;
 registeredSafe=ethers.ZeroAddress;await assert.rejects(capture(),/registered Safe/);registeredSafe=address(70);
 visiblePort=address(71);await assert.rejects(capture(),/port or Source binding mismatch/);visiblePort=port;
 validTerms=false;await assert.rejects(capture(),/rejected the dossier terms/);validTerms=true;
 termEconomics=ethers.id('different');await assert.rejects(capture(),/rejected the dossier terms/);termEconomics=model.economicHash;
 admitted=true;const finalLayout=await capture(initial);
 assert.equal(finalLayout.phase,'admitted-mirror');assert.equal(finalLayout.mirror,mirror);
 const final=prepareInstance(plannedConfig,plannedModel,factory,validator,undefined,abis,finalLayout);
 assert.deepEqual(final.request,draft.request);assert.equal(final.catalogueFactory,mirror);assert.equal(final.catalogueValidator,mirror);
 validTerms=false;await assert.rejects(capture(initial),/rejected the dossier terms/);validTerms=true;
 await assert.rejects(capture({...initial,installer:address(23)}),/differs from the initial/);
 await assert.rejects(capture({...initial,catalogue:address(83)}),/differs from the initial/);
 assert.equal(parseArgs(['capture-installation-layout','--prior-layout','original.json']).priorLayout,'original.json');
});

test('custom constructor schemas must belong to the received remote family template',()=>{
 const {withTemplate}=require('./contract_commands'),coder=ethers.AbiCoder.defaultAbiCoder();
 const argumentSchema=ethers.id('alternative constructor'),creationCode='0x6060';
 const templateRoot=ethers.keccak256(coder.encode(['uint8','bytes32','bytes32'],[0,ethers.keccak256(creationCode),argumentSchema]));
 const model={profile:0,templateRoot,installerPort:manifest.contracts.factory.address};
 const template={profile:0,templateRoot,components:[{index:0,creationCode,argumentSchema,proof:[]}]};
 assert.equal(withTemplate({},template,model).components[0].argumentSchema,argumentSchema);
 assert.throws(()=>withTemplate({},{...template,components:[{...template.components[0],argumentSchema:ethers.id('other')}]},model),/Unreceived creation code/);
});

test('a paid pool dossier binds the author, funded keeper and unsigned target-chain attestation',()=>{
 const {prepareInstance,readAuthorTerms}=require('./contract_commands');
 const address=n=>ethers.getAddress('0x'+n.toString(16).padStart(40,'0'));
 const type=new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
 function blank(p) {
  if(p.baseType==='array') return Array.from({length:Math.max(0,p.arrayLength)},()=>blank(p.arrayChildren));
  if(p.baseType==='tuple') return Object.fromEntries(p.components.map(x=>[x.name,blank(x)]));
  if(p.type==='address') return ethers.ZeroAddress;
  if(p.type==='bytes32') return ethers.ZeroHash;
  return p.type==='bytes'?'0x':0;
 }
 const terms={beneficiary:address(1),keeper:address(2),nativeGasBudget:'12345'};
 const model={chainId:8453,profile:0,templateRoot:ethers.id('template'),economicHash:ethers.id('economics'),protocolId:ethers.encodeBytes32String('UNISWAP_V3')};
 const config={...blank(type),commissionBps:1000,fee:100,authorTerms:terms};
 const factory=address(10);
 const d=prepareInstance(config,model,factory,address(11),'0x6000',abis);
 assert.deepEqual(readAuthorTerms(d.configuration),terms);
 assert.equal(d.keeperAttestation.chainId,8453); assert.equal(d.keeperAttestation.to,factory); assert.equal(d.keeperAttestation.from,terms.keeper);
 assert.equal(new ethers.Interface(abis.ApprovedPoolFactory).decodeFunctionData('attestKeeper',d.keeperAttestation.data)[0],d.configuration);
 assert.throws(()=>encodeConfiguration({...config,botOperator:terms.keeper},abis),/signer/);
 assert.throws(()=>encodeConfiguration({...config,authorTerms:{...terms,nativeGasBudget:'0'}},abis),/Incomplete/);
 assert.equal(readAuthorTerms(encodeConfiguration({...config,authorTerms:undefined},abis).configuration),null);
});

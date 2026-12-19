'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const {ethers, encodeConfiguration} = require('../contract_commands');
const abis = require('../abi.json');
const {validateProfile} = require('./pool-service-rpcs.cjs');
const {qualifyDossier} = require('./qualify-pool-rpcs.cjs');
const publicUrls = ['https://public-a.example','https://public-b.example','https://public-c.example'];
const privateUrls = {RPC_URL_PUBLIC:publicUrls[0],RPC_BACKUP_1_PUBLIC:publicUrls[1],RPC_BACKUP_2_PUBLIC:publicUrls[2], RPC_URL:'https://rpc.ankr.com/arbitrum', RPC_BACKUP_1:'https://lb.drpc.org/?dkey=test-only', RPC_BACKUP_2:'https://arb-mainnet.g.alchemy.com/v2/test-only'};
const factory = ethers.getAddress('0x'+'1'.repeat(40)), keeper = ethers.getAddress('0x'+'2'.repeat(40));
const token = ethers.getAddress('0x'+'3'.repeat(40)), id=ethers.id('instance'), hash=ethers.id('block');
function prepared(member=true) {
  function blank(p) {
    if (p.baseType==='tuple') return Object.fromEntries(p.components.map(x=>[x.name,blank(x)]));
    if (p.baseType==='array') return Array.from({length:Math.max(p.arrayLength,0)},()=>blank(p.arrayChildren));
    if (p.type==='address') return ethers.ZeroAddress;
    if (p.type==='bytes32') return ethers.ZeroHash;
    if (p.type==='bytes') return '0x';
    return 0;
  }
  const tuple=new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
  const config={...blank(tuple),token0:token,instanceId:id,commissionBps:1000,authorTerms:member?{beneficiary:factory,keeper,nativeGasBudget:1}:undefined};
  const encoded=encodeConfiguration(config,abis);
  return {...encoded,factory,request:{chainId:8453,instanceId:id,configurationHash:encoded.configurationHash}};
}
function respond(url,method,params) {
  if (method==='eth_chainId') return '0x2105';
  if (method==='eth_getBlockByNumber') return {number:'0x100',hash};
  if (method==='eth_blockNumber') return '0x102';
  if (method==='eth_call') return ethers.ZeroHash;
  if (method==='eth_getCode') return '0x6000';
  if (['eth_getBalance','eth_getTransactionCount','eth_gasPrice','eth_estimateGas'].includes(method)) return '0x10';
  if (method==='eth_getLogs') return [];
  if (method==='debug_traceCall') {
    if (url===privateUrls.RPC_BACKUP_2) throw Error('method unavailable');
    return {type:'CALL',to:token,input:params[0].data,output:ethers.ZeroHash};
  }
  throw Error('unexpected RPC call');
}
test('member and company use identical capability checks with different private funding scopes',async()=>{
  for(const member of [true,false]){
    let scope;
    const dossier=prepared(member);
    const output=await qualifyDossier(dossier,publicUrls,{readProfile:(chain,instance)=>{scope=instance;assert.equal(chain,8453);return privateUrls;},request:respond});
    assert.equal(scope,member?id:null);
    assert.deepEqual(output.report.publicRpcUrls,publicUrls);
    assert.equal(output.report.privateSources,3); assert.equal(output.report.traceSources,2);
    assert.doesNotMatch(JSON.stringify(output),/ankr|alchemy|drpc|test-only/);
    if(member){
      const args=new ethers.Interface(abis.ApprovedPoolFactory).decodeFunctionData('attestKeeper',output.keeperAttestation.data);
      assert.equal(args[0],dossier.configuration);assert.equal(ethers.keccak256(args[1]),output.reportDigest);assert.deepEqual(JSON.parse(ethers.toUtf8String(args[1])),output.report);assert.equal(args[2],2n);
    }else assert.equal(output.keeperAttestation,undefined);
  }
});
test('functional private endpoints do not require a paid plan or provider key; duplicate providers fail',()=>{
  const profile={chainId:8453,instanceId:id,...privateUrls};
  assert.deepEqual(validateProfile(profile,8453,id),privateUrls);
  assert.throws(()=>validateProfile({...profile,RPC_BACKUP_2:'https://rpc.ankr.com/other'},8453,id),/independent/);
});
test('qualification rejects wrong chains, divergent balances, missing capabilities and keys in the public tier',async()=>{
  const run=(urls,request)=>qualifyDossier(prepared(),urls,{readProfile:()=>privateUrls,request});
  for(const path of ['/v1/hidden-key','/hidden-key','/?token=hidden-key']) {
    await assert.rejects(run([publicUrls[0]+path,...publicUrls.slice(1)],respond),/credential/i);
  }
  await assert.rejects(run(publicUrls.slice(1),respond),/three public/);
  await assert.rejects(run([privateUrls.RPC_BACKUP_2,...publicUrls.slice(1)],respond),/credential/);
  await assert.rejects(run(publicUrls,(url,m,p)=>url===publicUrls[1]&&m==='eth_chainId'?'0x1':respond(url,m,p)),/Wrong public/);
  await assert.rejects(run(publicUrls,(url,m,p)=>url===privateUrls.RPC_URL&&m==='eth_call'?ethers.id('other'):respond(url,m,p)),/agree/);
  for (const missing of ['eth_getLogs','eth_getCode','eth_estimateGas','debug_traceCall']){
    await assert.rejects(run(publicUrls,(url,m,p)=>{if(url===privateUrls.RPC_URL&&m===missing)throw Error('disabled');return respond(url,m,p);}));
  }
});

test('three independent keyless nodes can pass the complete qualification', async t => {
  const keys = ['RPC_URL', 'RPC_BACKUP_1', 'RPC_BACKUP_2'];
  const hosts = ['rpc-a.example.org', 'rpc-b.example.org', 'rpc-c.example.org'];
  const privateProfile = { chainId: 8453, instanceId: id, ...privateUrls };
  keys.forEach((key, index) => { privateProfile[key] = 'https://' + hosts[index]; });
  const previous = process.env.LIQUIDHUB_RPC_PROVIDER_HOSTS;
  t.after(() => {
    if (previous === undefined) delete process.env.LIQUIDHUB_RPC_PROVIDER_HOSTS;
    else process.env.LIQUIDHUB_RPC_PROVIDER_HOSTS = previous;
  });
  const identities = Object.fromEntries(hosts.map((host, i) => [host, 'operator-' + i]));
  process.env.LIQUIDHUB_RPC_PROVIDER_HOSTS = JSON.stringify(identities);
  const dossier = prepared();
  const result = await qualifyDossier(dossier, publicUrls, {
    readProfile: (chain, instance) => validateProfile(privateProfile, chain, instance),
    request: respond,
  });
  assert.equal(result.report.privateSources, 3);
  assert.equal(result.report.traceSources, 3);
  for (const host of hosts) assert.ok(!JSON.stringify(result).includes(host));
  identities[hosts[2]] = identities[hosts[1]];
  process.env.LIQUIDHUB_RPC_PROVIDER_HOSTS = JSON.stringify(identities);
  assert.throws(() => validateProfile(privateProfile, 8453, id), /independent/);
});

test('renewal checks live capabilities but attests only the report signed for this instance', async () => {
  const {qualifiedDossier} = require('./qualify-pool-rpcs.cjs');
  const draft = prepared();
  const options = {readProfile:()=>privateUrls,request:respond};
  const first = await qualifyDossier(draft,publicUrls,options);
  const signed = qualifiedDossier(draft,first);
  assert.equal(signed.request.rpcReportDigest,first.reportDigest);
  const renewed = await qualifyDossier(signed,publicUrls,{...options,request:(url,method,params)=>{
    if (method==='eth_blockNumber') return '0x103';
    if (method==='eth_getBlockByNumber') return {number:'0x101',hash:ethers.id('later block')};
    return respond(url,method,params);
  }});
  assert.equal(renewed.currentMeasurement.block,257);
  assert.equal(renewed.reportDigest,first.reportDigest);
  assert.equal(renewed.keeperAttestation.data,first.keeperAttestation.data);
  await assert.rejects(qualifyDossier({...signed,rpcCoverage:{...first.report,block:99}},publicUrls,options),/digest mismatch/);
  await assert.rejects(qualifyDossier(signed,publicUrls,{...options,request:(url,method,params)=>{
    if (method==='debug_traceCall') throw Error('unavailable');
    return respond(url,method,params);
  }}),/tracing/);
});

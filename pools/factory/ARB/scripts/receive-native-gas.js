'use strict';
// Test-only receiver: imports an explicitly exported native Forge fixture into a
// disposable local fork. Its overlay receipt cannot be a live deployment preflight.
const fs=require('node:fs');const path=require('node:path');
const {ethers}=require('../contract_commands');const {createRpc,read,quoteL1,cascadeRpc,providerNames,hex,stableHash,fail,rpcEnvironment,rpcUrls,assertDistinctEndpoints}=require('./rpc-preflight');const {simulateSequence,gasBudget}=require('./installation-gas');
async function receiveFixture({fixture,output,rpcs},deps={}){
 if(fixture.schema!=='liquidhub.factory-native-quote-fixture.v1'||fixture.chainId!==42161||![0,1,2].includes(fixture.profile)||fixture.configurationHash!==ethers.keccak256(fixture.configuration)||!Number.isSafeInteger(fixture.forkBlock)||!Number.isSafeInteger(fixture.executionTimestamp)||!Array.isArray(fixture.steps)||fixture.steps.length!==(fixture.profile===1?8:7))throw fail('invalid-native-quote-fixture');
 if(!output||fs.existsSync(output))throw fail('new-receipt-path-required');
 assertDistinctEndpoints(rpcs);const clients=Object.fromEntries(providerNames(rpcs).map(name=>[name,deps.clients?.[name]||createRpc(rpcs[name],name)]));
 const headers=await Promise.all(providerNames(rpcs).map(name=>read(clients[name],42161,'eth_getBlockByNumber',[hex(fixture.forkBlock),false])));
 if(headers.some(h=>!h||h.number!==hex(fixture.forkBlock)||!ethers.isHexString(h.hash,32)||h.hash!==headers[0].hash))throw fail('native-fixture-fork-disagreement');
 const prices=await Promise.all(providerNames(rpcs).map(name=>read(clients[name],42161,'eth_gasPrice'))),gasPrice=prices.reduce((m,n)=>BigInt(n)>m?BigInt(n):m,0n);if(gasPrice<=0n)throw fail('invalid-gas-price');
 const l1=await quoteL1({clients,chainId:42161,blockNumber:fixture.forkBlock,executor:fixture.executor,steps:fixture.steps});
 const simulation=await simulateSequence({rpc:cascadeRpc(clients,42161),chainId:42161,blockNumber:fixture.forkBlock,blockHash:headers[0].hash,executor:fixture.executor,factory:fixture.factory,validator:fixture.validator,steps:fixture.steps,gasPrice,expectedFactoryCodeHash:fixture.factoryCodeHash,expectedValidatorCodeHash:fixture.validatorCodeHash,stateFile:fixture.stateFile,stateTimestamp:fixture.executionTimestamp},deps);
 const gas=gasBudget({simulation,l1,gasPrice,balance:0n});delete gas.sufficient;delete gas.nativeReserveWei;
 const result={schema:'liquidhub.factory-native-gas-receipt.v1',profile:fixture.profile,chainId:42161,configurationHash:fixture.configurationHash,fixtureHash:stableHash(fixture),stateSha256:ethers.sha256(fs.readFileSync(fixture.stateFile)),fork:{number:fixture.forkBlock,hash:headers[0].hash},simulation,gas,networkBroadcast:false,scope:'Native source/test-state reception only. Exact local transaction estimates and real Arbitrum L1 publication quotes; no deployed factory, wallet funding, economic approval or live deployment certification is claimed.'};
 fs.writeFileSync(output,JSON.stringify(result,null,2)+'\n',{flag:'wx'});return result;
}
async function main(argv=process.argv.slice(2),env=process.env){const o={};for(let i=0;i<argv.length;i+=2){if(!['--fixture','--output','--rpc-env'].includes(argv[i])||!argv[i+1])throw fail('invalid-options');o[argv[i].slice(2)]=argv[i+1];}const rpcs=rpcUrls(rpcEnvironment(o['rpc-env'],env));const result=await receiveFixture({fixture:JSON.parse(fs.readFileSync(o.fixture,'utf8')),output:o.output,rpcs});process.stdout.write(JSON.stringify({profile:result.profile,steps:result.gas.steps.length,minimumWithMarginWei:result.gas.minimumWithMarginWei,networkBroadcast:false})+'\n');return result;}
if(require.main===module)main().catch(error=>{const code=/^[a-zA-Z0-9_:-]+$/.test(error?.code||'')?error.code:'native-gas-reception-failed';process.stderr.write(`Factory native gas receiver failed (${code}); no credentials logged.\n`);process.exitCode=1;});module.exports={receiveFixture,main};

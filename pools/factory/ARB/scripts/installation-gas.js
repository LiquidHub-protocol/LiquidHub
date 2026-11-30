'use strict';
const fs=require('node:fs');const os=require('node:os');const path=require('node:path');const net=require('node:net');const {spawn}=require('node:child_process');
const {ethers,withTemplate}=require('../contract_commands');
const {fail,bounded,hex,readOnlyProxy,stableHash}=require('./rpc-preflight');
function buildSequence({prepared,model,configurationHash,profile,abis,started=false,nextComponent=0}){
 if(prepared.configurationHash!==configurationHash||Number(model.profile)!==profile||model.templateRoot!==prepared.templateRoot||prepared.request.chainId!==model.chainId||!ethers.isAddress(prepared.factory)||!ethers.isAddress(prepared.validator))throw fail('prepared-instance-binding-mismatch');
 withTemplate(prepared,{templateRoot:prepared.templateRoot,profile,components:prepared.components},model);
 const iface=new ethers.Interface(abis.ApprovedPoolFactory),id=prepared.request.instanceId,components=prepared.components;
 if(!Number.isInteger(nextComponent)||nextComponent<0||nextComponent>components.length||(!started&&nextComponent!==0)||(started&&nextComponent===0))throw fail('invalid-resume-component');
 const steps=[];
 if(!started)steps.push({method:'start',component:0,to:ethers.getAddress(prepared.factory),data:iface.encodeFunctionData('start',[id,prepared.configuration,components[0].creationCode,components[0].proof]),value:'0'});
 for(let i=Math.max(1,nextComponent);i<components.length;i++)steps.push({method:'advance',component:i,to:ethers.getAddress(prepared.factory),data:iface.encodeFunctionData('advance',[id,components[i].creationCode,components[i].proof]),value:'0'});
 steps.push({method:'finish',to:ethers.getAddress(prepared.factory),data:iface.encodeFunctionData('finish',[id]),value:'0'});
 return steps;
}
async function freePort(){const s=net.createServer();await new Promise((resolve,reject)=>{s.once('error',reject);s.listen(0,'127.0.0.1',resolve);});const port=s.address().port;await new Promise(resolve=>s.close(resolve));return port;}
async function localClient(url,{timeoutMs=30000}={}){const parsed=new URL(url);if(!['127.0.0.1','localhost'].includes(parsed.hostname))throw fail('local-simulation-only');let id=0;return async(method,params=[])=>bounded((async()=>{const response=await fetch(url,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({jsonrpc:'2.0',id:++id,method,params}),signal:AbortSignal.timeout(timeoutMs)});const r=await response.json();if(r.error||!Object.hasOwn(r,'result')){const error=fail(`local:${method}:failed`);error.localDetail={code:r.error?.code,message:String(r.error?.message||'Invalid local response').replace(/https?:\/\/[^\s"<>]+/gi,'<RPC_REDACTED>').slice(0,1000)};throw error;}return r.result;})(),timeoutMs,`local:${method}:timeout`);}
async function startAnvil({rpc,chainId,blockNumber,blockHash,anvil=process.env.FOUNDRY_ANVIL||'anvil',stateFile,stateTimestamp,startupAttempts=50,rpcTimeoutMs=15000,onDiagnostic}){
 const proxy=await readOnlyProxy(rpc,chainId),temp=fs.mkdtempSync(path.join(os.tmpdir(),'liquidhub-factory-gas-'));let processHandle;
 try{
  const port=await freePort();processHandle=spawn(anvil,['--host','127.0.0.1','--port',String(port),'--accounts','0','--chain-id',String(chainId),'--fork-url',proxy.url,'--fork-block-number',String(blockNumber),'--hardfork','cancun','--gas-limit','32000000','--no-fork-node-info','--no-bal','--fork-state-by-number','--retries','1','--timeout',String(rpcTimeoutMs),'--silent'],{cwd:temp,stdio:['ignore','ignore',onDiagnostic?'pipe':'ignore']});if(onDiagnostic)processHandle.stderr.on('data',chunk=>onDiagnostic(String(chunk).replace(/https?:\/\/[^\s"<>]+/g,'<RPC_REDACTED>')));
  let failure;processHandle.on('error',()=>{failure=true;});
  const request=await localClient(`http://127.0.0.1:${port}`);const startup=await localClient(`http://127.0.0.1:${port}`,{timeoutMs:500});let ready=false;
  for(let i=0;i<startupAttempts;i++){if(failure||processHandle.exitCode!==null)throw fail('local-anvil-start-failed');try{if(BigInt(await startup('eth_chainId'))!==BigInt(chainId))throw fail('local-anvil-chain-mismatch');ready=true;break;}catch{await new Promise(resolve=>setTimeout(resolve,100));}}
  if(!ready)throw fail('local-anvil-start-timeout');
  const anchor=await request('eth_getBlockByNumber',[hex(blockNumber),false]);if(anchor?.hash?.toLowerCase()!==blockHash.toLowerCase())throw fail('local-fork-anchor-mismatch');
  // State overlays are only for an isolated native-fixture receiver, never CLI preflight.
  if(stateFile){await importFixtureState(request,stateFile);if(!Number.isSafeInteger(stateTimestamp)||stateTimestamp<1)throw fail('fixture-timestamp-required');await request('evm_setTime',[stateTimestamp*1000]);await request('evm_mine',[]);}
  return {url:`http://127.0.0.1:${port}`,request,stateOverlay:Boolean(stateFile),close:async()=>{await stop(processHandle);await proxy.close();fs.rmSync(temp,{recursive:true,force:true});}};
 }catch(e){await stop(processHandle);await proxy.close();fs.rmSync(temp,{recursive:true,force:true});throw e;}
}
async function stop(child){if(!child||child.exitCode!==null)return;child.kill('SIGTERM');await Promise.race([new Promise(resolve=>child.once('exit',resolve)),new Promise(resolve=>setTimeout(resolve,1500))]);if(child.exitCode===null)child.kill('SIGKILL');}
async function simulateSequence({rpc,chainId,blockNumber,blockHash,executor,factory,validator,steps,gasPrice,expectedFactoryCodeHash,expectedValidatorCodeHash,stateFile,stateTimestamp},deps={}){
 if(!Array.isArray(steps)||steps.length<1||steps.length>8||steps.some(s=>ethers.getAddress(s.to)!==ethers.getAddress(factory)||s.value!=='0'||!ethers.isHexString(s.data)))throw fail('invalid-installation-sequence');
 const sandbox=await (deps.startAnvil||startAnvil)({rpc,chainId,blockNumber,blockHash,stateFile,stateTimestamp});
 try{
  const send=sandbox.request;
  for(const [address,expected]of [[factory,expectedFactoryCodeHash],[validator,expectedValidatorCodeHash]]){const code=await send('eth_getCode',[address,'latest']);if(code==='0x'||ethers.keccak256(code)!==expected)throw fail('local-simulation-runtime-mismatch');}
  await send('anvil_setBalance',[executor,hex(1000n*10n**18n)]);await send('anvil_impersonateAccount',[executor]);
  const rows=[];
  for(const step of steps){const tx={from:executor,to:factory,data:step.data,value:'0x0',gasPrice:hex(gasPrice)};const estimate=BigInt(await send('eth_estimateGas',[tx]));if(estimate<=0n||estimate>32000000n)throw fail('local-step-exceeds-chain-gas-limit');
   const bufferedGasLimit=(estimate*110n+99n)/100n+10000n,transactionGasLimit=bufferedGasLimit>32000000n?32000000n:bufferedGasLimit;const hash=await send('eth_sendTransaction',[{...tx,gas:hex(transactionGasLimit)}]);let receipt;for(let attempt=0;attempt<50;attempt++){receipt=await send('eth_getTransactionReceipt',[hash]);if(receipt)break;await new Promise(resolve=>setTimeout(resolve,100));}if(!receipt||BigInt(receipt.status)!==1n||BigInt(receipt.gasUsed)>transactionGasLimit){const error=fail('local-step-reverted');let trace;try{trace=await send('debug_traceTransaction',[hash,{tracer:'callTracer'}]);}catch{}error.localDetail={method:step.method,component:step.component,estimatedGas:estimate.toString(),transactionGasLimit:transactionGasLimit.toString(),usedGas:receipt?.gasUsed,status:receipt?.status,transactionHash:hash,revertOutput:trace?.output||trace?.returnValue,traceError:trace?.error};throw error;}
   rows.push({method:step.method,...(step.component===undefined?{}:{component:step.component}),to:factory,calldataHash:ethers.keccak256(step.data),calldataBytes:ethers.getBytes(step.data).length,transactionValue:'0',estimatedL2Gas:estimate.toString(),transactionGasLimit:transactionGasLimit.toString(),budgetedL2Gas:(BigInt(receipt.gasUsed)>estimate?BigInt(receipt.gasUsed):estimate).toString(),usedL2Gas:BigInt(receipt.gasUsed).toString()});
  }
  const completion=await (deps.verifyCompletion||verifyCompletion)(send,factory,steps);
  const postCompletion=deps.afterCompletion?await deps.afterCompletion({request:send,url:sandbox.url,completion,executor,factory,validator}):undefined;
  return {...(postCompletion===undefined?{}:{postCompletion}),completion,schema:'liquidhub.factory-sequential-gas.v1',chainId,blockNumber,blockHash,executor,factory,validator,expectedFactoryCodeHash,expectedValidatorCodeHash,stateOverlay:Boolean(sandbox.stateOverlay),fundingOverride:'local-only; actual executor balance checked separately',sequenceHash:stableHash(steps),steps:rows,localTransactionGasBuffer:'10% plus 10000 gas allows for timestamp changes in the mined block; funding budget uses max(node estimate, observed gas), followed by the separate 30% reserve.',scope:'Sequential transaction simulation in a disposable local EVM fork; no upstream transaction is sent. Anvil estimates cover L2 execution only; The received chain adapter separately prices data publication and operator fees.'};
 }finally{await sandbox.close();}
}
function gasBudget({simulation,l1,gasPrice,balance}){
 if(simulation.steps.length!==l1.length||gasPrice<=0n)throw fail('invalid-gas-quotation');
 const steps=simulation.steps.map((s,i)=>{if(s.calldataHash!==l1[i].calldataHash)throw fail('l1-calldata-binding-mismatch');const l2Wei=BigInt(s.budgetedL2Gas||s.estimatedL2Gas)*gasPrice,l1Wei=BigInt(l1[i].wei);return {...s,l2Wei:l2Wei.toString(),l1Wei:l1Wei.toString(),l1Quotes:l1[i].quotes,totalWei:(l2Wei+l1Wei).toString()};});
 const total=steps.reduce((sum,s)=>sum+BigInt(s.totalWei),0n),minimum=(total*130n+99n)/100n;
 return {method:'sequential-local-execution-plus-chain-publication-once',gasPriceWei:gasPrice.toString(),marginBps:3000,totalBeforeMarginWei:total.toString(),minimumWithMarginWei:minimum.toString(),nativeReserveWei:balance.toString(),sufficient:balance>=minimum,steps};
}
async function verifyCompletion(send,factory,steps){
 const f=new ethers.Interface(['function finish(bytes32)','function installers(bytes32) view returns(address)','function catalogue() view returns(address)','function installationDigest(bytes32) view returns(bytes32)','function verifyInstallation(bytes32,address,bytes32) view returns(bool)']);
 const call=async(to,iface,method,args=[])=>iface.decodeFunctionResult(method,await send('eth_call',[{to,data:iface.encodeFunctionData(method,args)},'latest']));
 if(steps.at(-1).method!=='finish')throw fail('sequence-must-complete-installation');const [id]=f.decodeFunctionData('finish',steps.at(-1).data),[installer]=await call(factory,f,'installers',[id]);if(installer===ethers.ZeroAddress)throw fail('completion-missing-installer');
 const i=new ethers.Interface(['function configured() view returns(bool)','function nextComponent() view returns(uint8)','function componentCount() view returns(uint8)','function suite() view returns(tuple(address pause,address vault,address rangeManager,address hedge,address engine,address module,address rebate))']);
 const [configured]=await call(installer,i,'configured'),[next]=await call(installer,i,'nextComponent'),[count]=await call(installer,i,'componentCount'),[suite]=await call(installer,i,'suite');if(!configured||next!==count||suite.vault===ethers.ZeroAddress)throw fail('completion-not-configured');
 const [catalogue]=await call(factory,f,'catalogue'),c=new ethers.Interface(['function isActivatedVault(address) view returns(bool)']),[active]=await call(catalogue,c,'isActivatedVault',[suite.vault]),[digest]=await call(factory,f,'installationDigest',[id]),[verified]=await call(factory,f,'verifyInstallation',[id,suite.vault,digest]);
 if(!active||!verified||digest===ethers.ZeroHash)throw fail('completion-not-activated');return {instanceId:id,installer,vault:suite.vault,catalogue,configured:true,components:Number(count),active:true,installationDigest:digest,verified:true};
}
async function importFixtureState(request,file){
 const json=JSON.parse(fs.readFileSync(file,'utf8'));
 const accounts=json.schema==='liquidhub.native-test-state.v1'?json.accounts:Object.entries(json.accounts||json.alloc||json).map(([address,value])=>({address,...value}));
 if(!Array.isArray(accounts)||accounts.length===0||accounts.length>10000)throw fail('invalid-fixture-state');
 for(const value of accounts){const key=value.address,address=ethers.getAddress(key.startsWith('0x')?key:'0x'+key);if(value.code&&value.code!=='0x')await request('anvil_setCode',[address,value.code]);if(value.balance!==undefined)await request('anvil_setBalance',[address,hex(value.balance)]);if(value.nonce!==undefined)await request('anvil_setNonce',[address,hex(value.nonce)]);
  const storage=Array.isArray(value.storage)?value.storage:Object.entries(value.storage||{}).map(([slot,value])=>({slot,value}));if(storage.length>100000)throw fail('fixture-storage-limit');
  for(const {slot,value:stored}of storage)await request('anvil_setStorageAt',[address,ethers.zeroPadValue(ethers.toBeHex(BigInt(slot)),32),ethers.zeroPadValue(ethers.toBeHex(BigInt(stored)),32)]);
 }
}

module.exports={verifyCompletion,importFixtureState,buildSequence,localClient,startAnvil,simulateSequence,gasBudget};

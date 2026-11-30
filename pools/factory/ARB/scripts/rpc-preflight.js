'use strict';
const http = require('node:http');
const fs = require('node:fs');
const crypto = require('node:crypto');
const {ethers} = require('../contract_commands');
const PROVIDERS = Object.freeze(['DRPC','ANKR','ALCHEMY']);
const READ_METHODS = new Set(['eth_chainId','net_version','eth_blockNumber','eth_call','eth_estimateGas','eth_getCode','eth_getBalance','eth_getStorageAt','eth_getTransactionCount','eth_getTransactionReceipt','eth_getTransactionByHash','eth_getBlockByNumber','eth_getBlockByHash','eth_getLogs','eth_gasPrice','eth_maxPriorityFeePerGas','eth_feeHistory']);
const NODE_INTERFACE = '0x00000000000000000000000000000000000000C8';
const NODE_ABI = new ethers.Interface(['function gasEstimateL1Component(address to,bool contractCreation,bytes data) payable returns (uint64 gasEstimateForL1,uint256 baseFee,uint256 l1BaseFeeEstimate)']);
const POOL_ABI = new ethers.Interface(['function slot0() view returns(uint160,int24,uint16,uint16,uint16,uint8,bool)','function liquidity() view returns(uint128)']);
const FEED_ABI = new ethers.Interface(['function decimals() view returns(uint8)','function description() view returns(string)','function underlyingFeed() view returns(address)','function latestRoundData() view returns(uint80,int256,uint256,uint256,uint80)']);
const hex = value => ethers.toQuantity(BigInt(value));
function fail(code) { const e = new Error(code); e.code = code; return e; }
async function bounded(operation, timeoutMs, code) {
 let timer;
 try { return await Promise.race([operation, new Promise((_,reject)=>{timer=setTimeout(()=>reject(fail(code)),timeoutMs);})]); }
 finally {clearTimeout(timer);}
}
function createRpc(url, label, {fetchImpl=fetch, timeoutMs=15000}={}) {
 let parsed;try{parsed=new URL(url);}catch{throw fail(`${label}:invalid-endpoint`);}
 if(parsed.protocol!=='https:' && !(parsed.protocol==='http:' && ['localhost','127.0.0.1','[::1]'].includes(parsed.hostname))) throw fail(`${label}:https-required`);
 let id=0;const active=new Set();let closed=false;
 return {label,close(){closed=true;for(const controller of active)controller.abort();},async request(method,params=[]) {
  if(closed)throw fail(`${label}:closed`);if(!READ_METHODS.has(method))throw fail(`${label}:read-only-method-required`);
  const controller=new AbortController();active.add(controller);const identity=++id, actual=++id;
  try {
   return await bounded((async()=>{
    const response=await fetchImpl(url,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify([{jsonrpc:'2.0',id:identity,method:'eth_chainId',params:[]},{jsonrpc:'2.0',id:actual,method,params}]),signal:AbortSignal.any([controller.signal,AbortSignal.timeout(timeoutMs)])});
    if(!response.ok)throw fail('http');
    const contentLength=Number(response.headers?.get?.('content-length')||0);if(contentLength>16*1024*1024)throw fail('oversize');
    let text='',size=0;
    if(response.body?.[Symbol.asyncIterator]){for await(const chunk of response.body){size+=chunk.length;if(size>16*1024*1024)throw fail('oversize');text+=Buffer.from(chunk).toString('utf8');}}
    else {text=await response.text();if(Buffer.byteLength(text)>16*1024*1024)throw fail('oversize');}
    const replies=JSON.parse(text);if(!Array.isArray(replies)||replies.length!==2)throw fail('batch');
    const a=replies.find(r=>r?.id===identity),b=replies.find(r=>r?.id===actual);
    if(!a||!b||a.jsonrpc!=='2.0'||b.jsonrpc!=='2.0'||a.error||!/^0x[0-9a-f]+$/i.test(a.result||''))throw fail('identity');
    if(b.error||!Object.hasOwn(b,'result'))throw fail('rpc-result');
    return {chainId:BigInt(a.result),result:b.result};
   })(),timeoutMs,`${label}:timeout`);
  } catch(e){throw fail(e?.code===`${label}:timeout`?e.code:`${label}:${method}:failed`);}finally{active.delete(controller);controller.abort();}
 }};
}
async function read(rpc,chainId,method,params=[]) {if(!READ_METHODS.has(method))throw fail('read-only-method-required');const r=await rpc.request(method,params);if(r.chainId!==BigInt(chainId))throw fail(`${rpc.label}:chain-mismatch`);return r.result;}
function stableHash(value){return ethers.sha256(Buffer.from(JSON.stringify(value)));}
function normalLogs(logs){if(!Array.isArray(logs))throw fail('invalid-logs');return logs.map(l=>{if(l.removed||!ethers.isHexString(l.blockHash,32)||!ethers.isHexString(l.transactionHash,32)||!Array.isArray(l.topics))throw fail('invalid-log');return {address:ethers.getAddress(l.address),blockHash:l.blockHash.toLowerCase(),transactionHash:l.transactionHash.toLowerCase(),logIndex:hex(l.logIndex),blockNumber:hex(l.blockNumber),topics:l.topics.map(t=>t.toLowerCase()),data:l.data.toLowerCase()};}).sort((a,b)=>Number(BigInt(a.blockNumber)-BigInt(b.blockNumber))||Number(BigInt(a.logIndex)-BigInt(b.logIndex)));}
function validBlock(block) {if(!block||!ethers.isHexString(block.hash,32)||!/^0x[0-9a-f]+$/i.test(block.number||'')||!/^0x[0-9a-f]+$/i.test(block.timestamp||''))throw fail('invalid-block');return block;}
function providerNames(rpcs){const names=Object.keys(rpcs||{}).filter(n=>rpcs[n]);if(names.length<2||names.length>5||names.some(n=>!(/^[A-Z][A-Z0-9_]{0,31}$/.test(n))))throw fail('two-to-five-independent-rpc-providers-required');return names;}
function assertDistinctEndpoints(rpcs){const seen=new Set();for(const name of providerNames(rpcs)){if(!rpcs?.[name])throw fail(`${name}:missing-endpoint`);let endpoint;try{endpoint=new URL(rpcs[name]);}catch{throw fail(`${name}:invalid-endpoint`);}endpoint.hash='';const identity=endpoint.hostname.toLowerCase().replace(/^www\./,'');if(seen.has(identity))throw fail('rpc-endpoints-must-be-distinct');seen.add(identity);}}
async function checkProviders({rpcs,configuration,chainId,historyBlocks,confirmedDepth=20,maxHeadLag=240,maxBlockAgeSeconds=180,now=Math.floor(Date.now()/1000),factory,validator,executor},deps={}) {
 if(!Number.isSafeInteger(chainId)||chainId<1)throw fail('invalid-chain');
 if(!Array.isArray(historyBlocks)||!historyBlocks.length||historyBlocks.some(n=>!Number.isSafeInteger(n)||n<1))throw fail('explicit-archive-blocks-required');
 assertDistinctEndpoints(rpcs);const providers=providerNames(rpcs),clients=Object.fromEntries(providers.map(label=>{if(!rpcs?.[label])throw fail(`${label}:missing-endpoint`);return [label,deps.clients?.[label]||createRpc(rpcs[label],label,deps)];}));
 try{const heads=await Promise.all(providers.map(async name=>validBlock(await read(clients[name],chainId,'eth_getBlockByNumber',['latest',false]))));
 const heights=heads.map(b=>Number(BigInt(b.number))),low=Math.min(...heights),high=Math.max(...heights);
 if(high-low>maxHeadLag||heads.some(b=>now-Number(BigInt(b.timestamp))>maxBlockAgeSeconds||Number(BigInt(b.timestamp))>now+30))throw fail('provider-head-stale-or-divergent');
 const checkedBlock=low-confirmedDepth;if(checkedBlock<=0||historyBlocks.some(n=>n>=checkedBlock))throw fail('archive-block-must-precede-current-block');
 const blocks=[checkedBlock,...new Set(historyBlocks)].sort((a,b)=>b-a), observations=[];
 const addresses=[configuration.dexPool,configuration.token0,configuration.token1,configuration.feed0,configuration.feed1,factory,validator].map(a=>ethers.getAddress(a));
 for(const name of providers){
  const rpc=clients[name], snapshots=[];
  const rawFeeds=await Promise.all([configuration.feed0,configuration.feed1].map(async wrapper=>{const raw=await read(rpc,chainId,'eth_call',[{to:wrapper,data:FEED_ABI.encodeFunctionData('underlyingFeed')},hex(checkedBlock)]);const feed=FEED_ABI.decodeFunctionResult('underlyingFeed',raw)[0];if(feed===ethers.ZeroAddress)throw fail(`${name}:invalid-underlying-feed`);return feed;}));
  for(const blockNumber of blocks){const tag=hex(blockNumber),block=validBlock(await read(rpc,chainId,'eth_getBlockByNumber',[tag,false]));if(Number(BigInt(block.number))!==blockNumber)throw fail(`${name}:wrong-block`);
   const current=blockNumber===checkedBlock, codeAddresses=current?[...addresses,...rawFeeds]:[...addresses.slice(0,3),...rawFeeds];
   const codes=await Promise.all(codeAddresses.map(async address=>{const code=await read(rpc,chainId,'eth_getCode',[address,tag]);if(!ethers.isHexString(code)||code==='0x')throw fail(`${name}:contract-code-unavailable`);return {address,hash:ethers.keccak256(code)};}));
   const calls=[{to:configuration.dexPool,data:POOL_ABI.encodeFunctionData('slot0')},{to:configuration.dexPool,data:POOL_ABI.encodeFunctionData('liquidity')}];
   for(const feed of current?[configuration.feed0,configuration.feed1]:rawFeeds)for(const method of ['decimals','description','latestRoundData'])calls.push({to:feed,data:FEED_ABI.encodeFunctionData(method)});
   const results=await Promise.all(calls.map(tx=>read(rpc,chainId,'eth_call',[tx,tag])));
   const slot=POOL_ABI.decodeFunctionResult('slot0',results[0]), liquidity=POOL_ABI.decodeFunctionResult('liquidity',results[1])[0];
   if(slot[0]<=0n||liquidity<=0n)throw fail(`${name}:inactive-market`);
   for(let i=0;i<2;i++){const decimals=FEED_ABI.decodeFunctionResult('decimals',results[2+i*3])[0], description=FEED_ABI.decodeFunctionResult('description',results[3+i*3])[0],round=FEED_ABI.decodeFunctionResult('latestRoundData',results[4+i*3]);
    if(decimals>18n||!/(?:\/|\s)USD\s*$/i.test(description)||round[1]<=0n||round[3]===0n||round[4]<round[0]||round[3]>BigInt(block.timestamp)||BigInt(block.timestamp)-round[3]>BigInt(i===0?configuration.maxAge0:configuration.maxAge1))throw fail(`${name}:invalid-or-stale-usd-feed`);
   }
   snapshots.push({blockNumber,blockHash:block.hash,timestamp:Number(BigInt(block.timestamp)),codes,callDigest:stableHash(results)});
  }
  const logWindows=[];
  for(const anchor of blocks){const fromBlock=Math.max(1,anchor-127),logs=normalLogs(await read(rpc,chainId,'eth_getLogs',[{address:configuration.dexPool,fromBlock:hex(fromBlock),toBlock:hex(anchor)}]));
   if(logs.some(l=>Number(BigInt(l.blockNumber))>anchor||Number(BigInt(l.blockNumber))<fromBlock||ethers.getAddress(l.address)!==ethers.getAddress(configuration.dexPool)))throw fail(`${name}:logs-outside-query`);
   logWindows.push({fromBlock,toBlock:anchor,count:logs.length,digest:stableHash(logs)});
  }
  const balance=BigInt(await read(rpc,chainId,'eth_getBalance',[executor,hex(checkedBlock)]));
  const executorCode=await read(rpc,chainId,'eth_getCode',[executor,hex(checkedBlock)]);if(executorCode!=='0x')throw fail('contract-executor-needs-its-own-transaction-envelope');
  const gasPrice=BigInt(await read(rpc,chainId,'eth_gasPrice',[]));if(gasPrice<=0n)throw fail(`${name}:invalid-gas-price`);
  observations.push({provider:name,head:heights[providers.indexOf(name)],snapshots,logsCount:logWindows.reduce((n,w)=>n+w.count,0),logWindows,logsDigest:stableHash(logWindows),balance:balance.toString(),gasPrice:gasPrice.toString()});
 }
 const anchor=observations[0];for(const row of observations.slice(1)){if(stableHash(row.snapshots)!==stableHash(anchor.snapshots)||row.logsDigest!==anchor.logsDigest||row.balance!==anchor.balance)throw fail('providers-disagree-on-canonical-state');}
 return {clients,chainId,checkedBlock,checkedBlockHash:anchor.snapshots[0].blockHash,balance:BigInt(anchor.balance),gasPrice:observations.reduce((m,r)=>BigInt(r.gasPrice)>m?BigInt(r.gasPrice):m,0n),observations};}catch(error){for(const client of Object.values(clients))client.close?.();throw error;}
}
async function quoteL1({clients,chainId,blockNumber,executor,steps}){
 require('./network-fees').adapter(chainId);
 const providers=providerNames(clients),rows=[];
 for(const step of steps){const quotes=await Promise.all(providers.map(async label=>{
  const fee=await require('./network-fees').quotePublication({chainId,blockNumber,from:executor,to:step.to,data:step.data,
   gasUsed:step.estimatedL2Gas||step.usedL2Gas||32000000,request:(method,params)=>read(clients[label],chainId,method,params)});
  return {provider:label,...fee};
 }));rows.push({method:step.method,calldataHash:ethers.keccak256(step.data),quotes,wei:quotes.reduce((m,r)=>BigInt(r.wei)>m?BigInt(r.wei):m,0n).toString()});}return rows;
}
async function readOnlyProxy(rpc,chainId){
 const token=crypto.randomBytes(24).toString('hex');
 const answer=async x=>{const id=x?.id??null;if(!READ_METHODS.has(x?.method)||!Array.isArray(x?.params||[]))return {jsonrpc:'2.0',id,error:{code:-32601,message:'Read-only RPC method required'}};try{return {jsonrpc:'2.0',id,result:await read(rpc,chainId,x.method,x.params||[])};}catch{return {jsonrpc:'2.0',id,error:{code:-32000,message:'Read-only fork source failed'}};}};
 const server=http.createServer(async(req,res)=>{res.setHeader('Content-Type','application/json');try{if(req.method!=='POST'||req.url!==`/${token}`)throw fail('request');let text='',size=0;for await(const chunk of req){size+=chunk.length;if(size>1024*1024)throw fail('size');text+=chunk;}const input=JSON.parse(text);if(Array.isArray(input)&&(input.length<1||input.length>100))throw fail('batch-size');const result=Array.isArray(input)?await Promise.all(input.map(answer)):await answer(input);res.end(JSON.stringify(result));}catch{res.statusCode=400;res.end(JSON.stringify({error:'Invalid read-only request'}));}});
 server.requestTimeout=35000;await new Promise((resolve,reject)=>{server.once('error',reject);server.listen(0,'127.0.0.1',resolve);});return {url:`http://127.0.0.1:${server.address().port}/${token}`,close:()=>new Promise(resolve=>{server.closeAllConnections();server.close(resolve);})};
}
function rpcEnvironment(file,environment=process.env){
 if(!file)return environment;const result={};const lines=fs.readFileSync(file,'utf8').split(/\r?\n/);
 for(const line of lines){const match=/^\s*(?:export\s+)?(FACTORY_(?:(?:DRPC|ANKR|ALCHEMY)_RPC_URL|RPC_URLS)|RPC_URL|RPC_BACKUP_[12])\s*=\s*(.*)$/.exec(line);if(!match)continue;const raw=match[2].trim();let value;if(raw.startsWith('"')){const quoted=/^"((?:\\.|[^"\\])*)"\s*(?:#.*)?$/.exec(raw);if(!quoted)throw fail('invalid-rpc-environment-quotation');try{value=JSON.parse('"'+quoted[1]+'"');}catch{throw fail('invalid-rpc-environment-quotation');}}else if(raw.startsWith("'")){const quoted=/^'([^']*)'\s*(?:#.*)?$/.exec(raw);if(!quoted)throw fail('invalid-rpc-environment-quotation');value=quoted[1];}else value=raw.split('#')[0].trim();result[match[1]]=value;
 }return result;
}
function rpcUrls(configuration){if(configuration.FACTORY_RPC_URLS){let urls;try{urls=JSON.parse(configuration.FACTORY_RPC_URLS);}catch{throw fail('invalid-rpc-provider-map');}assertDistinctEndpoints(urls);return urls;}return {DRPC:configuration.FACTORY_DRPC_RPC_URL||configuration.RPC_URL,ANKR:configuration.FACTORY_ANKR_RPC_URL||configuration.RPC_BACKUP_1,ALCHEMY:configuration.FACTORY_ALCHEMY_RPC_URL||configuration.RPC_BACKUP_2};}
function cascadeRpc(clients,chainId){return {label:'ARCHIVE_CASCADE',async request(method,params){for(const name of providerNames(clients)){try{const r=await clients[name].request(method,params);if(r.chainId===BigInt(chainId))return r;}catch{}}throw fail('archive-cascade-unavailable');}};}
module.exports={providerNames,assertDistinctEndpoints,rpcEnvironment,rpcUrls,cascadeRpc,PROVIDERS,NODE_INTERFACE,NODE_ABI,POOL_ABI,FEED_ABI,hex,fail,bounded,createRpc,read,stableHash,normalLogs,checkProviders,quoteL1,readOnlyProxy};

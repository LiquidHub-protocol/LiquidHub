'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),os=require('node:os'),path=require('node:path');
const {ethers,CONTRACT_NAMES,buildCommand,preparedMultichainJob,parseArgs}=require('../contract_commands');
const {loadJobs,readTasks,useful,executeTasks,MAX_ACTIONS}=require('./multichain-maintenance');
const abis=require('../abi.json');
const address=n=>'0x'+n.toString(16).padStart(40,'0');
const manifest={chainId:42161,contracts:Object.fromEntries(Object.entries(CONTRACT_NAMES).map(([k,name],i)=>[k,{name,address:address(i+1),codeHash:ethers.keccak256('0x6000')}]))};
test('proof jobs have explicit source/destination domains and cannot smuggle votes or native transfers',t=>{
 const dir=fs.mkdtempSync(path.join(os.tmpdir(),'governance-proof-jobs-'));t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));const file=path.join(dir,'packet.json');
 const save=jobs=>fs.writeFileSync(file,JSON.stringify({schema:'liquidhub.multichain.jobs.v1',chainId:42161,jobs}));
 save([{command:'checkpoint/exposure',args:[address(100),900]}]);assert.equal(loadJobs(file,42161).length,1);assert.deepEqual(preparedMultichainJob(file,0,'checkpoint/exposure',42161).args,[address(100),900]);
 assert.throws(()=>loadJobs(file,8453));assert.throws(()=>preparedMultichainJob(file,0,'multichain/exposure',42161));
 save([{command:'vote',args:[1,1]}]);assert.throws(()=>loadJobs(file,42161));
 for(const command of ['components/deploy','network/prepare','network/prove-safe']){save([{command,args:[]}]);assert.throws(()=>loadJobs(file,42161));}
 save([{command:'checkpoint/exposure',args:[address(100),900],value:'1'}]);assert.throws(()=>loadJobs(file,42161));
 assert.throws(()=>parseArgs(['checkpoint/exposure','--value','1']));
});
test('same root relay is skipped and automatic paid relay defaults disabled',async()=>{
 const action={command:'finality/relay',args:[{}, {}, [],42161,123,address(1)],value:'100'};
 const contracts={rollupOracle:{relayKey:async()=>ethers.ZeroHash,dispatched:async()=>false}};
 assert.equal(await useful(action,contracts),false);assert.equal(await useful(action,contracts,{allowRelay:true,maxRelayFeeWei:'99'}),false);
 assert.equal(await useful(action,contracts,{allowRelay:true,maxRelayFeeWei:'100'}),true);contracts.rollupOracle.dispatched=async()=>true;
 assert.equal(await useful(action,contracts,{allowRelay:true,maxRelayFeeWei:'100'}),false);
});
test('already published checkpoints and completed epochs create no recurring transactions',async()=>{
 const contracts={checkpointJournal:{commitments:async()=>ethers.id('present')},exposureHub:{epochs:async()=>({complete:true})}};
 assert.equal(await useful({command:'checkpoint/exposure',args:[address(100),900]},contracts),false);
 assert.equal(await useful({command:'multichain/seal-epoch',args:[900,16]},contracts),false);
});
test('Arbitrum-only launch does not create Ethereum/root traffic',async()=>{
 const result=await readTasks({manifest,contracts:{exposureHub:{chainCount:async()=>0},checkpointJournal:{commitments:async()=>{throw Error('must not read');}}},provider:{getBlock:async()=>({timestamp:10000})},wallets:[address(100)]});assert.deepEqual(result.actions,[]);
});
test('keeper proof/exposure work remains possible with empty bounty budget and caps its own cycle',async()=>{
 const job={command:'checkpoint/exposure',args:[address(100),900]};const cmd=buildCommand(job.command,job.args,manifest,abis);
 let calls=0;const results=await executeTasks(Array(MAX_ACTIONS+10).fill(job),{
  contracts:{checkpointJournal:{commitments:async()=>ethers.ZeroHash}},manifest,abis,provider:{getCode:async()=> '0x6000',call:async()=>{calls++;return cmd.iface.encodeFunctionResult(cmd.fragment,[ethers.id('key'),[900,1,0,0,0,0,true,900]]);}}
 });
 assert.equal(calls,MAX_ACTIONS);assert.equal(results.length,MAX_ACTIONS);assert(results.every(r=>r.simulated));
});
test('a public partial aggregation page is not mistaken for an idempotent false result',async()=>{
 const job={command:'multichain/refresh',args:[address(100),900,16]},cmd=buildCommand(job.command,job.args,manifest,abis);let writes=0;
 const results=await executeTasks([job],{contracts:{exposureHub:{refreshWork:async()=>true}},manifest,abis,send:true,signer:{address:address(200)},
  provider:{getCode:async()=> '0x6000',call:async()=>cmd.iface.encodeFunctionResult(cmd.fragment,[false])},sender:{execute:async(c,prepare)=>{assert.ok(await prepare());writes++;return{transactionHash:ethers.id('page')};}}});
 assert.equal(writes,1);assert.ok(results[0].transactionHash);
});
test('a packet larger than one transaction budget advances instead of retrying only its first page forever',async()=>{
 const jobs=Array.from({length:40},(_,i)=>({command:'checkpoint/exposure',args:[address(i+100),900]}));
 const provider={getBlock:async()=>({timestamp:10000})};
 const contracts={checkpointJournal:{commitments:async()=>ethers.ZeroHash}};
 const first=await readTasks({contracts,provider,manifest,jobs});assert.equal(first.actions.length,32);assert.equal(first.jobCursor,32);
 const second=await readTasks({contracts,provider,manifest,jobs,jobCursor:first.jobCursor});assert.equal(second.actions[0].args[0],address(132));
});
test('an explicit CLI send cannot spend more than the default 0.001 ETH relay fee without an override',async t=>{
 const dir=fs.mkdtempSync(path.join(os.tmpdir(),'governance-relay-cap-'));t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));const file=path.join(dir,'manifest.json');fs.writeFileSync(file,JSON.stringify({schemaVersion:1,chainId:1,contracts:{}}));
 const {run}=require('../contract_commands');
 await assert.rejects(run(['finality/relay','--manifest',file,'--send','--value','1000000000000001'],{}),/operator cap/);
});
test('completed proof jobs do not starve new local checkpoint work',async()=>{
 const wallet=address(100);let queries=0;
 const contracts={exposureHub:{chainCount:async()=>1,chainRevision:async()=>1,snapshotTime:async()=>0,rounds:async()=>({checkpointTime:0,cursor:0,revision:1,startedAt:0})},
  checkpointJournal:{commitments:async()=>{queries++;return queries===1?ethers.id('already published'):ethers.ZeroHash;}},exposure:{historicalExposure:async()=>({valid:true})}};
 const result=await readTasks({contracts,provider:{getBlock:async()=>({timestamp:10000})},manifest:{...manifest,multichain:{sourceOnly:true}},wallets:[wallet],jobs:[{command:'checkpoint/exposure',args:[wallet,900]}]});
 assert.equal(result.actions.length,1);assert.equal(result.actions[0].args[1],9900);
});
test('the Arbitrum Hub reads native history without redundant periodic source commitments',async()=>{
 const contracts={exposureHub:{chainCount:async()=>1,chainRevision:async()=>1,snapshotTime:async()=>0,rounds:async()=>({checkpointTime:0,cursor:0,revision:1,startedAt:0})},
  exposure:{historicalExposure:async()=>({valid:true})},checkpointJournal:{commitments:async()=>{throw Error('No native Arbitrum checkpoint write required');}}};
 const result=await readTasks({contracts,provider:{getBlock:async()=>({timestamp:10000})},manifest,wallets:[address(100)]});assert.deepEqual(result.actions,[]);
});
test('a source-only keeper refreshes expired native quotes before publishing its checkpoint, without a company bot',async()=>{
 const wallet=address(100);let valid=false,partial=0n;
 const source={nativeSnapshot:async()=>[50000000000n,valid,0n,0n],refreshRound:async()=>({cursor:partial}),historicalExposure:async()=>({valid:true})};
 const contracts={exposure:source,checkpointJournal:{commitments:async()=>ethers.ZeroHash}};
 const opts={contracts,provider:{getBlock:async()=>({timestamp:10000})},manifest:{...manifest,multichain:{sourceOnly:true}},wallets:[wallet]};
 assert.equal((await readTasks(opts)).actions[0].command,'checkpoint/refresh-source');
 assert.equal(await useful({command:'checkpoint/refresh-source',args:[wallet]},contracts),true);
 valid=true;assert.equal((await readTasks(opts)).actions[0].command,'checkpoint/exposure');
 assert.equal(await useful({command:'checkpoint/refresh-source',args:[wallet]},contracts),false);
 partial=16n;assert.equal((await readTasks(opts)).actions[0].command,'checkpoint/refresh-source');
});
test('partial multichain rounds resume from the checkpoint field decoded by the exported ABI',async()=>{
 const wallet=address(100),iface=new ethers.Interface(abis.MultichainExposureHub);
 const values={checkpointTime:9000n,revision:1n,cursor:1n,startedAt:9500n};
 const encoded=iface.encodeFunctionResult('rounds',iface.getFunction('rounds').outputs.map(output=>output.type==='bool'?true:values[output.name]??0n));
 const round=iface.decodeFunctionResult('rounds',encoded);
 const contracts={exposureHub:{chainCount:async()=>1,chainRevision:async()=>1,snapshotTime:async()=>0,rounds:async()=>round,
  refreshWork:async(w,time,maximum)=>{assert.equal(w,wallet);assert.equal(time,9000);assert.equal(maximum,16);return true;}},
  exposure:{historicalExposure:async()=>({valid:true})},checkpointJournal:{}};
 const result=await readTasks({contracts,provider:{getBlock:async()=>({timestamp:10000})},manifest,wallets:[wallet]});
 assert.deepEqual(result.actions,[{command:'multichain/refresh',args:[wallet,9000,16],value:'0'}]);
});

test('a rotated seat completes one prior wallet through its handoff, with fresh checks before sending',async()=>{
 const member=address(101),previous=address(100),other=address(102);
 let horizon=9000n,reference=10800n,active=true,proven=true,owner=member,segment=5n;
 const inspected=[],refs=[];
 const contracts={
  membership:{financialClock:async wallet=>{inspected.push(wallet);return 7n;},memberSeat:async()=>2n,seats:async()=>({wallet:owner,active})},
  timeHistory:{walletClocks:async id=>{assert.equal(id,7n);return{segment};},handoffSegments:async id=>{assert.equal(id,5n);return{wallet:previous,until:9500n};}},
  exposureHub:{chainCount:async()=>1,chainRevision:async()=>1,snapshotTime:async()=>reference,rounds:async()=>({}),
   financialHorizon:async wallet=>{assert.equal(wallet,previous);return horizon;},
   refreshWork:async(wallet,time)=>{refs.push([wallet,time]);return wallet===previous&&proven;}},
  exposure:{historicalExposure:async()=>({valid:false})},checkpointJournal:{}};
 const opts={contracts,provider:{getBlock:async()=>({timestamp:12000})},manifest,wallets:[member]};
 const {actions}=await readTasks(opts);
 assert.deepEqual(actions,[{command:'multichain/refresh',args:[previous,10800,16],value:'0',handoff:{member,until:9500}}]);
 const action=actions[0];
 assert.equal(await useful(action,contracts),true);
 const hubInterface=new ethers.Interface(abis.MultichainExposureHub);
 const results=await executeTasks(actions,{contracts,manifest,abis,send:true,signer:{address:other},
  provider:{getCode:async()=>'0x6000',call:async()=>hubInterface.encodeFunctionResult('refreshAt',[true])},
  sender:{execute:async(_key,request)=>{horizon=9500n;assert.equal(await request(),null);return{skipped:'Completed by another keeper'};}}});
 assert.equal(results[0].skipped,'Completed by another keeper');
 horizon=9500n;
 assert.equal(await useful(action,contracts),false);
 const covered=await readTasks(opts);assert.deepEqual(covered.actions,[]);assert.deepEqual(covered.handoffHistory,[]);
 horizon=9000n;reference=9000n;
 refs.length=0;assert.deepEqual((await readTasks(opts)).actions,[]);assert.deepEqual(refs,[]);
 reference=10800n;proven=false;
 const waiting=await readTasks(opts);assert.deepEqual(waiting.actions,[]);assert.deepEqual(waiting.handoffHistory,[{member,wallet:previous,through:9500}]);assert.equal(await useful(action,contracts),false);
 proven=true;active=false;assert.equal(await useful(action,contracts),false);
 active=true;owner=other;assert.equal(await useful(action,contracts),false);
 owner=member;segment=0n;assert.equal(await useful(action,contracts),false);
 assert.ok(inspected.every(wallet=>wallet===member));
});

test('remote market protection keeper imports only a new finalized observation',async()=>{
 const {marketSlot}=require('./prepare-protection-market.cjs');
 const hash=ethers.id('installed configuration'),slot=marketSlot(hash,0);
 assert.notEqual(slot,marketSlot(hash,1));
 assert.notEqual(slot,marketSlot(ethers.id('another configuration'),0));
 const proof={command:'network/prove-protection-market',args:[hash,0,[8453,hash,hash,address(8),hash,[]],[]]};
 for(const progress of [true,false]){
  const contracts={mirrorConstructor:{proveProtectionMarket:{staticCall:async(...args)=>{assert.deepEqual(args,proof.args);return progress;}}}};
  assert.equal(await useful(proof,contracts,{}),progress);
 }
 const command=buildCommand(proof.command,proof.args,manifest,abis);
 assert.equal(command.target,'mirrorConstructor');
 assert.equal(new ethers.Interface(abis.RemoteFamilyMirrorConstructor).parseTransaction(command).name,'proveProtectionMarket');
});

test('operator prepares the source market check and the exact finalized storage proof without signing', async()=>{
 const {prepareMarket,marketSlot}=require('./prepare-protection-market.cjs');
 const raw='0xcafe',code='0x6000',instance=ethers.id('pool'),hash=ethers.keccak256(raw),modelId=ethers.id('model');
 const blockHash=ethers.id('block'),network=ethers.id('network'),codeHash=ethers.keccak256(code),profile=0;
 const remote={chainId:8453n,validator:address(2),validatorCodeHash:codeHash,profile};
 const srcInterface=new ethers.Interface(abis.NativeV3StartupValidation);
 const dstInterface=new ethers.Interface(abis.RemoteFamilyMirrorConstructor);
 const review=[address(4),codeHash,1n,[modelId]], proof=['0x01'];
 const targets={
  PoolCatalogue:{finalizedInstallation:async()=>true,authorization:async()=>({request:{modelId,configurationHash:hash,chainId:8453n}}),
   model:async()=>[{validator:address(1)}],admissionRegistry:async()=>address(4),configuration:async()=>raw},
  GovernanceRemoteFamilyMirror:{remoteModel:async()=>remote,publisher:async()=>address(6)},
  GovernanceAdmissionRegistry:{chains:async()=>({network}),networkAdmissions:async()=>address(7)},
  GovernanceNetworkAdmissions:{mirrors:async()=>true,commandJournal:async()=>address(8)},
  GovernanceCommandJournal:{installationDependencyReview:async()=>({toArray:()=>review})},
  UniswapV3SuiteValidator:{marketRisk:async()=>address(9)},UniswapV3MarketRisk:{startupValidation:async()=>address(10)},
  NativeV3StartupValidation:{target:address(10),interface:srcInterface,observeProtectionMarket:{staticCall:async(...args)=>assert.deepEqual(args,[remote.validator,raw,profile,review])}},
  RemoteFamilyMirrorConstructor:{target:address(6),interface:dstInterface,proveProtectionMarket:{staticCall:async()=>true}}
 };
 const source={getNetwork:async()=>({chainId:8453n}),getCode:async()=>code,getBlock:async()=>({hash:blockHash,number:10}),
  send:async(method,args)=>{assert.equal(method,'eth_getProof');assert.deepEqual(args,[remote.validator,[marketSlot(hash,profile)],'0xa']);
   return {address:remote.validator,codeHash,accountProof:proof,storageProof:[{key:marketSlot(hash,profile),proof}]};}};
 const options={catalogueAddress:address(1),instance,source,hub:{getNetwork:async()=>({chainId:42161n}),getBlockNumber:async()=>105},contractAt:(_,name)=>targets[name]};
 const first=await prepareMarket(options);
 assert.equal(first.transaction.to,address(10));
 assert.equal(srcInterface.parseTransaction(first.transaction).name,'observeProtectionMarket');
 const packet=await prepareMarket({...options,blockHash});
 assert.equal(packet.transaction.to,address(6));assert.equal(packet.jobPacket.jobs.length,1);
 assert.equal(dstInterface.parseTransaction(packet.transaction).args[2].account,remote.validator);
 targets.RemoteFamilyMirrorConstructor.proveProtectionMarket.staticCall=async()=>false;
 assert.equal((await prepareMarket({...options,blockHash})).transaction,null);
 source.getCode=async()=>'0x01';
 await assert.rejects(prepareMarket(options),/runtime mismatch/);
});

test('a remote keeper proof is only submitted once while it brings a new finalized observation',async()=>{
 const action={command:'pool/prove-remote-keeper',args:[1,2,3,4,5]};
 for(const newer of [true,false]){
  const contracts={addressReview:{proveRemoteKeeper:{staticCall:async(...args)=>{assert.deepEqual(args,action.args);return newer;}}}};
  assert.equal(await useful(action,contracts),newer);
 }
});

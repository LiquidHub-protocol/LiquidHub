'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {executeActions,maintenanceActions,readSnapshot}=require('./engine');
const {buildCommand,CONTRACT_NAMES,ethers}=require('../contract_commands');
const abis=require('../abi.json');

test('admission cleanup uses one bounded FIFO step and refreshes deferred candidates',()=>{
 const application={submittedAt:1,sessionAt:1,ballot:0,queued:true};
 const result=maintenanceActions({timestamp:300000,admissionQueueLength:40,admissionCapacity:20,applications:[
  {id:1,application,active:true,qualified:true,deferred:false},
  {id:2,application,active:true,qualified:true,deferred:true},
  {id:3,application,active:true,qualified:false,deferred:true},
 ]});
 assert.deepEqual(result.filter(a=>a.command.startsWith('application/')),[{command:'application/queue',args:['2']},{command:'application/process',args:[32]}]);
 assert.equal(maintenanceActions({timestamp:300000,admissionQueueLength:40,admissionCapacity:0}).some(a=>a.command==='application/process'),true);
 assert.equal(maintenanceActions({timestamp:300000,readyCount:3,technicalReady:false}).some(a=>a.command==='proposal/open-next'),false);
});

test('recovery and admission commands expose exactly the compiled public selectors without sending',()=>{
 const manifest={chainId:42161,contracts:Object.fromEntries(Object.entries(CONTRACT_NAMES).map(([k,name],i)=>[k,{name,address:'0x'+(i+1).toString(16).padStart(40,'0')}]))};
 const wallet='0x'+'7'.repeat(40);
 for(const [command,args,method]of [
  ['application/process',[32],'processAdmissions'],
  ['members/recovery-configure',[wallet],'configureWalletRecovery'],
  ['members/recovery-request',[2,wallet],'requestWalletRecovery'],
  ['members/recovery-cancel',[],'cancelWalletRecovery'],
  ['members/recovery-execute',[2],'executeWalletRecovery'],
 ]){
  const cmd=buildCommand(command,args,manifest,abis);
  assert.equal(cmd.method,method);assert.equal(cmd.readOnly,false);
  const parsed=cmd.iface.parseTransaction({data:cmd.data});
  assert.equal(parsed.name,method);assert.equal(ethers.isHexString(cmd.data),true);
 }
});

test('keepers only complete a matured personal request; never choose or request a replacement',()=>{
 const r={owner:'0x1111',replacement:'0x2222',requestedAt:100};
 const member={id:2,wallet:r.owner,active:true,eligible:true,founder:false,recovery:r,recoveryQualified:true,qualification:{checkedAt:800000}};
 assert.deepEqual(maintenanceActions({timestamp:604900,members:[member]}).filter(a=>a.command.startsWith('members/recovery')),[{command:'members/recovery-execute',args:['2']}]);
 for(const m of [{...member,founder:true},{...member,eligible:false},{...member,recoveryQualified:false},{...member,recovery:{...r,owner:'0x9999'}}])assert.equal(maintenanceActions({timestamp:604900,members:[m]}).some(a=>a.command==='members/recovery-execute'),false);
 assert.equal(maintenanceActions({timestamp:604899,members:[member]}).some(a=>a.command==='members/recovery-execute'),false);
});

test('a nonempty admission queue and a queued proposal produce a block-pinned snapshot',async()=>{
 const at=a=>assert.equal(a.blockTag,123);
 const contracts={
  governance:{closedTechnicalCount:async a=>{at(a);return 0;},readyCount:async a=>{at(a);return 1;},maintenanceProposalCount:async a=>{at(a);return 1;},maintenanceProposalId:async(index,a)=>{at(a);assert.equal(index,0);return 1;},
   proposal:async(_id,a)=>{at(a);return{order:0,start:0,result:0,queued:true,proposerSeat:2};},proposalSnapshots:async()=>0,challenge:async(_id,a)=>{at(a);return{result:0};},
   nextTechnicalOpening:async(_seat,a)=>{at(a);return 900;},assertDecisionValid:async(_id,a)=>{at(a);},openedAt:async a=>{at(a);return 100;}
  },
  membership:{seatCount:async a=>{at(a);return 0;},applicationCount:async a=>{at(a);return 1;},admissionQueueLength:async a=>{at(a);return 1;},
   sessionApplications:async(session,a)=>{at(a);assert.equal(session,1);return 5;},applications:async(_id,a)=>{at(a);return{wallet:ethers.ZeroAddress,ballot:0};},
   activeApplication:async(_wallet,a)=>{at(a);return 0;},admissionDeferred:async(_id,a)=>{at(a);return false;},qualified:async(_wallet,a)=>{at(a);return false;}
  },
  catalogue:{instanceCount:async a=>{at(a);return 0;},modelCount:async a=>{at(a);return 0;}}
 };
 const snapshot=await readSnapshot(contracts,{getBlock:async()=>({number:123,timestamp:1000})});
 assert.equal(snapshot.technicalReady,true);assert.equal('admissionCapacity' in snapshot,false);
 const actions=maintenanceActions(snapshot);
 assert.equal(actions.filter(a=>a.command==='proposal/open-next').length,1);
 assert.equal(actions.filter(a=>a.command==='application/process').length,1);
});

test('seat one keeps its ordinary deadline and only the active factory ballot skips the author interval',async()=>{
 const createdAt=1000,deadline=createdAt+30*86400;
 let now=deadline-1,factory=false;
 const contracts={governance:{closedTechnicalCount:async()=>0,readyCount:async()=>1,
  maintenanceProposalCount:async()=>1,maintenanceProposalId:async()=>42,
  proposal:async()=>({action:factory?11:0,founderFactory:factory,createdAt,order:0,start:0,result:0,queued:true,proposerSeat:1}),
  proposalSnapshots:async()=>0,challenge:async()=>({result:0}),
  nextTechnicalOpening:async(seat,at)=>{assert.equal(Number(seat),1);assert.equal(at.blockTag,123);return factory?0:deadline;},
  assertDecisionValid:async()=>true},
  membership:{seatCount:async()=>0,applicationCount:async()=>0,admissionQueueLength:async()=>0},
  catalogue:{instanceCount:async()=>0,modelCount:async()=>0}};
 const provider={getBlock:async()=>({number:123,timestamp:now})};
 const openings=async()=>maintenanceActions(await readSnapshot(contracts,provider))
   .filter(action=>action.command==='proposal/open-next').length;
 assert.equal(await openings(),0);
 now=deadline;
 assert.equal(await openings(),1);
 factory=true;
 now=createdAt+48*3600-1;
 assert.equal(await openings(),0);
 now++;
 assert.equal(await openings(),1);
});

test('a linked prerequisite follows the seat deadline read from the contract and keeps its discussion',async()=>{
 let now=1000+48*3600-1;
 let authorDeadline=0;
 const contracts={governance:{closedTechnicalCount:async()=>0,readyCount:async()=>1,
  maintenanceProposalCount:async()=>1,maintenanceProposalId:async()=>42,
  proposal:async()=>({action:16,createdAt:1000,order:0,start:0,result:0,queued:true,proposerSeat:2}),
  proposalSnapshots:async()=>0,challenge:async()=>({result:0}),
  nextTechnicalOpening:async seat=>{assert.equal(Number(seat),2);return authorDeadline;},
  assertDecisionValid:async()=>true},
  membership:{seatCount:async()=>0,applicationCount:async()=>0,admissionQueueLength:async()=>0},
  catalogue:{instanceCount:async()=>0,modelCount:async()=>0}};
 const provider={getBlock:async()=>({number:123,timestamp:now})};
 const openings=async()=>maintenanceActions(await readSnapshot(contracts,provider))
   .filter(action=>action.command==='proposal/open-next').length;
 assert.equal(await openings(),0);
 now++;
 assert.equal(await openings(),1);
 authorDeadline=now+86400;
 assert.equal(await openings(),0);
 now=authorDeadline;
 assert.equal(await openings(),1);
});

test('pool discussion does not spend keeper gas before 48 hours and records expiry after seven days',async()=>{
 let now=1000;
 const contracts={governance:{closedTechnicalCount:async()=>0,readyCount:async()=>1,maintenanceProposalCount:async()=>1,maintenanceProposalId:async()=>1,
  proposal:async()=>({action:11,createdAt:1000,order:0,start:0,result:0,queued:true,proposerSeat:2}),proposalSnapshots:async()=>0,challenge:async()=>({result:0}),nextTechnicalOpening:async()=>0,assertDecisionValid:async()=>true},
  membership:{seatCount:async()=>0,applicationCount:async()=>0,admissionQueueLength:async()=>0},catalogue:{instanceCount:async()=>0,modelCount:async()=>0}};
 const provider={getBlock:async()=>({number:123,timestamp:now})};
 for(now of [1000,1000+48*3600-1]){
  const snapshot=await readSnapshot(contracts,provider);assert.equal(snapshot.technicalReady,false);
  assert.equal(maintenanceActions(snapshot).some(a=>a.command==='proposal/open-next'),false);
 }
 for(now of [1000+48*3600,1000+7*86400]){
  const snapshot=await readSnapshot(contracts,provider);assert.equal(snapshot.technicalReady,true);
  assert.equal(maintenanceActions(snapshot).filter(a=>a.command==='proposal/open-next').length,1);
 }
 now=1000+30*86400;
 contracts.governance.proposal=async()=>({action:11,createdAt:1000,continuation:true,order:0,start:0,result:0,queued:true,proposerSeat:2});
 const continued=await readSnapshot(contracts,provider);
 assert.equal(continued.technicalReady,true);
});

test('an unknown sole FIFO head cannot make the signer pay for unchanged no-op cycles',async()=>{
 let readable=false;
 const clientError=Object.assign(new Error('candidate unavailable'),{code:'CALL_EXCEPTION',data:ethers.id('ClientUnavailable()').slice(0,10)});
 const contracts={governance:{closedTechnicalCount:async()=>0,readyCount:async()=>1,maintenanceProposalCount:async()=>1,
  maintenanceProposalId:async()=>1,proposal:async()=>({action:19,createdAt:100,order:0,start:0,result:0,queued:true,proposerSeat:2}),
  proposalSnapshots:async()=>0,challenge:async()=>({result:0}),nextTechnicalOpening:async()=>0,
  assertDecisionValid:async()=>{if(!readable)throw clientError;}},
  membership:{seatCount:async()=>0,applicationCount:async()=>0,admissionQueueLength:async()=>0},
  catalogue:{instanceCount:async()=>0,modelCount:async()=>0}};
 const provider={getBlock:async()=>({number:123,timestamp:100+48*3600})};
 for(let cycle=0;cycle<2;cycle++){
  const snapshot=await readSnapshot(contracts,provider);
  assert.equal(snapshot.technicalReady,false);
  assert.deepEqual(maintenanceActions(snapshot),[]);
 }
 readable=true;
 const recovered=await readSnapshot(contracts,provider);
 assert.equal(recovered.technicalReady,true);
 assert.equal(maintenanceActions(recovered).filter(a=>a.command==='proposal/open-next').length,1);
});

test('a valid peer still advances the FIFO behind an unavailable candidate',()=>{
 const proposals=[
  {id:1,valid:undefined,proposal:{action:19,result:0,start:0,queued:true,createdAt:100,proposerSeat:2}},
  {id:2,valid:true,proposal:{action:0,result:0,start:0,queued:true,createdAt:100,proposerSeat:3}}
 ];
 assert.equal(maintenanceActions({timestamp:1000,readyCount:2,technicalReady:true,proposals}).filter(a=>a.command==='proposal/open-next').length,2);
});

test('missing financial reference waits for a binding ballot but lets an advisory peer advance', async () => {
  const timestamp = 200_000;
  let reference = 0;
  let queued = [1];
  let reads = 0;
  const contracts = {
    governance: {
      closedTechnicalCount: async () => 0, readyCount: async () => queued.length,
      maintenanceProposalCount: async () => queued.length, maintenanceProposalId: async i => queued[i],
      proposal: async id => ({ action: id === 1 ? 1 : 0, queued: true, start: 0, result: 0, proposerSeat: id + 1 }),
      proposalSnapshots: async () => 0, challenge: async () => ({ result: 0 }),
      nextTechnicalOpening: async () => 0, assertDecisionValid: async () => {}
    },
    membership: { seatCount: async () => 0, applicationCount: async () => 0, admissionQueueLength: async () => 0 },
    catalogue: { instanceCount: async () => 0, modelCount: async () => 0 },
    exposure: { snapshotTime: async at => { assert.equal(at.blockTag, 42); reads++; return reference; } }
  };
  const provider = { getBlock: async () => ({ number: 42, timestamp }) };
  const opens = async () => maintenanceActions(await readSnapshot(contracts, provider))
    .filter(action => action.command === 'proposal/open-next').length;
  assert.equal(await opens(), 0);
  queued = [1, 2];
  assert.equal(await opens(), 2);
  queued = [1];
  reference = timestamp;
  assert.equal(await opens(), 1);
  assert.equal(reads, 3);
});

test('an unreadable dossier with a prepared electorate cannot spend on repeated snapshots',()=>{
 const proposal={action:19,result:0,start:0,queued:false,createdAt:100,proposerSeat:2};
 const electorate={complete:true,seats:100,cursor:100,totalEligible:100,membershipRevision:'3'};
 const snapshot={timestamp:1000,membershipRevision:'3',proposals:[{id:1,proposal,valid:undefined,electorate,financialReady:true}]};
 assert.equal(maintenanceActions(snapshot).some(a=>a.command==='electorate/process'),false);
 snapshot.proposals[0].valid=true;
 assert.equal(maintenanceActions(snapshot).some(a=>a.command==='electorate/process'),true);
});

function financialOutageFixture() {
  const wallet = n => '0x' + n.toString(16).padStart(40, '0');
  const failures = new Map();
  const now = 200_000;
  let advisory = true;
  const checked = (key, value, at) => {
    assert.equal(at.blockTag, 42);
    if (failures.has(key)) throw Object.assign(new Error(key), {code: failures.get(key)});
    return value;
  };
  const contracts = {
    governance: {
      closedTechnicalCount: async () => 0, readyCount: async () => advisory ? 2 : 1,
      maintenanceProposalCount: async () => advisory ? 2 : 1, maintenanceProposalId: async i => i + 1,
      proposal: async id => ({action:id === 1 ? 1 : 0, result:0, queued:true, start:0, proposerSeat:id+1}),
      proposalSnapshots: async id => id === 1 ? 11 : 0, challenge: async () => ({}),
      nextTechnicalOpening: async () => 0, assertDecisionValid: async () => {},
      walletRecovery: async () => ({requestedAt:0}),
      isEligibleMember: async (w, at) => checked(w === wallet(2) ? 'member' : 'founder', true, at),
    },
    snapshots:{snapshot:async () => ({complete:false, totalEligible:50, membershipRevision:1})},
    capitalSnapshots:{snapshot:async () => ({valid:false, revision:1n})},
    exposure: {
      walletSourceCount: async () => 1, snapshotTime: async () => now,
      votingRevision: async at => checked('revision', 2n, at),
      capital: async (w, at) => checked(w === wallet(3) ? 'applicantCapital' : 'fundedCapital',
        {nonzero:1n, credited:500n * 10n ** 8n}, at),
    },
    membership: {
      revision:async () => 1, seatCount:async () => 2, seats:async id => ({wallet:wallet(id),active:true}),
      account:async () => ({checkedAt:0}), admissionQueueLength:async () => 0, applicationCount:async () => 2,
      applications:async id => ({wallet:wallet(id+2),ballot:0,queued:false}),
      activeApplication:async w => BigInt(w) - 2n, admissionDeferred:async () => false,
      qualified:async (w, at) => checked(w === wallet(4) ? 'applicantQualification' : 'qualified', true, at),
    },
    catalogue:{instanceCount:async () => 0,modelCount:async () => 0},
  };
  const provider = {getBlock:async () => ({number:42,timestamp:now})};
  return {contracts, provider, failures, wallet, setAdvisory: value => { advisory = value; }};
}

test('a full cycle preserves advisory work during wallet, applicant and prepared capital read failures, then resumes', async () => {
  const {contracts, provider, failures, wallet, setAdvisory} = financialOutageFixture();
  for (const key of ['member','applicantCapital','applicantQualification','revision']) failures.set(key, 'CALL_EXCEPTION');
  const snapshot = await readSnapshot(contracts, provider);
  assert.equal(snapshot.members.find(member => member.wallet === wallet(2)).eligible, null);
  assert.deepEqual(snapshot.applications.map(a => a.qualified), [null,null]);
  assert.equal(snapshot.proposals[0].financialReady, null);
  const actions = maintenanceActions(snapshot);
  assert.deepEqual(actions.map(a => a.command), ['proposal/open-next','proposal/open-next']);
  const iface = new ethers.Interface(abis.TechnicalGovernance);
  const manifest = {chainId:42161, contracts:{governance:{name:'TechnicalGovernance',address:wallet(10)}}};
  provider.call = async tx => {
    assert.equal(tx.to, ethers.getAddress(wallet(10)));
    assert.equal(iface.parseTransaction({data:tx.data}).name, 'openNextTechnical');
    return iface.encodeFunctionResult('openNextTechnical', [2]);
  };
  const results = await executeActions(actions, {manifest, abis, provider});
  assert.ok(results.every(result => result.simulated === true));
  setAdvisory(false);
  assert.deepEqual(maintenanceActions(await readSnapshot(contracts, provider)), []);
  failures.clear();
  const resumed = maintenanceActions(await readSnapshot(contracts, provider));
  assert.deepEqual(resumed.find(a => a.command === 'members/observe-batch').args[0], [wallet(2),wallet(3),wallet(4)]);
  assert.deepEqual(resumed.filter(a => a.command === 'application/queue').map(a => a.args[0]), ['1','2']);
  assert.equal(resumed.filter(a => a.command === 'electorate/process').length, 1);
});

test('provider transport failures in every isolated financial task still fail the complete snapshot', async () => {
  for (const key of ['member','applicantCapital','applicantQualification','revision']) {
    const {contracts, provider, failures} = financialOutageFixture();
    failures.set(key, 'NETWORK_ERROR');
    await assert.rejects(readSnapshot(contracts, provider), {code:'NETWORK_ERROR', message:key});
  }
});

test('unfunded applications cannot consume keeper gas and the admission scan stays bounded',async()=>{
 const wallet=id=>'0x'+id.toString(16).padStart(40,'0');
 const at=a=>assert.equal(a.blockTag,123);
 const funded=new Set([42,188]);
 let applicationReads=0;
 const contracts={
  governance:{closedTechnicalCount:async()=>0,readyCount:async()=>0,maintenanceProposalCount:async()=>0},
  membership:{seatCount:async()=>0,applicationCount:async()=>250,admissionQueueLength:async()=>0,
   applications:async(id,a)=>{at(a);applicationReads++;return{wallet:wallet(id),ballot:0,submittedAt:1};},
   activeApplication:async(address,a)=>{at(a);return BigInt(address);},
   admissionDeferred:async()=>false,qualified:async()=>true,account:async()=>({checkedAt:0})},
  exposure:{capital:async(address,a)=>{at(a);const id=Number(BigInt(address));
   if(id===45)return{nonzero:1n,credited:1n,value:500n*100000000n,valid:true,validUntil:299999n};
   return funded.has(id)
   ?{nonzero:1n,credited:500n*100000000n,value:500n*100000000n}
   :{nonzero:0n,credited:0n,value:0n};},walletSourceCount:async()=>1},
  catalogue:{instanceCount:async()=>0,modelCount:async()=>0}
 };
 const provider={getBlock:async()=>({number:123,timestamp:300000})};
 const first=await readSnapshot(contracts,provider);
 assert.equal(applicationReads,100);
 assert.equal(first.cursor.applications,101);
 assert.deepEqual(first.members.map(m=>m.wallet),[wallet(42)]);
 assert.deepEqual(maintenanceActions(first).filter(a=>a.command==='members/observe-batch'),
  [{command:'members/observe-batch',args:[[wallet(42)]]}]);
 const second=await readSnapshot(contracts,provider,first.cursor);
 assert.equal(applicationReads,200);
 assert.deepEqual(second.members.map(m=>m.wallet),[wallet(188)]);
 assert.equal(second.cursor.applications,201);
 funded.delete(42); // a withdrawal immediately removes the keeper target
 const afterWithdrawal=await readSnapshot(contracts,provider,{applications:1});
 assert.equal(maintenanceActions(afterWithdrawal).some(a=>a.command==='members/observe-batch'),false);
 assert.equal(maintenanceActions(afterWithdrawal).some(a=>a.command==='application/queue'),false);
});

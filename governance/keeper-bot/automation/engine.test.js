'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { maintenanceActions, executeActions, INTERVAL_SECONDS } = require('./engine');
test('the keeper waits for the local pool deadline and can publish an independent remote ballot', async () => {
  const {readSnapshot} = require('./engine');
  const {ethers} = require('../contract_commands');
  const vault = '0x0000000000000000000000000000000000000123';
  const encode = chain => ethers.AbiCoder.defaultAbiCoder().encode(
    ['uint256','bytes32','uint8'], [chain,ethers.zeroPadValue(vault,32),0]);
  let now = 199;
  const registryReads = [];
  const contracts = {
    chainId:42161n,
    governance:{closedTechnicalCount:async()=>0,readyCount:async()=>0,maintenanceProposalCount:async()=>2,
      maintenanceProposalId:async index=>index+1,proposal:async id=>({action:21,result:1,start:10,eta:100,
        payload:encode(id===1?42161:8453)}),challenge:async()=>({}),assertDecisionValid:async()=>{
        if (now >= 100 + 30 * 86400) {
          throw Object.assign(new Error('capacity mandate expired'), {
            code: 'CALL_EXCEPTION', data: ethers.id('InvalidProposal()').slice(0,10),
          });
        }
      }},
    retirementRegistry:{remoteReservedClosures:async()=>0,nextCapacityChangeAt:async (address,at)=>{
      registryReads.push([address,at.blockTag]); return 200n;
    }},
    membership:{seatCount:async()=>0,admissionQueueLength:async()=>0,applicationCount:async()=>0},
    catalogue:{instanceCount:async()=>0,modelCount:async()=>0},
  };
  const cycle = async () => maintenanceActions(await readSnapshot(contracts,{getBlock:async()=>({number:42,timestamp:now})}))
    .filter(action=>action.command==='execute').map(action=>action.args[0]).sort();
  assert.deepEqual(await cycle(),['2']);
  now=200;
  assert.deepEqual(await cycle(),['1','2']);
  assert.deepEqual(registryReads,[[vault,42],[vault,42]]);
  now = 100 + 30 * 86400;
  const expired = await readSnapshot(contracts,{getBlock:async()=>({number:43,timestamp:now})});
  assert.deepEqual(maintenanceActions(expired), [
    {command:'proposal/invalidate',args:['1']},
    {command:'proposal/invalidate',args:['2']},
  ]);
  assert.equal(registryReads.length, 2);
});
for (const [action, name] of [[11, 'installation'], [21, 'capacity']]) {
  test(`collective ${name} attendance only sends work when the contract reports progress`, () => {
    const item = {id: 1, proposal: {action, order: 1, start: 10, result: 5}};
    const run = row => maintenanceActions({timestamp: 100, closedTechnicalCount: 0, proposals: [row]});
    assert.deepEqual(run(item), []);
    assert.deepEqual(run({...item, attendanceReady: false}), []);
    assert.deepEqual(run({...item, attendanceReady: true}), [{command: 'proposal/settle-attendance', args: ['1', 32]}]);
  });
}
test('remote retirement waits for an authenticated effect or waiver and continues outstanding pages', async () => {
  const { readSnapshot } = require('./engine');
  const chainState = { closed: false, ready: false };
  const calls = [];
  const governance = {
    closedTechnicalCount: async () => chainState.closed ? 1 : 0,
    readyCount: async () => 0, maintenanceProposalCount: async () => 1, maintenanceProposalId: async () => 9,
    proposal: async () => ({action: 14, order: 1, start: 10, result: 5, root: 'retirement'}),
    challenge: async () => ({}), roots: async () => ({attendanceClosed: chainState.closed}),
    settleAttendance: { staticCall: async (id, page, at) => {
      calls.push([id, page, at.blockTag]);
      if (chainState.ready === undefined) throw Object.assign(new Error('receipt unavailable'), { code: 'CALL_EXCEPTION' });
      return chainState.ready;
    } },
  };
  const contracts = {
    governance,
    membership: {seatCount: async () => 0, admissionQueueLength: async () => 0, applicationCount: async () => 0},
    catalogue: {instanceCount: async () => 0, modelCount: async () => 0},
  };
  const cycle = async () => maintenanceActions(await readSnapshot(contracts, {getBlock: async () => ({number:123, timestamp:1000})}));
  assert.deepEqual(await cycle(), []);
  chainState.ready = undefined;
  assert.deepEqual(await cycle(), []);
  chainState.ready = true;
  const page = [{ command: 'proposal/settle-attendance', args: ['9', 32] }];
  assert.deepEqual(await cycle(), page);
  assert.deepEqual(await cycle(), page);
  chainState.closed = true;
  assert.deepEqual(await cycle(), []);
  assert.deepEqual(calls, Array.from({length:4}, () => [9, 32, 123]));
});
test('unrelayed retirements are discovered after ballot settlement and require a successful preflight', async () => {
  const { readSnapshot } = require('./engine');
  const { ethers } = require('../contract_commands');
  const ids = Array.from({length:18}, (_, index) => ethers.id(String(index)));
  let reserved = 2n;
  const reads = [];
  const probes = [];
  const registry = {
    remoteReservedClosures: async () => reserved,
    remotePoolCount: async () => ids.length,
    remotePoolIds: async (index, at) => { assert.equal(at.blockTag, 123); reads.push(index); return ids[index]; },
  };
  const contracts = {
    retirementRegistry: registry,
    gateway: {
      poolRetirementEnvelope: async pool => [ids[0], ids[17]].includes(pool) ? pool : ethers.ZeroHash,
      cancelUnrelayedRetirement: {staticCall: async (digest, at) => {
        assert.equal(at.blockTag, 123);
        probes.push(digest);
        if (digest === ids[0]) throw Object.assign(new Error('still valid'), {code:'CALL_EXCEPTION'});
      }},
    },
    governance: {closedTechnicalCount: async () => 99, readyCount: async () => 0, maintenanceProposalCount: async () => 0},
    membership: {seatCount: async () => 0, admissionQueueLength: async () => 0, applicationCount: async () => 0},
    catalogue: {instanceCount: async () => 0, modelCount: async () => 0},
  };
  const read = cursor => readSnapshot(contracts, {getBlock:async () => ({number:123, timestamp:1000})}, cursor);
  const first = await read({});
  assert.equal(reads.length, 16);
  assert.deepEqual(probes, [ids[0]]);
  assert.deepEqual(maintenanceActions(first), []);
  const second = await read(first.cursor);
  assert.deepEqual(maintenanceActions(second), [{command:'gateway/cancel-unrelayed-retirement',args:[ids[17]]}]);
  reserved = 0n;
  reads.length = 0;
  assert.deepEqual(maintenanceActions(await read(second.cursor)), []);
  assert.deepEqual(reads, []);
});
test('ordinary financial observations are due every six hours, with immediate exclusion work for a lost seat', () => {
  const wallet = '0x0000000000000000000000000000000000000002';
  assert.equal(INTERVAL_SECONDS, 6 * 60 * 60);
  const member = { wallet, active: true, eligible: true, qualification: { checkedAt: 1_000 } };
  assert.deepEqual(maintenanceActions({ timestamp: 1_000 + INTERVAL_SECONDS - 1, members: [member] }), []);
  assert.equal(maintenanceActions({ timestamp: 1_000 + INTERVAL_SECONDS, members: [member] })[0].command, 'members/observe-batch');
  assert.equal(maintenanceActions({ timestamp: 1_001, members: [{ ...member, eligible: false }] })[0].command, 'members/observe-batch');
});
test('founder excluded from financial controls and no automatic votes', () => {
  const actions = maintenanceActions({ timestamp: 10000, members: [{ wallet: 'founder', founder: true }], proposals: [{ id: 1, proposal: { result: 0, start: 1, end: 20000 } }] });
  assert.deepEqual(actions, []);
});
test('financial and attendance transitions batch at sixteen, same public function', () => {
  const members = Array.from({ length: 33 }, (_, i) => ({ wallet: `wallet-${i}`, active: true, eligible: false }));
  const actions = maintenanceActions({ timestamp: 10000, members });
  assert.deepEqual(actions.map((a) => a.args[0].length), [16, 16, 1]);
  assert.ok(actions.every((a) => a.command === 'members/observe-batch'));
});
test('future ballot, chronological finalization and ETA are respected', () => {
  const proposal = { result: 0, start: 1, end: 100, order: 2 };
  assert.deepEqual(maintenanceActions({ timestamp: 101, closedTechnicalCount: 0, proposals: [{ id: 2, proposal }] }), []);
  assert.equal(maintenanceActions({ timestamp: 101, closedTechnicalCount: 1, proposals: [{ id: 2, proposal }] })[0].command, 'finalize');
  assert.deepEqual(maintenanceActions({ timestamp: 101, proposals: [{ id: 3, proposal: { result: 1, eta: 102 } }] }), []);
});
test('factory preparation below 100 seats waits without churn, then expires publicly', () => {
  const pending = {
    id: 7, proposal: { result: 0, start: 0, action: 11, createdAt: 100 },
    electorate: { complete: true, seats: 3, cursor: 3, totalEligible: 3, membershipRevision: 4 },
    financialReady: false,
  };
  const state = { membershipRevision: 4, proposals: [pending] };
  assert.deepEqual(maintenanceActions({ ...state, timestamp: 100 + 7 * 86400 - 1 }), []);
  assert.deepEqual(maintenanceActions({ ...state, timestamp: 100 + 7 * 86400 }), [
    { command: 'electorate/process', args: ['7', 32] },
  ]);
  assert.deepEqual(maintenanceActions({ ...state, timestamp: 100 + 7 * 86400,
    proposals: [{ ...pending, proposal: { ...pending.proposal, result: 5 } }] }), []);
});
test('founder factory ballot advances with one eligible seat before the 100th seat', () => {
  const pending = {
    id: 8, proposal: { result: 0, start: 0, action: 11, founderFactory: true, createdAt: 100 },
    electorate: { complete: true, seats: 3, cursor: 3, totalEligible: 1, membershipRevision: 4 },
    financialReady: false,
    valid: true,
  };
  assert.deepEqual(maintenanceActions({ timestamp: 100 + 48 * 3600, membershipRevision: 4, proposals: [pending] }), [
    { command: 'electorate/process', args: ['8', 32] },
  ]);
});
test('a prepared orientation ballot can retry a ballot slot below the binding floor', () => {
  const item = {id: 9, proposal: {action: 0}, valid: true,
    electorate: {complete: true, seats: 3, cursor: 3, totalEligible: 3, membershipRevision: '4'}};
  const state = {membershipRevision: '4', proposals: [item]};
  assert.deepEqual(maintenanceActions(state), [{command: 'electorate/process', args: ['9', 32]}]);
  item.proposal.action = 1;
  assert.deepEqual(maintenanceActions(state), []);
});
test('a qualified application is queued immediately without company review', () => {
  const application = { submittedAt: 100, ballot: 0, queued: false };
  assert.deepEqual(maintenanceActions({ timestamp: 100, applications: [{ id: 1, application, qualified: false }] }), []);
  assert.equal(maintenanceActions({ timestamp: 100, applications: [{ id: 1, application, qualified: true }] })[0].command, 'application/queue');
});
test('failed simulation is isolated and never sent', async () => {
  let sent = 0;
  const result = await executeActions([{ command: 'unknown', args: [] }], { manifest: {}, abis: {}, provider: {}, signer: { sendTransaction: () => sent++ }, send: true });
  assert.equal(sent, 0); assert.ok(result[0].skipped);
});
test('1000 controls cover all wallets in one cycle with bounded transactions', async () => {
  const { ethers, CONTRACT_NAMES }=require('../contract_commands');const abis=require('../abi.json');
  const manifest={contracts:Object.fromEntries(Object.entries(CONTRACT_NAMES).map(([k,name],i)=>[k,{name,address:`0x${(i+1).toString(16).padStart(40,'0')}`}]))};
  const members=Array.from({length:1000},(_,i)=>({wallet:`0x${(i+100).toString(16).padStart(40,'0')}`,active:true,eligible:false}));
  const actions=maintenanceActions({timestamp:10000,members});assert.equal(actions.length,63);assert.equal(new Set(actions.flatMap(a=>a.args[0])).size,1000);
  let calls=0;const provider={call:async()=>{calls++;return ethers.AbiCoder.defaultAbiCoder().encode(['uint256'],[16]);}};
  const results=await executeActions(actions,{manifest,abis,provider});assert.equal(results.length,63);assert.equal(calls,63);
});
test('completed no-op observations are never sent even with signer',async()=>{
  const { ethers,CONTRACT_NAMES }=require('../contract_commands');const abis=require('../abi.json');
  const manifest={contracts:Object.fromEntries(Object.entries(CONTRACT_NAMES).map(([k,name],i)=>[k,{name,address:`0x${(i+1).toString(16).padStart(40,'0')}`}]))};
  let sent=0;const results=await executeActions([{command:'members/observe-batch',args:[['0x0000000000000000000000000000000000000100']]}],{manifest,abis,provider:{call:async()=>ethers.AbiCoder.defaultAbiCoder().encode(['uint256'],[0])},signer:{address:'0x0000000000000000000000000000000000009999',sendTransaction:async()=>{sent++;}},send:true});
  assert.equal(sent,0);assert.equal(results[0].skipped,'No state transition');
});
test('full paginated scan pins all reads to one block, no 5-hour tail',async()=>{
  const {readSnapshot}=require('./engine');let reads=0;
  const check=(at)=>assert.equal(at.blockTag,123);
  const contracts={governance:{walletRecovery:async(_id,at)=>{check(at);return{requestedAt:0};},closedTechnicalCount:async(at)=>{check(at);return 0;},readyCount:async(at)=>{check(at);return 0;},maintenanceProposalCount:async(at)=>{check(at);return 0;},proposalCount:async()=>{throw new Error('historical scan forbidden');},isEligibleMember:async(_w,at)=>{check(at);return true;}},membership:{admissionQueueLength:async(at)=>{check(at);return 0;},seatCount:async(at)=>{check(at);return 1000;},seats:async(id,at)=>{check(at);reads++;return{wallet:`0x${id.toString(16).padStart(40,'0')}`,active:true};},account:async(_w,at)=>{check(at);return{checkedAt:0};},applicationCount:async(at)=>{check(at);return 0;}},catalogue:{instanceCount:async(at)=>{check(at);return 0;},modelCount:async(at)=>{check(at);return 0;}}};
  const result=await readSnapshot(contracts,{getBlock:async()=>({number:123,timestamp:1000})},{member:951},50);
  assert.equal(reads,1000);assert.equal(result.members.length,1000);assert.equal(result.blockNumber,123);
});
test('an interim governance scan skips the full seat and financial-account inventory', async () => {
  const {readSnapshot}=require('./engine');
  const contracts={
    governance:{closedTechnicalCount:async()=>0,readyCount:async()=>0,maintenanceProposalCount:async()=>0},
    membership:{revision:async()=>3,pendingExclusions:async()=>[[],0n,[]],seatCount:async()=>{throw Error('Full seat scan before six hours');},
      admissionQueueLength:async()=>0,applicationCount:async()=>0},
    catalogue:{instanceCount:async()=>0,modelCount:async()=>0},
  };
  const snapshot=await readSnapshot(contracts,{getBlock:async()=>({number:123,timestamp:1000})},{},50,{}, {scanMembers:false});
  assert.equal(snapshot.membershipRevision,'3');
  assert.deepEqual(snapshot.members,[]);
});
test('a legacy membership without the paginated view keeps the existing interim scan', async () => {
  const {readSnapshot}=require('./engine');
  const unsupported=Object.assign(new Error('View unavailable'),{code:'CALL_EXCEPTION',action:'call',data:'0x'});
  const network=Object.assign(new Error('RPC unavailable'),{code:'NETWORK_ERROR'});
  const contracts={
    governance:{closedTechnicalCount:async()=>0,readyCount:async()=>0,maintenanceProposalCount:async()=>0},
    membership:{revision:async()=>3,pendingExclusions:async()=>{throw unsupported;},
      seatCount:async()=>assert.fail('unexpected historical scan'),
      admissionQueueLength:async()=>0,applicationCount:async()=>0},
    catalogue:{instanceCount:async()=>0,modelCount:async()=>0},
  };
  const read=()=>readSnapshot(contracts,{getBlock:async()=>({number:123,timestamp:1000})},{},50,{}, {scanMembers:false});
  const snapshot=await read();
  assert.equal(snapshot.membershipRevision,'3');
  assert.deepEqual(snapshot.members,[]);
  contracts.membership.pendingExclusions=async()=>{throw network;};
  await assert.rejects(read,error=>error===network);
  contracts.membership.pendingExclusions=async offset=>{
    if(offset===0)return [[],17n,[]];
    throw unsupported;
  };
  await assert.rejects(read,error=>error===unsupported);
});
test('interim check prioritizes exclusions across live pages without repricing the whole membership', async () => {
  const {readSnapshot}=require('./engine');
  const calls=[];
  const contracts={
    governance:{closedTechnicalCount:async()=>0,readyCount:async()=>0,maintenanceProposalCount:async()=>0},
    membership:{revision:async()=>7,seatCount:async()=>assert.fail('unexpected historical scan'),
      pendingExclusions:async(offset,at)=>{
        assert.equal(at.blockTag,123);
        calls.push(offset);
        return [offset===0?['late']:offset===96?['absent']:[],99n,offset===16?['regular']:[]];
      },admissionQueueLength:async()=>0,applicationCount:async()=>0},
    exposure:{walletSourceCount:async(wallet,at)=>{assert.equal(wallet,'regular');assert.equal(at.blockTag,123);return 1n;}},
    catalogue:{instanceCount:async()=>0,modelCount:async()=>0},
  };
  const snapshot=await readSnapshot(contracts,{getBlock:async()=>({number:123,timestamp:1000})},{},50,{}, {scanMembers:false});
  assert.deepEqual(calls,[0,16,32,48,64,80,96]);
  snapshot.readyCount=1;
  snapshot.technicalReady=true;
  assert.deepEqual(maintenanceActions(snapshot),[
    {command:'members/observe-batch',args:[['absent','late']]},
    {command:'proposal/open-next',args:[]},
    {command:'members/observe-batch',args:[['regular']]},
  ]);
});
test('a resigned or excluded seat is not financially monitored, while a new application resumes checks', async () => {
  const {readSnapshot}=require('./engine');
  const former='0x0000000000000000000000000000000000000003';
  let applicationCount=0;
  let formerAccountReads=0;
  const contracts={
    governance:{closedTechnicalCount:async()=>0,readyCount:async()=>0,maintenanceProposalCount:async()=>0,
      walletRecovery:async()=>({requestedAt:0}),isEligibleMember:async()=>true},
    membership:{seatCount:async()=>3,seats:async id=>({
      wallet:`0x${id.toString(16).padStart(40,'0')}`,active:id!==3}),
      account:async wallet=>{if(wallet===former)formerAccountReads++;return{checkedAt:1};},
      admissionQueueLength:async()=>0,applicationCount:async()=>applicationCount,
      applications:async()=>({wallet:former,ballot:0}),activeApplication:async()=>1n,
      admissionDeferred:async()=>false,qualified:async()=>false},
    exposure:{walletSourceCount:async wallet=>{if(wallet===former&&applicationCount===0)throw Error('former seat was monitored');return 0;},
      capital:async()=>({nonzero:1n,credited:500n*100000000n})},
    catalogue:{instanceCount:async()=>0,modelCount:async()=>0},
  };
  const provider={getBlock:async()=>({number:123,timestamp:1000})};
  const afterExit=await readSnapshot(contracts,provider);
  assert.equal(formerAccountReads,0);
  assert.equal(afterExit.members.some(member=>member.wallet===former),false);
  assert.deepEqual(maintenanceActions(afterExit).filter(action=>action.command==='members/observe-batch'),[]);
  applicationCount=1;
  const afterReapplying=await readSnapshot(contracts,provider);
  assert.equal(formerAccountReads,1);
  assert.equal(afterReapplying.members.find(member=>member.wallet===former)?.applicant,true);
});
test('proposal maintenance reads active work, not historical proposal count', async () => {
  const {readSnapshot}=require('./engine');let proposalReads=0;
  const at={blockTag:123};
  const governance={closedTechnicalCount:async()=>0,readyCount:async()=>1,
    proposalCount:async()=>{throw new Error('historical scan forbidden');},projectCount:async()=>{throw new Error('historical project scan forbidden');},fundedProjectCount:async()=>0,maintenanceProposalCount:async()=>1,
    maintenanceProposalId:async(index)=>{assert.equal(index,0);return 1000000n;},
    proposal:async(id)=>{proposalReads++;assert.equal(id,1000000n);return{start:0,queued:true,proposerSeat:2,order:0,result:0};},
    proposalSnapshots:async()=>0,challenge:async()=>({result:0}),nextTechnicalOpening:async()=>0,assertDecisionValid:async()=>true};
  const membership={seatCount:async()=>0,admissionQueueLength:async()=>0,applicationCount:async()=>0};
  const catalogue={instanceCount:async()=>0,modelCount:async()=>0};
  const snapshot=await readSnapshot({governance,membership,catalogue},{getBlock:async()=>({number:123,timestamp:1000})},{},50);
  assert.equal(proposalReads,1);
  assert.equal(snapshot.proposals.length,1);
  assert.equal(snapshot.technicalReady,true);
});
test('keeper restarts a current tied ballot even when ethers returns a BigInt id', () => {
  const actions=maintenanceActions({timestamp:100,proposals:[
    {id:1n,currentBallot:1,valid:true,proposal:{result:3,start:1,order:0}},
    {id:2n,currentBallot:2,valid:true,proposal:{result:3,start:1,order:1}},
    {id:3n,currentBallot:4,proposal:{result:3,start:1,order:2}},
  ]});
  assert.deepEqual(actions.filter(a=>a.command==='restart-tied'),[
    {command:'restart-tied',args:['1']},{command:'restart-tied',args:['2']}
  ]);
});
test('public factory work uses only received configuration and staged prefixes',()=>{
 const bundle={components:[{creationCode:'0x01',proof:['proof0']},{creationCode:'0x02',proof:['proof1']},{creationCode:'0x03',proof:['proof2']}]};
 const base={id:'instance',authorization:{state:1,eta:5},bundle,rawConfiguration:'0x1234'};
 const all=maintenanceActions({timestamp:10,instances:[base]});
 assert.deepEqual(all.map(a=>a.command),['factory/start','factory/advance','factory/advance','factory/finish']);
 assert.deepEqual(all[0].args,['instance','0x1234','0x01',['proof0']]);
 const resume=maintenanceActions({timestamp:10,instances:[{...base,authorization:{state:2,eta:5},nextComponent:2}]});
 assert.deepEqual(resume.map(a=>a.command),['factory/advance','factory/finish']);
 assert.deepEqual(resume[0].args,['instance','0x03',['proof2']]);
});
test('protection, missing bundle and an unelapsed ETA never trigger creation',()=>{
 const base={id:'instance',authorization:{state:1,eta:5},bundle:{components:[{creationCode:'0x01',proof:[]}]},rawConfiguration:'0x1234'};
 for(const item of [{...base,protected:true},{...base,bundle:null},{...base,rawConfiguration:null},{...base,authorization:{state:1,eta:11}}])assert.deepEqual(maintenanceActions({timestamp:10,instances:[item]}),[]);
});
test('objective failure and scope review use public transitions without voting or premature execution',()=>{
 const p={result:1,start:1,end:10,eta:20,order:1};
 assert.deepEqual(maintenanceActions({timestamp:100,closedTechnicalCount:0,proposals:[{id:4,proposal:p,valid:false}]}),[{command:'proposal/invalidate',args:['4']}]);
 assert.deepEqual(maintenanceActions({timestamp:100,proposals:[{id:4,proposal:p,review:{result:1,end:101}}]}),[]);
 assert.deepEqual(maintenanceActions({timestamp:101,proposals:[{id:4,proposal:p,review:{result:1,end:101}}]}),[{command:'challenge/resolve',args:['4']}]);
});
test('attendance is paginated and finalization of parallel ballots does not wait for attendance',()=>{
 const closed=maintenanceActions({timestamp:100,closedTechnicalCount:0,finalizedTechnicalCount:1,proposals:[{id:1,proposal:{result:8,order:1,start:1,end:2},attendanceClosed:false},{id:2,proposal:{result:0,order:2,start:1,end:10}}]});
 assert.deepEqual(closed,[{command:'proposal/settle-attendance',args:['1',32]},{command:'finalize',args:['2']}]);
});
test('only an on-chain preview can advance an independent later ballot during review',()=>{
 const ballot = (id, finalizationReady) => ({id, proposal:{result:0,order:id,start:1,end:10}, finalizationReady});
 const actions = maintenanceActions({timestamp:20,closedTechnicalCount:0,finalizedTechnicalCount:0,
   proposals:[ballot(2,false),ballot(3,true),ballot(4,undefined)]});
 assert.deepEqual(actions,[{command:'finalize',args:['3']}]);
 const held={id:1,proposal:{result:0,order:1,start:1,end:10},finalizationReady:false};
 const adopted={id:5,proposal:{result:1,order:5,start:1,end:10,eta:15},valid:true,effectReady:false};
 assert.deepEqual(maintenanceActions({timestamp:20,finalizedTechnicalCount:0,proposals:[held,adopted]}),[]);
 const backlog={...ballot(64,false),reviewOrderProgress:true};
 assert.deepEqual(maintenanceActions({timestamp:20,finalizedTechnicalCount:0,proposals:[backlog]}),
   [{command:'proposal/advance-review-order',args:['64']}]);
});
test('an unknown depositor reading does not invalidate a ballot and expiry always releases its queue',()=>{
 const proposal={outcome:1,executableAt:20,expiresAt:40};
 const row={id:7,vault:'vault',queue:{},proposal,stale:null};
 assert.deepEqual(maintenanceActions({timestamp:25,depositorPools:[row]}),[{command:'depositor/execute',args:['7']}]);
 assert.deepEqual(maintenanceActions({timestamp:40,depositorPools:[{...row,stale:true}]}),[{command:'depositor/release',args:['vault']}]);
});
test('adopted decisions independently settle attendance when the on-chain deadline is reached',()=>{
 const adopted={id:1,valid:true,proposal:{result:1,order:1,start:1,end:2,eta:50},attendanceClosed:false};
 const actions=maintenanceActions({timestamp:100,closedTechnicalCount:0,proposals:[adopted]});
 assert.deepEqual(actions,[{command:'execute',args:['1']}]);
 const waived={...adopted,attendanceReady:true};
 assert.deepEqual(maintenanceActions({timestamp:100,closedTechnicalCount:0,proposals:[waived]}),[{command:'proposal/settle-attendance',args:['1',32]},{command:'execute',args:['1']}]);
 const executed={...adopted,proposal:{...adopted.proposal,result:2}};
 assert.deepEqual(maintenanceActions({timestamp:100,closedTechnicalCount:0,proposals:[executed]}),[{command:'proposal/settle-attendance',args:['1',32]}]);
});
test('large-wallet refresh finishes all pages; expired projects cannot spend operator gas',()=>{
 const wallet='0x0000000000000000000000000000000000000099';
 const projects=Array.from({length:1000},(_,i)=>({id:`project-${i}`,project:{consumed:false,expiresAt:900,budget:0}}));
 const actions=maintenanceActions({timestamp:25000,members:[{wallet,active:true,eligible:true,sources:33}],projects});
 assert.deepEqual(actions.map(a=>a.command),['exposure/refresh','exposure/refresh','exposure/refresh','members/observe-batch']);
 assert.deepEqual(maintenanceActions({timestamp:25000,members:[{wallet,active:true,eligible:false,sources:33}]}),
   [{command:'members/observe-batch',args:[[wallet]]}]);
});

test('funded project refunds remain automatic with bounded rotating reads and four actions per cycle',async()=>{
 const {readSnapshot}=require('./engine');
 const reads=[];
 const governance={closedTechnicalCount:async()=>0,readyCount:async()=>0,maintenanceProposalCount:async()=>0,
   projectCount:async()=>{throw Error('historical project index read');},fundedProjectCount:async()=>1000,
   fundedProjectId:async(index,at)=>{reads.push([index,at.blockTag]);return `project-${index}`;},
   project:async()=>({consumed:false,budget:1n,expiresAt:900})};
 const membership={seatCount:async()=>0,admissionQueueLength:async()=>0,applicationCount:async()=>0};
 const catalogue={instanceCount:async()=>0,modelCount:async()=>0};
 const contracts={governance,membership,catalogue};
 const provider={getBlock:async()=>({number:123,timestamp:1000})};
 const snapshot=await readSnapshot(contracts,provider);
 assert.equal(reads.length,64);
 assert.ok(reads.every(([,block])=>block===123));
 assert.equal(snapshot.projects.length,64);
 assert.equal(maintenanceActions(snapshot).filter(a=>a.command==='development/refund').length,4);
 provider.getBlock=async()=>({number:124,timestamp:1900});
 await readSnapshot(contracts,provider);
 assert.equal(reads.length,128);
  assert.ok(reads.slice(64).every(([,block])=>block===124));
  assert.notEqual(reads[0][0],reads[64][0]);
});

test('objective observations respect their on-chain spacing and never create votes or bounty calls',()=>{
 const now=100000,zero='0x'+'0'.repeat(40),vault='0x'+'1'.repeat(40);
 const actions=maintenanceActions({timestamp:now,incidents:[{vault,kind:5,fault:true,nextAt:now},{vault,kind:6,fault:true,nextAt:now+1},{vault,kind:1,fault:false,nextAt:0}]});
 assert.deepEqual(actions,[{command:'incident/observe',args:[vault,5,zero,zero]}]);
 assert.deepEqual(maintenanceActions({timestamp:now,incidents:[]}),[]);
});

test('founder factory ballots never produce scope actions and outages only postpone executable work',()=>{
 const ballot={id:7,currentBallot:7,proposal:{founderFactory:true,result:0,order:1,start:1,end:5,eta:8},attendanceClosed:true};
 const actions=(entry)=>maintenanceActions({timestamp:20,closedTechnicalCount:1,finalizedTechnicalCount:1,proposals:[entry]}).map(x=>x.command);
 assert.deepEqual(actions({...ballot,review:{result:1,end:6}}),['finalize']);
 const adopted={...ballot,proposal:{...ballot.proposal,result:1}};
 assert.deepEqual(actions(adopted),[]);
 assert.deepEqual(actions({...adopted,valid:true}),['execute']);
 const tied={...ballot,proposal:{...ballot.proposal,founderFactory:false,result:3}};
 assert.deepEqual(actions(tied),[]);
 assert.deepEqual(actions({...tied,valid:false}),['proposal/invalidate']);
 assert.deepEqual(actions({...tied,valid:true}),['restart-tied']);
 assert.deepEqual(actions({...tied,currentBallot:8,valid:false}),[]);
});

test('keeper opens ready depositor requests only and counts the exact model incident',()=>{
  const pool={vault:'vault',queue:{nextDueAt:0,length:0,cursor:0}};
  assert.deepEqual(maintenanceActions({timestamp:2,depositorPools:[pool]}),[]);
  const subject='0x'+'11'.repeat(32), evidence='0x'+'22'.repeat(32);
  const protection={modelId:'model',openedAt:1,subject,reason:2,evidence};
  const electorate={complete:false,seats:30,cursor:0};
  assert.deepEqual(maintenanceActions({timestamp:2,protections:[{id:'other-model',protection,electorate,financialValid:true}]}),[]);
  for (const financialValid of [false, undefined]) {
    assert.deepEqual(maintenanceActions({timestamp:2,protections:[{id:'model',protection,electorate,financialValid}]}),[]);
  }
  assert.deepEqual(maintenanceActions({timestamp:2,depositorPools:[{...pool,nextQueued:7}],
    protections:[{id:'model',protection,electorate,financialValid:true}]}),[
    {command:'protection/process',args:['model',32,'0x'+'00'.repeat(32),subject,2,evidence]},
    {command:'depositor/release',args:['vault']}
  ]);
});

test('only expired native capital for eligible external seats is refreshed for a blocked binding ballot', async () => {
  const {readSnapshot} = require('./engine');
  let remote = false;
  const quotes = [];
  const contracts = {
    governance: {closedTechnicalCount: async()=>0, readyCount: async()=>0, maintenanceProposalCount: async()=>1,
      maintenanceProposalId: async()=>11, proposal: async()=>({action:6, result:0, start:0}), challenge: async()=>({}),
      assertDecisionValid: async()=>{}, proposalSnapshots: async()=>2n, walletRecovery: async()=>({requestedAt:0}),
      isEligibleMember: async()=>true},
    snapshots: {snapshot: async()=>({complete:true, seats:100, totalEligible:100, membershipRevision:1}), finalityBound: async()=>remote},
    capitalSnapshots: {snapshot: async()=>({revision:1n, valid:false})},
    membership: {revision: async()=>1n, seatCount: async()=>3, seats: async id=>({wallet:'wallet'+id,active:true}),
      account: async()=>({checkedAt:30000}), admissionQueueLength: async()=>0, applicationCount: async()=>0},
    exposure: {walletSourceCount: async()=>1, votingRevision: async()=>1n, capital: async wallet=>{
      quotes.push(wallet); return {nonzero:1, valid:true, validUntil:wallet==='wallet2'?30001:31000};
    }},
    catalogue: {instanceCount: async()=>0,modelCount: async()=>0},
  };
  const read = () => readSnapshot(contracts,{getBlock:async()=>({number:400,timestamp:30100})});
  assert.deepEqual(maintenanceActions(await read()),[{command:'exposure/refresh',args:['wallet2']}]);
  assert.deepEqual(quotes.sort(),['wallet2','wallet3']);
  remote = true; quotes.length = 0;
  assert.deepEqual(maintenanceActions(await read()),[]);
  assert.equal(quotes.length,0);
});

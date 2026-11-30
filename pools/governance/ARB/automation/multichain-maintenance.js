'use strict';
const fs = require('node:fs');
const { ethers, buildCommand, MULTICHAIN_COMMANDS } = require('../contract_commands');
const { GovernanceTransactions } = require('./signer-transactions');
const MAX_ACTIONS = 32, MAX_WALLETS = 16;
const SAFE_JOBS = new Set(['pool/prove-remote-keeper','network/prove-protection-market','commands/installation','commands/retirement','commands/recover-pool','commands/recover-installation','proof-receiver/receipt','proof-receiver/safety','proof-receiver/incident','proof-receiver/clearance','checkpoint/refresh-source','checkpoint/exposure','checkpoint/eligibility','multichain/exposure','multichain/eligibility','multichain/seal-epoch','multichain/refresh',
  'checkpoint/rebate-identity','multichain/local-identity','identity/anchor','identity/anchor-ancestors',
  'installation/refresh-dependencies','finality/prove-ethereum','finality/observe-op','finality/observe-nitro','finality/observe-ethereum','finality/revoke-op','finality/relay']);
const BOOL_RECEIPTS = new Set(['pool/prove-remote-keeper','network/prove-protection-market','multichain/exposure','multichain/eligibility','multichain/local-identity','proof-receiver/incident','proof-receiver/clearance']);
const key = (domain, types, values) => ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32',...types],[ethers.id(domain),...values]));
async function pendingHandoff(contracts,wallet){
  const {membership,timeHistory,exposureHub}=contracts;
  if(!membership||!timeHistory||!exposureHub)return null;
  const clock=await membership.financialClock(wallet);
  if(!BigInt(clock))return null;
  const {segment}=await timeHistory.walletClocks(clock);
  if(!BigInt(segment))return null;
  const seatId=await membership.memberSeat(wallet);
  if(BigInt(seatId)<=1n)return null;
  const seat=await membership.seats(seatId);
  if(!seat.active||seat.wallet.toLowerCase()!==wallet.toLowerCase())return null;
  const previous=await timeHistory.handoffSegments(segment);
  if(BigInt(await exposureHub.financialHorizon(previous.wallet))>=BigInt(previous.until))return null;
  return {wallet:previous.wallet,until:Number(previous.until)};
}
async function collectRefreshes(contracts,wallet,{actions,count,chainRevision,now,handoff}){
  const hub=contracts.exposureHub;
  let reference=Number(await hub.snapshotTime());
  const raw=await hub.rounds(wallet),round=raw.toObject?.()||raw;
  const sameRevision=Number(round.revision)===chainRevision;
  if(sameRevision&&Number(round.checkpointTime)>0&&Number(round.cursor)<count*2&&now<=Number(round.startedAt)+1800)reference=Number(round.checkpointTime);
  if(!reference||(handoff&&reference<handoff.until)||!await hub.refreshWork(wallet,reference,16))return;
  const cursor=sameRevision&&Number(round.checkpointTime)===reference?Number(round.cursor):0;
  const pages=Math.ceil((count*2-cursor)/16);
  for(let page=0;page<pages&&actions.length<MAX_ACTIONS;++page){
    actions.push({command:'multichain/refresh',args:[wallet,reference,16],value:'0',...(handoff?{handoff}:{})});
  }
}
function loadJobs(filename,chainId){
  if(!filename)return [];
  if(fs.statSync(filename).size>8*1024*1024)throw Error('Proof job file too large');
  const parsed=JSON.parse(fs.readFileSync(filename,'utf8')),input=parsed.jobPacket||parsed;
  if(input.schema!=='liquidhub.multichain.jobs.v1'||Number(input.chainId)!==Number(chainId)||!Array.isArray(input.jobs)||input.jobs.length>1024)throw Error('Invalid multichain job packet');
  return input.jobs.map(job=>{const value=String(job.value||'0');
    if(!SAFE_JOBS.has(job.command)||!Object.hasOwn(MULTICHAIN_COMMANDS,job.command)||!Array.isArray(job.args)||!/^\d{1,78}$/.test(value)
      ||BigInt(value)>=2n**256n||(value!=='0'&&job.command!=='finality/relay'))throw Error('Unpermitted proof job');
    return {command:job.command,args:job.args,value};
  });
}
async function readTasks({contracts,provider,manifest,wallets=[],cursor=0,jobs=[],jobCursor=0,allowRelay=false,maxRelayFeeWei='1000000000000000'}){
  const actions=[],handoffHistory=[];let scannedJobs=0;
  for(;scannedJobs<Math.min(jobs.length,128)&&actions.length<MAX_ACTIONS;++scannedJobs){
    const job=jobs[(jobCursor+scannedJobs)%jobs.length];
    try{if(await useful(job,contracts,{allowRelay,maxRelayFeeWei}))actions.push(job);}catch{/* Not evidence of a transition. */}
  }
  const nextJobCursor=jobs.length?(jobCursor+scannedJobs)%jobs.length:0;
  const block=await provider.getBlock('latest');
  if(!block)return {actions,cursor,jobCursor:nextJobCursor,handoffHistory};
  const unique=[...new Set(wallets.filter(ethers.isAddress).map(w=>w.toLowerCase()))];
  const count=contracts.exposureHub?Number(await contracts.exposureHub.chainCount()):0;
  const chainRevision=count?Number(await contracts.exposureHub.chainRevision()):0;
  const publisher=contracts.checkpointJournal,source=contracts.exposure;
  // An Arbitrum-only launch does not need periodic Ethereum/root messages.
  // Remote source-only manifests may explicitly publish their local wallets.
  if(unique.length&&(count>0||manifest.multichain?.sourceOnly)&&publisher&&source){
    const at=Math.floor((Number(block.timestamp)-1)/900)*900;
    let n=0;
    for(;n<Math.min(MAX_WALLETS,unique.length)&&actions.length<MAX_ACTIONS;++n){
      const wallet=unique[(cursor+n)%unique.length];
      // A rotated seat can need one predecessor, only through the rotation time.
      // Keep this independent of the current wallet's native quote and refresh.
      if(count&&contracts.timeHistory&&contracts.membership){
        try{
          const prior=await pendingHandoff(contracts,wallet);
          if(prior){
            handoffHistory.push({member:wallet,wallet:prior.wallet,through:prior.until});
            await collectRefreshes(contracts,prior.wallet,{actions,count,chainRevision,now:Number(block.timestamp),handoff:{member:wallet,until:prior.until}});
          }
        }catch{/* A missing binding or proof cannot authorize historical work. */}
      }
      if(actions.length>=MAX_ACTIONS)continue;
      try{
        if(source.nativeSnapshot){
          const native=await source.nativeSnapshot(wallet),round=await source.refreshRound(wallet);
          if(!native[1]||BigInt(round.cursor)>0n){actions.push({command:'checkpoint/refresh-source',args:[wallet],value:'0'});continue;}
        }
        const x=await source.historicalExposure(wallet,at);if(!x.valid)continue;
        const id=key('LIQUIDHUB_EXPOSURE_CHECKPOINT_V1',['address','uint64'],[wallet,at]);
        // Arbitrum's Hub reads its native history directly. Source publishing
        // is an explicit remote/source-only task, not a redundant paid write
        // for every native Arbitrum member on every scan.
        if(manifest.multichain?.sourceOnly&&await publisher.commitments(id)===ethers.ZeroHash)actions.push({command:'checkpoint/exposure',args:[wallet,at],value:'0'});
        if(count)await collectRefreshes(contracts,wallet,{actions,count,chainRevision,now:Number(block.timestamp)});
      }catch{/* Unknown proofs/prices never authorize a guessed balance or zero. */}
    }
    cursor=(cursor+n)%unique.length;
  }
  return {actions,cursor,jobCursor:nextJobCursor,handoffHistory};
}
async function useful(action,contracts,{allowRelay=false,maxRelayFeeWei='1000000000000000'}={}){
  const args=action.args;
  if(action.command==='pool/prove-remote-keeper')return Boolean(await contracts.addressReview.proveRemoteKeeper.staticCall(...args));
  if(action.command==='network/prove-protection-market')return Boolean(await contracts.mirrorConstructor.proveProtectionMarket.staticCall(...args));
  if(action.command==='installation/refresh-dependencies'){
    const book=contracts.installationBook,review=await book.instanceDependencyReview(args[0]);
    const blockHash=args[2]?.blockHash??args[2]?.[2];
    if(!ethers.isHexString(blockHash,32)||review===ethers.ZeroHash
      ||(await book.dependencyProofBlock(review)).toLowerCase()===blockHash.toLowerCase())return false;
    // A proven suspension is also a useful transition and returns false.
    await book.refreshDependencyProofs.staticCall(...args);
    return true;
  }
  if(action.command==='commands/installation'||action.command==='commands/retirement'){
    const label=action.command==='commands/installation'?'LIQUIDHUB_REMOTE_INSTALLATION_V1':'LIQUIDHUB_REMOTE_RETIREMENT_V1';
    const id=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32','bytes32'],[ethers.id(label),args[0]]));
    return await contracts.commandJournal.commitments(id)===ethers.ZeroHash;
  }
  if(action.command==='commands/recover-pool'||action.command==='commands/recover-installation'){
    const pool=action.command==='commands/recover-pool',journal=contracts.commandJournal;
    const result=pool?await journal.publishPoolRecovery.staticCall(...args):await journal.publishInstallationRecovery.staticCall(...args);
    const subject=pool?args[0]:await contracts.gateway.instanceEnvelope(args[0]);
    const id=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['string','uint8','bytes32','bytes32','address'],['RECOVERY_COMMAND_V1',pool?0:1,subject,result[0],result[1]]));
    return await journal.commitments(id)===ethers.ZeroHash;
  }
  if(action.command==='proof-receiver/incident')return Boolean(await contracts.proofReceiver.submitIncident.staticCall(...args));
  if(action.command==='proof-receiver/clearance')return Boolean(await contracts.proofReceiver.submitIncidentClearance.staticCall(...args));
  if(action.command==='checkpoint/refresh-source'){
    const [native,round]=await Promise.all([contracts.exposure.nativeSnapshot(args[0]),contracts.exposure.refreshRound(args[0])]);
    return !native[1]||BigInt(round.cursor)>0n;
  }
  if(action.command==='checkpoint/exposure')return await contracts.checkpointJournal.commitments(key('LIQUIDHUB_EXPOSURE_CHECKPOINT_V1',['address','uint64'],args))===ethers.ZeroHash;
  if(action.command==='checkpoint/eligibility')return await contracts.checkpointJournal.commitments(key('LIQUIDHUB_ELIGIBILITY_PERIOD_V1',['address','uint64','uint64'],args))===ethers.ZeroHash;
  if(action.command==='checkpoint/rebate-identity'){
    const [id]=await contracts.checkpointJournal.publishRebateIdentity.staticCall(...args);
    return await contracts.checkpointJournal.commitments(id)===ethers.ZeroHash;
  }
  if(action.command==='identity/anchor')return !await contracts.principalWitness.anchored(ethers.keccak256(args[0]));
  if(action.command==='identity/anchor-ancestors')return !await contracts.principalWitness.anchored(ethers.keccak256(args[1][args[1].length-1]));
  if(action.command==='multichain/local-identity')return Boolean(await contracts.eligibilityMirror.submitLocalIdentity.staticCall(...args));
  if(action.command==='multichain/exposure')return Boolean(await contracts.exposureHub.submitExposure.staticCall(...args));
  if(action.command==='multichain/eligibility')return Boolean(await contracts.eligibilityMirror.submit.staticCall(...args));
  if(action.command==='multichain/refresh'){
    if(action.handoff){
      const prior=await pendingHandoff(contracts,action.handoff.member);
      if(!prior||prior.wallet.toLowerCase()!==args[0].toLowerCase()||prior.until!==action.handoff.until||Number(args[1])<prior.until)return false;
    }
    return Boolean(await contracts.exposureHub.refreshWork(...args));
  }
  if(action.command==='multichain/seal-epoch'){
    const epoch=await contracts.exposureHub.epochs(args[0]);if(epoch.complete)return false;
    const count=Number(await contracts.exposureHub.chainCount()),cursor=Number(await contracts.exposureHub.epochCursor(args[0]));
    for(let i=cursor;i<Math.min(count,cursor+Number(args[1]));++i)if(BigInt(await contracts.exposureHub.chainHorizon(await contracts.exposureHub.chainIds(i)))<BigInt(args[0]))return false;
    return count>cursor;
  }
  if(action.command==='finality/prove-ethereum')return (await contracts.ethereumFinality.headers(ethers.keccak256(args[0].executionHeader))).stateRoot===ethers.ZeroHash;
  if(action.command==='finality/observe-op'||action.command==='finality/observe-nitro'){
    const policy=await contracts.rollupOracle.policyHash(args[0]),hash=ethers.keccak256(args[1]);
    const id=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32','bytes32','bool'],[policy,hash,false]));return await contracts.rollupOracle.commitments(id)===ethers.ZeroHash;
  }
  if(action.command==='finality/observe-ethereum'){
    const observation=await contracts.rollupOracle.observeEthereum.staticCall(args[0]);
    return await contracts.rollupOracle.commitments(await contracts.rollupOracle.rootKey(observation))===ethers.ZeroHash;
  }
  if(action.command==='finality/revoke-op'){
    const r=args[0],policy=await contracts.rollupOracle.policyHash(r.source);
    const id=ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32','bytes32','bool'],[policy,r.blockHash,true]));return await contracts.rollupOracle.commitments(id)===ethers.ZeroHash;
  }
  if(action.command==='finality/relay'){
    if(!allowRelay||BigInt(action.value||0)>BigInt(maxRelayFeeWei))return false;
    const id=await contracts.rollupOracle.relayKey(args[0],args[3],args[4],args[5]);return !await contracts.rollupOracle.dispatched(id);
  }
  return true;
}
async function executeTasks(actions,{contracts,manifest,abis,provider,signer,send=false,sender,allowRelay=false,maxRelayFeeWei='1000000000000000'}){
  const results=[];let relaySpent=0n;
  for(const action of actions.slice(0,MAX_ACTIONS)){
    try{
      if(!SAFE_JOBS.has(action.command)||!await useful(action,contracts,{allowRelay,maxRelayFeeWei})){results.push({command:action.command,skipped:'No new permissionless proof work'});continue;}
      const cmd=buildCommand(action.command,action.args,manifest,abis),value=String(action.value||'0');
      if(action.command==='finality/relay'&&relaySpent+BigInt(value)>BigInt(maxRelayFeeWei)){results.push({command:action.command,skipped:'Operator relay fee budget for this cycle reached'});continue;}
      if(value!=='0'&&action.command!=='finality/relay')throw Error('Unexpected native value');
      const from=signer?.address,tx={to:cmd.to,data:cmd.data,value,...(from?{from}:{})};
      const code=await provider.getCode(cmd.to);if(code==='0x'||ethers.keccak256(code)!==manifest.contracts[cmd.target].codeHash)throw Error('Runtime mismatch');
      const decoded=cmd.iface.decodeFunctionResult(cmd.fragment,await provider.call(tx));
      if(BOOL_RECEIPTS.has(action.command)&&decoded[0]===false){results.push({command:action.command,skipped:'Proof already received'});continue;}
      if(!send){if(action.command==='finality/relay')relaySpent+=BigInt(value);results.push({command:action.command,simulated:true});continue;}
      if(!signer)throw Error('An explicitly enabled operator signer is required');
      sender=sender||new GovernanceTransactions({provider,signer,chainId:manifest.chainId});
      const result=await sender.execute(action.command,async()=>{
        if(!await useful(action,contracts,{allowRelay,maxRelayFeeWei}))return null;
        const state=cmd.iface.decodeFunctionResult(cmd.fragment,await provider.call(tx));
        if(BOOL_RECEIPTS.has(action.command)&&state[0]===false)return null;
        return {to:cmd.to,data:cmd.data,value};
      });
      if(action.command==='finality/relay'&&!result.skipped)relaySpent+=BigInt(value);
      results.push({command:action.command,...(result.skipped?{skipped:result.skipped}:{transactionHash:result.transactionHash})});
    }catch(error){
      results.push({command:action.command,skipped:'Proof unavailable or no executable transition'});
      if(/^(GOVERNANCE_|SIGNER_LOCK_)/.test(String(error.code||'')))break;
    }
  }
  return results;
}
module.exports={MAX_ACTIONS,MAX_WALLETS,SAFE_JOBS,loadJobs,readTasks,useful,executeTasks};

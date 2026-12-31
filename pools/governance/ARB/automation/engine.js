'use strict';
const { buildCommand, ethers } = require('../contract_commands');
const { GovernanceTransactions } = require('./signer-transactions');
const MAX_BATCH = 16;
const MIN_BINDING_MEMBERS = 100;
const INTERVAL_SECONDS = 6 * 60 * 60;
const PROJECT_ROTATION_SECONDS = 30 * 60;
const MAX_APPLICATIONS_PER_CYCLE = 100;
const MAX_FUNDED_PROJECTS_PER_CYCLE = 64;
const MAX_PROJECT_REFUNDS_PER_CYCLE = 4;
const APPLICATION_EXPOSURE_USD_E8 = 500n * 100000000n;
const OBJECTIVE_INVALIDITY = new Set([
  'InvalidProposal()', 'InvalidDecision()', 'InvalidState()', 'InvalidPublication()',
  'InvalidEvidence()', 'Expired()', 'Suspended()', 'Unauthorized()'
].map(signature => ethers.id(signature).slice(0, 10).toLowerCase()));
const objectiveInvalidity = data => typeof data === 'string' && data.length === 10
  && OBJECTIVE_INVALIDITY.has(data.toLowerCase());
const num = (value) => Number(value || 0);
const factoryBallot = action => [11,13,16,19,20].includes(num(action));
const asString = (value) => BigInt(value).toString();
const currentTie = item => num(item.proposal.result) === 3 && num(item.currentBallot) === num(item.id);
const reopening = item => num(item.proposal.action) === 11 && (currentTie(item)
  || (num(item.proposal.result) === 0 && item.proposal.continuation && !num(item.proposal.start)));
// Ask the contract when an unexecuted decision can be waived or a receipt is due.
const needsAttendanceReceipt = proposal => num(proposal.result) === 1
  || (!proposal.founderFactory && num(proposal.result) === 5 && [11, 14, 21].includes(num(proposal.action)));
const backedApplicant = (capital, timestamp) => capital && BigInt(capital.nonzero || 0) > 0n
  && (BigInt(capital.credited || 0) >= APPLICATION_EXPOSURE_USD_E8
    || (capital.valid && BigInt(capital.validUntil || 0) >= BigInt(timestamp)
      && BigInt(capital.value || 0) >= APPLICATION_EXPOSURE_USD_E8));
// An unavailable contract read postpones this financial task. Provider failures
// still abort the block-pinned cycle so the caller can retry the whole snapshot.
async function financialRead(read) {
  try { return await read(); }
  catch (error) {
    if (error.code !== 'CALL_EXCEPTION') throw error;
    return null;
  }
}
// A report of the current urgency, computed from the same pinned block as the
// maintenance plan. Expiry is enforced by Solidity even when no operator runs.
function deadlineAlerts(snapshot) {
  const alerts = [];
  function add(id, stage, cutoff) {
    const secondsLeft = num(cutoff) - num(snapshot.timestamp);
    if (secondsLeft <= 0 || secondsLeft > 72 * 3600) return;
    alerts.push({id:String(id), stage, deadline:num(cutoff), secondsLeft,
      thresholdHours:secondsLeft <= 24 * 3600 ? 24 : 72});
  }
  for (const item of snapshot.proposals || []) {
    const {id,proposal:p,decisionDeadline} = item;
    if (reopening(item)) add(id,'pool reopening',decisionDeadline);
    else if (num(p.result) === 0 && num(p.end) <= num(snapshot.timestamp)) add(id,'finalization',decisionDeadline);
    if (num(p.result) === 1) add(id,'execution',decisionDeadline);
  }
  for (const item of snapshot.instances || []) {
    if ([1,2].includes(num(item.authorization.state)))
      add(item.id,num(item.authorization.startedAt) ? 'installation' : 'start',item.deadline);
  }
  for (const item of snapshot.retirementWindows || []) add(item.digest,item.sent?'remote application':'relay',item.deadline);
  return alerts;
}

/** Only deterministic public transitions. Never votes, support,
 * risk approvals, proposal creation or wallet signatures. No DB determines rights. */
function maintenanceActions(snapshot) {
  const now = num(snapshot.timestamp);
  const actions = [];
  // Settle already-proven exclusions first, even before electorate preparation.
  // Do not fetch a fresh valuation to requalify a wallet that already expired.
  const expired = new Set((snapshot.members || [])
    .filter(m => !m.founder && m.active && m.eligible === false && m.wallet && m.wallet !== ethers.ZeroAddress)
    .map(m => m.wallet.toLowerCase()));
  const priority = [...expired];
  for (let i = 0; i < priority.length; i += MAX_BATCH)
    actions.push({ command: 'members/observe-batch', args: [priority.slice(i, i + MAX_BATCH)] });
  for(const incident of snapshot.incidents||[]){
    if(incident.fault&&num(incident.nextAt)<=now)actions.push({command:'incident/observe',args:[incident.vault,incident.kind,ethers.ZeroAddress,ethers.ZeroAddress]});
  }
  for (const digest of snapshot.cancellableRetirements || []) {
    actions.push({command: 'gateway/cancel-unrelayed-retirement', args: [digest]});
  }
  for (const item of snapshot.proposals || []) {
    const p = item.proposal;
    if (([0,1].includes(num(p.result)) || currentTie(item)) && num(item.decisionDeadline)>0 && now>=num(item.decisionDeadline)) {
      actions.push({command:'proposal/invalidate',args:[asString(item.id)]});
      continue;
    }
    if(([0,1].includes(num(p.result)) || currentTie(item)) && item.valid===false){actions.push({command:'proposal/invalidate',args:[asString(item.id)]});continue;}
    if(!p.founderFactory && num(item.review?.result)===1){if(now>=num(item.review.end))actions.push({command:'challenge/resolve',args:[asString(item.id)]});continue;}
    if (item.reviewOrderProgress === true) {
      actions.push({command:'proposal/advance-review-order',args:[asString(p.order)]});
      continue;
    }
    if(num(p.order)===num(snapshot.closedTechnicalCount)+1&&num(p.result)!==0&&!item.attendanceClosed
      && (!needsAttendanceReceipt(p) || item.attendanceReady === true)) actions.push({command:'proposal/settle-attendance',args:[asString(item.id),32]});
    if (num(p.start) === 0) {
      const poolExpired=factoryBallot(p.action)&&!p.continuation&&now>=num(p.createdAt)+7*86400;
      const eligible = num(item.electorate?.totalEligible);
      const openingReady = p.founderFactory ? eligible === 1
        : (num(p.action) === 0 && eligible >= 3) || (eligible >= MIN_BINDING_MEMBERS && item.financialReady);
      if (num(p.result) === 0 && item.electorate) {
        const canPrepare = item.valid === true && item.financialReady !== null
          && (!item.electorate.complete || item.electorate.membershipRevision !== snapshot.membershipRevision || openingReady);
        if (poolExpired || canPrepare) actions.push({command:'electorate/process',args:[asString(item.id),32]});
      }
      continue;
    }
    if (num(p.result) === 0 && now >= num(p.end) && item.finalizationReady !== false
        && (num(p.order) <= num(snapshot.finalizedTechnicalCount??snapshot.closedTechnicalCount) + 1
          || item.finalizationReady === true)) {
      actions.push({ command: 'finalize', args: [asString(item.id)] });
    } else if (num(p.result) === 1 && item.valid === true && item.effectReady !== false && now >= Math.max(num(p.eta), num(item.capacityReadyAt))) actions.push({ command: 'execute', args: [asString(item.id)] });
    else if (currentTie(item) && item.valid === true) actions.push({ command: 'restart-tied', args: [asString(item.id)] });
  }
  if (num(snapshot.readyCount) !== 0 && snapshot.technicalReady !== false) for (let i=0;i<Math.min(3,num(snapshot.readyCount));i++) actions.push({ command: 'proposal/open-next', args: [] });
  const due = [];
  for (const item of snapshot.members || []) {
    if (item.founder || item.eligible === null || !item.wallet || item.wallet === ethers.ZeroAddress || (!item.active && !item.applicant)) continue;
    if (!expired.has(item.wallet.toLowerCase()) && (item.refreshDue || now >= num(item.qualification?.checkedAt) + INTERVAL_SECONDS)) due.push(item.wallet);
  }
  const unique = [...new Set(due.map((a)=>a.toLowerCase()))];
  for(const wallet of unique){const member=(snapshot.members||[]).find(m=>m.wallet?.toLowerCase()===wallet);const pages=Math.ceil(num(member?.sources)/16);if(pages>1)for(let page=0;page<pages;page++)actions.push({command:'exposure/refresh',args:[wallet]});}
  const observed = new Set([...unique, ...priority]);
  for (const member of snapshot.members || []) {
    if (!member.refreshBallotQuote || observed.has(member.wallet.toLowerCase())) continue;
    const pages = Math.max(1, Math.ceil(num(member.sources) / MAX_BATCH));
    for (let i = 0; i < pages; i++) actions.push({ command: 'exposure/refresh', args: [member.wallet] });
  }
  let refunds=0;
  for(const item of snapshot.projects||[]){
    if(refunds>=MAX_PROJECT_REFUNDS_PER_CYCLE)break;
    if(!item.project.consumed&&BigInt(item.project.budget||0)>0n&&now>=num(item.project.expiresAt)){
      actions.push({command:'development/refund',args:[item.id]});
      refunds++;
    }
  }
  for (let i = 0; i < unique.length; i += MAX_BATCH) actions.push({ command: 'members/observe-batch', args: [unique.slice(i, i + MAX_BATCH)] });
  for (const item of snapshot.members || []) {
    const r=item.recovery;
    if(!item.founder&&item.active&&item.eligible&&item.recoveryQualified&&r
      &&String(r.owner).toLowerCase()===String(item.wallet).toLowerCase()
      &&num(r.requestedAt)>0&&now>=num(r.requestedAt)+7*86400)actions.push({command:'members/recovery-execute',args:[asString(item.id)]});
  }
  for (const item of snapshot.applications || []) {
    const a = item.application;
    if (!item.qualified || item.active === false || num(a.ballot) !== 0) continue;
    if (!a.queued || item.deferred) actions.push({ command: 'application/queue', args: [asString(item.id)] });
  }
  // One bounded canonical FIFO step, not one caller-selected opening per
  // candidate. Unknown/withdrawn heads cannot block later ready candidates.
  if (num(snapshot.admissionQueueLength) > 0) actions.push({command:'application/process',args:[32]});
  for(const item of snapshot.instances||[]){
    if([4,6].includes(num(item.authorization.state)))actions.push({command:'instance/expire',args:[item.id]});
    if (num(item.deadline) && now >= num(item.deadline)) continue;
    if(!item.bundle||!item.rawConfiguration||item.protected||now<num(item.authorization.eta)||![1,2].includes(num(item.authorization.state)))continue;
    const start=num(item.authorization.state)===1?0:num(item.nextComponent);
    const components=item.bundle.components;
    for(let index=start;index<components.length;index++)actions.push({command:index===0?'factory/start':'factory/advance',args:index===0?[item.id,item.rawConfiguration,components[index].creationCode,components[index].proof]:[item.id,components[index].creationCode,components[index].proof]});
    actions.push({command:'factory/finish',args:[item.id]});
  }
  for (const item of snapshot.protections || []) {
    const {protection,electorate}=item;
    if (item.financialValid !== true || item.protectionFloorMet !== true) continue;
    if (protection.modelId!==item.id || protection.used || !num(protection.openedAt) || now >= num(protection.openedAt)+86400) continue;
    const pages=electorate.complete
      ? Number(num(electorate.totalEligible)>=MIN_BINDING_MEMBERS && num(protection.approvals)>num(electorate.eligible)/2)
      : Math.ceil((num(electorate.seats)-num(electorate.cursor))/32);
    for(let i=0;i<pages;i++) actions.push({command:'protection/process',args:[
      item.id,32,protection.alternative||ethers.ZeroHash,protection.subject,num(protection.reason),protection.evidence
    ]});
  }
  for(const pool of snapshot.depositorPools||[]){
    if(num(pool.queue.nextDueAt)!==0&&num(pool.queue.nextDueAt)<=now){
      for(let i=0;i<Math.ceil((num(pool.queue.length)-num(pool.queue.cursor))/256);i++)actions.push({command:'depositor/maturities',args:[pool.vault,256]});
    }
    const p=pool.proposal;
    if(!p){
      if(num(pool.nextQueued)) actions.push({command:'depositor/release',args:[pool.vault]});
      continue;
    }
    if(num(p.outcome)===1&&now>=num(p.expiresAt))actions.push({command:'depositor/release',args:[pool.vault]});
    else if(pool.stale)actions.push({command:'depositor/invalidate',args:[asString(pool.id)]});
    else if(num(p.outcome)===0&&now>=num(p.endsAt))actions.push({command:'depositor/finalize',args:[asString(pool.id)]});
    else if(num(p.outcome)===1&&now>=num(p.executableAt)&&now<num(p.expiresAt))actions.push({command:'depositor/execute',args:[asString(pool.id)]});
  }
  return actions;
}
async function readSnapshot(contracts, provider, _cursor = {}, pageSize = 50, modelBundles = {}, { scanMembers = true } = {}) {
  if (!Number.isInteger(pageSize) || pageSize < 1 || pageSize > 100) throw new Error('Invalid page size');
  const block = await provider.getBlock('latest');if(!block)throw new Error('Block unavailable');
  const at={blockTag:block.number};
  const result={timestamp:block.timestamp,blockNumber:block.number,members:[],proposals:[],applications:[],instances:[],protections:[],depositorPools:[],projects:[],cursor:{}};
  result.membershipRevision=contracts.membership.revision?String(await contracts.membership.revision(at)):undefined;
  result.closedTechnicalCount=await contracts.governance.closedTechnicalCount(at);result.finalizedTechnicalCount=contracts.governance.finalizedTechnicalCount?await contracts.governance.finalizedTechnicalCount(at):result.closedTechnicalCount;result.readyCount=await contracts.governance.readyCount(at);
  const reviewedAdoptions = contracts.snapshots?.openAdoptedReviews ? num(await contracts.snapshots.openAdoptedReviews(at)) : 0;
  const scan=async(total,read)=>{for(let start=1;start<=num(total);start+=pageSize){const end=Math.min(num(total),start+pageSize-1);for(let batch=start;batch<=end;batch+=MAX_BATCH)await Promise.all(Array.from({length:Math.min(MAX_BATCH,end-batch+1)},(_,offset)=>read(batch+offset)));}};
  const walletAccount = async wallet => ({
    qualification: await contracts.membership.account(wallet, at),
    sources: contracts.exposure ? await contracts.exposure.walletSourceCount(wallet, at) : 0,
  });
  if (!scanMembers) {
    // Pages use the same pinned block, even if a concurrent keeper removes a
    // seat. Only due addresses cross the RPC boundary, never the full ledger.
    let offset = 0;
    do {
      let page;
      try {
        page = await contracts.membership.pendingExclusions(offset, at);
      } catch (error) {
        // An older membership has no paginated view. Keep the existing full
        // scan cadence, and surface RPC failures or interruptions after page one.
        if (offset === 0 && error.code === 'CALL_EXCEPTION' && error.action === 'call' && error.data === '0x') break;
        throw error;
      }
      const [expired, count, due] = page;
      for (const wallet of expired) result.members.push({wallet, active:true, eligible:false});
      for (const wallet of due) {
        const sources = contracts.exposure ? await financialRead(() => contracts.exposure.walletSourceCount(wallet, at)) : 0;
        if (sources !== null) result.members.push({wallet, active:true, eligible:true, refreshDue:true, sources});
      }
      offset += MAX_BATCH;
      if (offset >= num(count)) break;
    } while (true);
  }
  if (scanMembers) await scan(await contracts.membership.seatCount(at),async(id)=>{
    const seat=await contracts.membership.seats(id,at);
    // Historical seats stay on-chain, but former members need no financial
    // monitoring. A new application will reintroduce its wallet separately.
    if(!seat.active)return;
    const recovery=await contracts.governance.walletRecovery(id,at);
    const pending=id!==1&&seat.active&&num(recovery.requestedAt)>0&&String(recovery.owner).toLowerCase()===String(seat.wallet).toLowerCase()&&String(recovery.epoch)===String(seat.epoch);
    const position = await financialRead(async () => ({
      eligible: await contracts.governance.isEligibleMember(seat.wallet, at),
      ...await walletAccount(seat.wallet),
    }));
    const recoveryQualified = position && pending
      ? await financialRead(() => contracts.membership.qualified(recovery.replacement, at)) : false;
    result.members.push({id,wallet:seat.wallet,founder:id===1,active:seat.active,eligible:null,...position,
      recovery:pending?recovery:null,recoveryQualified});
    if (position && pending && recoveryQualified !== null) {
      const replacement = await financialRead(() => walletAccount(recovery.replacement));
      if (replacement) result.members.push({wallet:recovery.replacement,active:false,applicant:true,eligible:false,...replacement});
    }
  });
  // The on-chain index contains only proposals with unfinished maintenance.
  // Withdrawn and settled history cannot make every cycle grow without bound.
  await scan(await contracts.governance.maintenanceProposalCount(at),async(index)=>{
    const id=await contracts.governance.maintenanceProposalId(index-1,at);
    const p=await contracts.governance.proposal(id,at);
    const item={id,proposal:p,review:p.founderFactory ? null : await contracts.governance.challenge(id,at)};
    if (num(p.start)===0 && p.queued) {
      // Only the confirmed governor can waive this proposal's interval.
      // Seat 1 alone and the historical seat count are insufficient.
      item.authorReadyAt=num(p.proposerSeat)===0?0:await contracts.governance.nextTechnicalOpening(p.proposerSeat,at);
    }
    const root = num(p.order) || num(p.result) === 3 ? await contracts.governance.roots(p.root,at) : null;
    if (root) item.attendanceClosed = Boolean(root.attendanceClosed);
    if (num(p.result) === 3) item.currentBallot = num(root.currentBallot);
    if ((reopening(item) || ([0,1].includes(num(p.result)) && num(p.start) && num(p.action) !== 0))
        && contracts.governance.decisionDeadline) {
      item.decisionDeadline = num(await contracts.governance.decisionDeadline(id, at));
      if (item.decisionDeadline && result.timestamp >= item.decisionDeadline) {
        result.proposals.push(item);
        return;
      }
    }
    if (num(p.order) === num(result.closedTechnicalCount) + 1 && !item.attendanceClosed
        && needsAttendanceReceipt(p)) {
      try {
        item.attendanceReady = await contracts.governance.settleAttendance.staticCall(id, 32, at);
      } catch (error) {
        if (error.code !== 'CALL_EXCEPTION') throw error;
        item.attendanceReady = false; // A failed receipt read gives this keeper no authority to waive attendance.
      }
    }
    if ([0,1,3].includes(num(p.result)) && contracts.governance.assertDecisionValid) {
      try { await contracts.governance.assertDecisionValid(id, at); item.valid = true; }
      catch (error) {
        if (error.code !== 'CALL_EXCEPTION') throw error;
        if (objectiveInvalidity(error.data)) item.valid = false;
      }
    }
    if (num(p.action) === 21 && num(p.result) === 1 && item.valid === true) {
      const [chain, pool] = ethers.AbiCoder.defaultAbiCoder().decode(['uint256','bytes32','uint8'], p.payload);
      if (chain === contracts.chainId) {
        const vault = ethers.getAddress(ethers.dataSlice(pool, 12));
        item.capacityReadyAt = await contracts.retirementRegistry.nextCapacityChangeAt(vault, at);
      }
    }
    if (reviewedAdoptions && num(p.result) === 1 && num(p.eta) <= result.timestamp) {
      try {
        await contracts.snapshots.assertNoEarlierReviewedEffect(p.order, at);
      } catch (error) {
        if (error.code !== 'CALL_EXCEPTION') throw error;
        item.effectReady = false;
      }
    }
    if (num(p.result) === 0) {
      if (num(p.start) && num(p.end) <= result.timestamp && num(item.review?.result) !== 1
          && (reviewedAdoptions || num(p.order) > num(result.finalizedTechnicalCount) + 1)) {
        // Preview the authoritative ordering and conflict checks even when the
        // earlier contested ballot is outside this keeper's maintenance page.
        try {
          item.finalizationReady = await contracts.snapshots.canFinalizeOrder(BigInt(result.finalizedTechnicalCount) + 1n, p.order, at);
          if (!item.finalizationReady && num(p.order) > num(result.finalizedTechnicalCount) + 33 && contracts.capitalSnapshots) {
            item.reviewOrderProgress = await contracts.capitalSnapshots.advanceReviewOrder.staticCall(p.order, at);
          }
        } catch (error) {
          if (error.code !== 'CALL_EXCEPTION') throw error;
          item.finalizationReady = false;
        }
      }
      const snap = await contracts.governance.proposalSnapshots(id, at);
      if (num(snap)) {
        const electorate = await contracts.snapshots.snapshot(snap, at);
        item.electorate = { ...(electorate.toObject?.() || electorate), membershipRevision: String(electorate.membershipRevision) };
        item.financialReady = Boolean(p.founderFactory) || num(p.action) === 0;
        if (!item.financialReady && !num(p.start) && contracts.capitalSnapshots) {
          const status = await financialRead(async () => {
            const capital = await contracts.capitalSnapshots.snapshot(snap, at);
            const ready = capital.valid || BigInt(await contracts.exposure.votingRevision(at)) > BigInt(capital.revision);
            const refresh = scanMembers && item.valid === true && electorate.complete && num(electorate.totalEligible) >= 100
              && !capital.valid && !(await contracts.snapshots.finalityBound(snap, at));
            return {ready, refresh};
          });
          item.financialReady = status?.ready ?? null;
          item.refreshNativeCapital = status?.refresh;
        }
      }
    }
    result.proposals.push(item);
  });
  // A qualified seat can have an expired voting quote between six-hour membership controls.
  // Refresh only stale invested seats for a blocked native ballot, during the normal full scan.
  if (result.proposals.some(item => item.refreshNativeCapital)) {
    const voters = result.members.filter(m => m.active && m.eligible && !m.founder);
    for (let offset = 0; offset < voters.length; offset += MAX_BATCH) {
      await Promise.all(voters.slice(offset, offset + MAX_BATCH).map(async member => {
        const capital = await financialRead(() => contracts.exposure.capital(member.wallet, at));
        if (!capital) return;
        member.refreshBallotQuote = num(capital.nonzero) > 0
          && (!capital.valid || BigInt(capital.validUntil) < BigInt(block.timestamp));
      }));
    }
  }
  const queued=result.proposals.filter(item=>item.proposal.queued&&num(item.proposal.result)===0&&num(item.proposal.start)===0);
  let financialReferenceReady = true;
  const requiresCapital = p => !p.founderFactory && num(p.action) !== 0;
  if (contracts.exposure?.snapshotTime && queued.some(item => requiresCapital(item.proposal))) {
    try {
      const reference = num(await contracts.exposure.snapshotTime(at));
      financialReferenceReady = reference > 0 && reference <= num(block.timestamp);
    } catch (error) {
      if (error.code !== 'CALL_EXCEPTION') throw error;
      financialReferenceReady = false;
    }
  }
  result.technicalReady=queued.some(item=>{
    const proposal=item.proposal;
    // A failing candidate alone cannot consume a signer transaction each
    // cycle. A valid peer still permits FIFO rotation past that candidate.
    if (factoryBallot(proposal.action) && !proposal.continuation
        && num(block.timestamp) >= num(proposal.createdAt) + 7*86400) return true;
    if (item.valid !== true || (requiresCapital(proposal) && (!financialReferenceReady || item.financialReady === null))) return false;
    if(!factoryBallot(proposal.action)||proposal.continuation)return num(item.authorReadyAt)<=num(block.timestamp);
    const created=num(proposal.createdAt),now=num(block.timestamp);
    // Before 48 hours there is only discussion, so do not pay for a
    // no-op opening. After seven days a public call records expiry.
    return created>0&&(now>=created+7*86400||now>=created+48*3600&&num(item.authorReadyAt)<=now);
  });
  // Attendance may already be waived when a reservation becomes cancellable.
  // Discover it from the canonical pool registry independently of ballot maintenance.
  const registry = contracts.retirementRegistry;
  if (registry && BigInt(await registry.remoteReservedClosures(at)) > 0n) {
    const count = num(await registry.remotePoolCount(at));
    const length = Math.min(count, MAX_BATCH);
    if (count > 0) {
      const start = num(_cursor.retirements) % count;
      const candidates = await Promise.all(Array.from({length}, async (_, index) => {
        const pool = await registry.remotePoolIds((start + index) % count, at);
        const digest = await contracts.gateway.poolRetirementEnvelope(pool, at);
        if (digest === ethers.ZeroHash) return null;
        if (contracts.gateway.getEnvelope && contracts.gateway.retirementProgress) {
          const envelope = await contracts.gateway.getEnvelope(digest, at);
          const progress = await contracts.gateway.retirementProgress(envelope.decisionId, at);
          if (!num(progress.stage)) (result.retirementWindows ||= []).push({digest,sent:progress.sent,deadline:num(progress.deadline)});
        }
        try {
          await contracts.gateway.cancelUnrelayedRetirement.staticCall(digest, at);
          return digest;
        } catch (error) {
          if (error.code !== 'CALL_EXCEPTION') throw error;
          return null;
        }
      }));
      result.cancellableRetirements = candidates.filter(Boolean);
      result.cursor.retirements = (start + length) % count;
    }
  }
  result.admissionQueueLength=await contracts.membership.admissionQueueLength(at);
  // Applications require funded exposure. Bound the RPC scan and do not spend
  // keeper gas observing an applicant whose backed stake has since vanished.
  const applicationTotal=num(await contracts.membership.applicationCount(at));
  const previousApplication=num(_cursor.applications);
  const applicationStart=previousApplication>=1&&previousApplication<=applicationTotal?previousApplication:1;
  const applicationsToRead=Math.min(applicationTotal,MAX_APPLICATIONS_PER_CYCLE);
  for(let offset=0;offset<applicationsToRead;offset+=MAX_BATCH){
    await Promise.all(Array.from({length:Math.min(MAX_BATCH,applicationsToRead-offset)},async(_,index)=>{
      const id=(applicationStart+offset+index-1)%applicationTotal+1;
      const a=await contracts.membership.applications(id,at);
      const active=BigInt(await contracts.membership.activeApplication(a.wallet,at))===BigInt(id);
      const pending=active&&num(a.ballot)===0;
      const capital=pending&&contracts.exposure?await financialRead(() => contracts.exposure.capital(a.wallet,at)):null;
      const funded=backedApplicant(capital,block.timestamp);
      const qualified=funded&&await financialRead(() => contracts.membership.qualified(a.wallet,at));
      result.applications.push({id,application:a,active,deferred:pending&&await contracts.membership.admissionDeferred(id,at),qualified});
      if(funded && qualified !== null) {
        const account = await financialRead(() => walletAccount(a.wallet));
        if (account) result.members.push({wallet:a.wallet,active:false,applicant:true,eligible:false,...account});
      }
    }));
  }
  result.cursor.applications=applicationTotal===0?1:(applicationStart+applicationsToRead-1)%applicationTotal+1;
  // Scan only still-escrowed funded projects. The deterministic time window
  // rotates even after a process restart; the historical index is never read.
  const projectTotal=contracts.governance.fundedProjectCount?num(await contracts.governance.fundedProjectCount(at)):0;
  if(projectTotal){
    const start=(Math.floor(block.timestamp/PROJECT_ROTATION_SECONDS)*MAX_FUNDED_PROJECTS_PER_CYCLE)%projectTotal;
    const count=Math.min(projectTotal,MAX_FUNDED_PROJECTS_PER_CYCLE);
    for(let offset=0;offset<count;offset+=MAX_BATCH){
      await Promise.all(Array.from({length:Math.min(MAX_BATCH,count-offset)},async(_,index)=>{
        const id=await contracts.governance.fundedProjectId((start+offset+index)%projectTotal,at);
        result.projects.push({id,project:await contracts.governance.project(id,at)});
      }));
    }
  }
  await scan(await contracts.catalogue.instanceCount(at),async(id)=>{const key=await contracts.catalogue.instanceIds(id-1,at);const authorization=await contracts.catalogue.authorization(key,at);const row={id:key,authorization};
    if ([1,2].includes(num(authorization.state)) && contracts.catalogue.instanceDeadline)
      row.deadline = num(await contracts.catalogue.instanceDeadline(key,at));
    if(contracts.factory&&[1,2].includes(num(authorization.state))){
      const model=(await contracts.catalogue.model(authorization.request.modelId,at))[0];const bundle=modelBundles[authorization.request.modelId];
      if(bundle&&String(model.factory).toLowerCase()===String(await contracts.factory.getAddress()).toLowerCase()&&bundle.templateRoot===model.templateRoot&&num(bundle.profile)===num(model.profile)){
        row.bundle=bundle;row.rawConfiguration=await contracts.catalogue.configuration(authorization.request.configurationHash,at);row.protected=await contracts.catalogue.protectedNow(authorization.request.modelId,at);
        const installer=await contracts.factory.installers(key,at);
        if(installer!==ethers.ZeroAddress){const workspace=new ethers.Contract(installer,['function nextComponent() view returns(uint8)'],provider);row.nextComponent=await workspace.nextComponent(at);}
      }
    }
    result.instances.push(row);});
  // Read once per pinned block, only when there is a pending protection.
  let protectionFloor;
  await scan(await contracts.catalogue.modelCount(at), async id => {
    const key = await contracts.catalogue.modelIds(id - 1, at);
    const protection = await contracts.catalogue.protectionInfo(key, at);
    if (!num(protection.snapshotId) || protection.used || protection.modelId !== key
        || block.timestamp >= num(protection.openedAt) + 86400) return;
    protectionFloor ??= financialRead(() => contracts.membership.hasBindingElectorate(at));
    const protectionFloorMet = await protectionFloor;
    if (protectionFloorMet !== true) return;
    const financialValid = await financialRead(() => contracts.snapshots.financialValid(protection.snapshotId, at));
    if (!financialValid) return;
    const electorate = await contracts.snapshots.snapshot(protection.snapshotId, at);
    result.protections.push({id:key, protection, electorate, financialValid, protectionFloorMet});
  });
  if(contracts.depositorVoting){
    const address=await contracts.depositorVoting.registry(at);const reg=new ethers.Contract(address,['function vaultCount() view returns(uint256)','function vaultAt(uint256) view returns(address)'],provider);
    await scan(await reg.vaultCount(at),async(index)=>{const vault=await reg.vaultAt(index-1,at);const pool=await contracts.depositorVoting.pools(vault,at);if(pool.engine===ethers.ZeroAddress)return;const row={vault,queue:await contracts.depositorVoting.maturityQueue(vault,at)};const id=await contracts.depositorVoting.pendingProposal(vault,at);if(id===0n)row.nextQueued=await contracts.depositorVoting.nextQueuedProposal(vault,at);else{row.id=id;row.proposal=await contracts.depositorVoting.getProposal(id,at);try{const bounds=await contracts.depositorVoting.parameterBounds(vault,row.proposal.parameter,at);row.stale=bounds.engineRevision!==row.proposal.engineRevision||bounds.hedgeRevision!==row.proposal.hedgeRevision;}catch{row.stale=null;}}result.depositorPools.push(row);});
  }
  // Fixed read-only predicates only. Unknown allowances require an explicit
  // public report; transaction failures and unavailable RPCs never become proof.
  result.incidents=[];
  if(contracts.safety)for(const pool of result.depositorPools){
    for(const kind of [1,2,4,5,6]){
      try{
        const args=[pool.vault,kind,ethers.ZeroAddress,ethers.ZeroAddress];
        const fault=await contracts.safety.checkFault(...args,at);
        if(fault)result.incidents.push({vault:pool.vault,kind,fault:true,nextAt:await contracts.safety.nextObservationAt(...args,at)});
      }catch{/* No assertion about a failed read. Other maintenance continues. */}
    }
  }
  // Promise completion order cannot change priority or starve a later seat.
  result.members.sort((a,b)=>a.wallet.localeCompare(b.wallet));result.proposals.sort((a,b)=>num(a.id)-num(b.id));result.applications.sort((a,b)=>num(a.id)-num(b.id));
  return result;
}
async function executeActions(actions,{manifest,abis,provider,signer,send=false,maxTransactions=Infinity,transactionSender,signerOptions={}}) {
  const result=[];
  let sender=transactionSender;
  for(const action of actions.slice(0,maxTransactions)){
    try{
      const incidentUseful=async()=>{
        if(action.command!=='incident/observe')return true;
        const contract=new ethers.Contract(manifest.contracts.safety.address,abis.ObjectivePoolSafety,provider);
        const latest=await provider.getBlock('latest');
        return Boolean(await contract.checkFault(...action.args))&&BigInt(await contract.nextObservationAt(...action.args))<=BigInt(latest.timestamp);
      };
      if(!await incidentUseful()){result.push({command:action.command,skipped:'No due positive incident observation'});continue;}
      if(action.command==='electorate/process'){
        const g=new ethers.Contract(manifest.contracts.governance.address,abis.TechnicalGovernance,provider);
        const snapshotId=await g.proposalSnapshots(action.args[0]),alreadyOpened=num((await g.proposal(action.args[0])).start)!==0;
        const s=new ethers.Contract(manifest.contracts.snapshots.address,abis.ElectorateSnapshots,provider);
        if(alreadyOpened&&(await s.snapshot(snapshotId)).complete){result.push({command:action.command,skipped:'Electorate already complete'});continue;}
      }
      if(action.command==='depositor/maturities'){
        const v=new ethers.Contract(manifest.contracts.depositorVoting.address,abis.DepositorVoting,provider);const queue=await v.maturityQueue(action.args[0]);const latest=await provider.getBlock('latest');if(num(queue.nextDueAt)===0||num(queue.nextDueAt)>latest.timestamp){result.push({command:action.command,skipped:'No mature work'});continue;}
      }
      const cmd=buildCommand(action.command,action.args,manifest,abis);const from=signer?.address;
      const output=await provider.call({to:cmd.to,data:cmd.data,...(from?{from}:{})});
      const decoded=cmd.iface.decodeFunctionResult(cmd.fragment,output);
      if(['members/observe','members/observe-batch','financial/sync','instance/expire','proposal/settle-attendance','proposal/advance-review-order','depositor/release','protection/process'].includes(action.command)&&decoded.length===1&&(decoded[0]===false||decoded[0]===0n)){result.push({command:action.command,skipped:'No state transition'});continue;}
      if(!send){result.push({command:action.command,simulated:true});continue;}
      if(!signer)throw new Error('Signer required for explicit send mode');
      sender=sender||new GovernanceTransactions({provider,signer,chainId:manifest.chainId,...signerOptions});
      const tx=await sender.execute(action.command,async()=>{
        if(!await incidentUseful())return null;
        const current=await provider.call({to:cmd.to,data:cmd.data,...(from?{from}:{})});
        const state=cmd.iface.decodeFunctionResult(cmd.fragment,current);
        if(['members/observe','members/observe-batch','financial/sync','instance/expire','proposal/settle-attendance','proposal/advance-review-order','depositor/release','protection/process'].includes(action.command)&&state.length===1&&(state[0]===false||state[0]===0n))return null;
        return {to:cmd.to,data:cmd.data};
      });
      result.push({command:action.command,...(tx.skipped?{skipped:tx.skipped}:{transactionHash:tx.transactionHash})});
    }catch(error){
      if(/^(GOVERNANCE_|SIGNER_LOCK_)/.test(String(error.code||''))){
        result.push({command:action.command,skipped:'Signer state unavailable or changed; retry from a fresh cycle',code:error.code,...(error.recoveredTransaction?{recoveredTransactionHash:error.recoveredTransaction.transactionHash}:{})});
        break; // Never allocate another nonce after an ambiguous broadcast.
      }
      result.push({command:action.command,skipped:'No useful executable transition or RPC unavailable'});
    }
  }
  return result;
}
module.exports={MAX_BATCH,INTERVAL_SECONDS,deadlineAlerts,maintenanceActions,readSnapshot,executeActions};

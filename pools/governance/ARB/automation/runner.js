'use strict';
require('../runtime-security.cjs').assertPatchedNode();
const fs = require('node:fs');
const path = require('node:path');
const { ethers, loadManifest, CONTRACT_NAMES, OPTIONAL_CONTRACT_TARGETS } = require('../contract_commands');
const { readSnapshot, maintenanceActions, executeActions, deadlineAlerts } = require('./engine');
const { GovernanceTransactions, stateDirectory } = require('./signer-transactions');
const {loadJobs,readTasks,executeTasks}=require('./multichain-maintenance');
const { maintainRebates, LOG_BLOCKS } = require('./rebate-settlement');
const MEMBER_SCAN_SECONDS = 6 * 60 * 60;
function createSnapshotReader(read, clock = () => Date.now() / 1000) {
  let nextMemberScanAt = 0;
  let membershipRevision;
  let knownWallets = [];
  return {
    read: async () => {
      const now = clock();
      let full = now >= nextMemberScanAt;
      let snapshot = await read(full);
      if (!full && membershipRevision !== undefined
        && snapshot.membershipRevision !== membershipRevision) {
        snapshot = await read(true);
        full = true;
      }
      if (full) {
        membershipRevision = snapshot.membershipRevision;
        nextMemberScanAt = now + MEMBER_SCAN_SECONDS;
        knownWallets = (snapshot.members || []).filter(member => !member.founder && (member.active || member.applicant)).map(member => member.wallet);
      }
      snapshot.fullMemberScan = full;
      return snapshot;
    },
    wallets: (snapshot) => [...new Set([...knownWallets,
      ...(snapshot.members || []).filter(member => !member.founder && (member.active || member.applicant)).map(member => member.wallet)])],
  };
}
async function readPreparation(contracts, provider, id) {
  const at = { blockTag: await provider.send('eth_blockNumber', []) };
  const proposal = await contracts.governance.proposal(id, at);
  if (proposal.queued || proposal.start !== 0n || Number(proposal.result) !== 0) return null;
  const snapshotId = await contracts.governance.proposalSnapshots(id, at);
  if (snapshotId === 0n) return null;
  const page = await contracts.snapshots.snapshot(snapshotId, at);
  if (page.complete || page.cursor >= page.seats) return null;
  return { snapshotId, cursor: Number(page.cursor), seats: Number(page.seats) };
}

async function runPriorityCycle({ read, plan, execute, readPage, wait, shouldStop = () => false, priorityWindowMs = 0 }) {
  if (priorityWindowMs) {
    await wait(priorityWindowMs);
    if (shouldStop()) return { snapshot: null, results: [] };
  }
  // Read only after the public window: no duplicate full-population RPC scan.
  const snapshot = await read();
  const planned = plan(snapshot);
  let actions = planned;
  const results = [];
  const isPreparation = action => ['proposal/open-next', 'electorate/process'].includes(action.command);
  const signerStopped = () => results.some(result => result.code);
  const needsCapital = snapshot.proposals?.some(({proposal, valid, electorate}) =>
    !proposal.founderFactory && Number(proposal.action) > 0 && Number(proposal.result) === 0
    && Number(proposal.start) === 0 && valid === true && (proposal.queued || electorate));
  if (needsCapital) {
    const isQuoteWork = action => ['exposure/refresh', 'members/observe-batch'].includes(action.command);
    const quotes = planned.filter(isQuoteWork);
    if (quotes.length) {
      results.push(...await execute(quotes));
      if (shouldStop() || signerStopped()) return { snapshot, results };
      if (results.some(result => result.transactionHash)) {
        // New quotes have a new financial revision. Use it before it expires.
        actions = [...plan(await read()).filter(isPreparation), ...planned.filter(a => !isQuoteWork(a) && !isPreparation(a))];
      } else actions = planned.filter(a => !isQuoteWork(a));
    }
  }
  const split = actions.findLastIndex(isPreparation) + 1;
  const first = actions.slice(0, split);
  const initial = first.length ? await execute(first) : [];
  results.push(...initial);
  // open-next selects the FIFO head on-chain. A competing keeper may have
  // changed that head since planning; only follow actual initialized snapshots.
  const preparing = new Set();
  for (const [index, result] of initial.entries()) {
    if (!result.transactionHash || !readPage) continue;
    if (result.command === 'electorate/process') preparing.add(String(first[index].args[0]));
    if (result.command === 'proposal/open-next') {
      for (const item of snapshot.proposals || []) {
        if (item.proposal.queued) preparing.add(String(item.id));
      }
    }
  }
  for (const id of preparing) {
    if (shouldStop() || signerStopped()) break;
    const currentPage = async () => {
      try { return await readPage(id); }
      catch {
        results.push({ command: 'electorate/process', proposalId: id, skipped: 'Preparation read unavailable' });
        return null;
      }
    };
    let page = await currentPage();
    if (!page) continue;
    // Bound work by one full electorate even if revisions keep replacing the snapshot.
    const budget = Math.ceil(page.seats / 32);
    for (let i = 0; i < budget && !shouldStop(); i++) {
      const [step] = await execute([{ command: 'electorate/process', args: [id, 32] }]);
      if (!step) break;
      results.push(step);
      if (!step.transactionHash) break;
      const next = await currentPage();
      if (!next || (next.snapshotId === page.snapshotId && next.cursor <= page.cursor)) break;
      page = next;
    }
  }
  if (shouldStop() || signerStopped()) return { snapshot, results };
  if (split < actions.length) results.push(...await execute(actions.slice(split)));
  if (signerStopped()) return { snapshot, results };
  const applicantAtFinalMilestone = (snapshot.members || []).some(member =>
    member.applicant && Number(member.qualification?.stage || 0) >= 2);
  if (priorityWindowMs && (planned.some(action => action.command === 'application/queue')
    || (applicantAtFinalMilestone && planned.some(action => action.command === 'members/observe-batch')))) {
    // A J14 observation, queueing and admission must finish in this cycle:
    // the qualification snapshot is fresh for only 30 minutes on-chain.
    for (const command of ['application/queue', 'application/process']) {
      await wait(priorityWindowMs);
      if (shouldStop()) break;
      const followup = plan(await read()).filter(action => action.command === command);
      if (followup.length) results.push(...await execute(followup));
      if (signerStopped()) break;
    }
  }
  return { snapshot, results };
}
async function main(env = process.env, argv = process.argv.slice(2), { authorizeSend, priorityWindowMs = 0 } = {}) {
  const send = argv.includes('--send'); const once = argv.includes('--once');
  const cadence = Math.max(60, Number(env.GOVERNANCE_INTERVAL_SECONDS || 1800));
  if (!env.GOVERNANCE_RPC_URL || !env.GOVERNANCE_MANIFEST) throw new Error('Manifest and operator RPC required');
  const manifest = loadManifest(env.GOVERNANCE_MANIFEST);
  const provider = new ethers.JsonRpcProvider(env.GOVERNANCE_RPC_URL);
  if ((await provider.getNetwork()).chainId !== BigInt(manifest.chainId)) throw new Error('chainId mismatch');
  const abis = JSON.parse(fs.readFileSync(path.join(__dirname, '../abi.json'), 'utf8'));
  const contracts = {chainId: BigInt(manifest.chainId)};
  for (const [key, name] of Object.entries(CONTRACT_NAMES)) {
    const entry = manifest.contracts[key];
    if (OPTIONAL_CONTRACT_TARGETS.has(key) && (!entry || entry.address === ethers.ZeroAddress)) continue;
    if (!entry || entry.name !== name || !ethers.isAddress(entry.address) || entry.address === ethers.ZeroAddress) throw new Error('Manifest not configured');
    const runtime = await provider.getCode(entry.address);
    if (runtime === '0x' || (entry.codeHash && ethers.keccak256(runtime) !== entry.codeHash)) throw new Error('Runtime mismatch');
    contracts[key] = new ethers.Contract(entry.address, abis[name], provider);
  }
  contracts.retirementRegistry = new ethers.Contract(await contracts.gateway.registry(), [
    'function nextCapacityChangeAt(address vault) view returns (uint64)',
    'function remoteReservedClosures() view returns (uint256)',
    'function remotePoolCount() view returns (uint256)',
    'function remotePoolIds(uint256) view returns (bytes32)',
  ], provider);
  let modelBundles = {};
  if(env.GOVERNANCE_FACTORY_MODELS_FILE){try{modelBundles=JSON.parse(fs.readFileSync(env.GOVERNANCE_FACTORY_MODELS_FILE,'utf8')).models||{};}catch{process.stderr.write('Factory bundles unavailable; governance maintenance continues.\n');}}
  const signer = send ? new ethers.Wallet(env.GOVERNANCE_PRIVATE_KEY || '', provider) : null;
  const transactionSender = send ? new GovernanceTransactions({provider,signer,chainId:manifest.chainId,stateDir:stateDirectory(env),authorizeSend}) : null;
  let stopped = false; let cursor = {}; let rebateState; let multichainCursor=0; let multichainJobCursor=0; let wake;
  const snapshots = createSnapshotReader(scanMembers => readSnapshot(contracts, provider, cursor, 50, modelBundles, { scanMembers }));
  for (const signal of ['SIGTERM', 'SIGINT']) process.once(signal, () => { stopped = true; wake?.(); });
  do {
    try {
      // A restart may have left a signed transaction without a returned receipt.
      // Resolve that exact transaction before taking the next state snapshot.
      await transactionSender?.reconcile();
      const sleep = (duration) => new Promise(resolve => {
        const timer = setTimeout(() => { wake = undefined; resolve(); }, duration);
        wake = () => { clearTimeout(timer); wake = undefined; resolve(); };
      });
      const { snapshot, results } = await runPriorityCycle({
        read: snapshots.read,
        plan: maintenanceActions,
        readPage: id => readPreparation(contracts, provider, id),
        execute: actions => executeActions(actions, { manifest, abis, provider, signer, send, transactionSender }),
        wait: sleep,
        shouldStop: () => stopped,
        priorityWindowMs: send ? priorityWindowMs : 0,
      });
      if (stopped) break;
      cursor = snapshot.cursor;
      let rebates;
      if (env.GOVERNANCE_REBATE_SETTLEMENT !== 'false') {
        try {
          const settled = await maintainRebates({ manifest, provider, governance: contracts.governance,
            state: rebateState, sender: transactionSender, send,
            logBlocks: Number(env.GOVERNANCE_REBATE_LOG_BLOCKS || LOG_BLOCKS) });
          rebateState = settled.state;
          rebates = { observedBlock: settled.observedBlock, results: settled.results };
        } catch {
          rebates = { unavailable: true }; // never block normal governance maintenance
        }
      }
      let multichain,handoffHistory;
      try{
        const jobs=loadJobs(env.GOVERNANCE_MULTICHAIN_JOBS_FILE,manifest.chainId);
        const task=await readTasks({contracts,provider,manifest,wallets:snapshots.wallets(snapshot),cursor:multichainCursor,jobs,jobCursor:multichainJobCursor,allowRelay:env.GOVERNANCE_MULTICHAIN_RELAY==='true',maxRelayFeeWei:env.GOVERNANCE_MAX_RELAY_FEE_WEI||'1000000000000000'});
        multichainCursor=task.cursor;multichainJobCursor=task.jobCursor;
        if(task.handoffHistory.length)handoffHistory=task.handoffHistory;
        multichain=await executeTasks(task.actions,{contracts,manifest,abis,provider,signer,send,sender:transactionSender,
          allowRelay:env.GOVERNANCE_MULTICHAIN_RELAY==='true',maxRelayFeeWei:env.GOVERNANCE_MAX_RELAY_FEE_WEI||'1000000000000000'});
      }catch{multichain={unavailable:true};}
      process.stdout.write(JSON.stringify({ multichain, handoffHistory, deadlineAlerts:deadlineAlerts(snapshot), timestamp: snapshot.timestamp, mode: send ? 'send' : 'simulation', scanned: snapshot.members.length, fullMemberScan: snapshot.fullMemberScan, actions: results, rebates }) + '\n');
    } catch (error) {
      const code=/^(GOVERNANCE_|SIGNER_LOCK_)[A-Z_]+$/.test(String(error.code||''))?` (${error.code})`:'';
      process.stderr.write(`Governance cycle unavailable${code}; retrying next cycle. Credentials are not logged.\n`);
    }
    if (once || stopped) break;
    await new Promise((resolve) => { const timer = setTimeout(resolve, cadence * 1000); wake = () => { clearTimeout(timer); resolve(); }; });
  } while (!stopped);
}
if (require.main === module) main().catch(() => { process.stderr.write('Governance runner configuration invalid.\n'); process.exitCode = 1; });
module.exports = { main, runPriorityCycle, createSnapshotReader, readPreparation };

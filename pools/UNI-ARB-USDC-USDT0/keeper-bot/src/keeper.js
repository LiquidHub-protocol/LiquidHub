require('../runtime-security.cjs').assertPatchedNode();
// SPDX-License-Identifier: MIT

require('dotenv').config({ path: require('path').join(__dirname, '..', '.env') });

const {applyFromArgv,assertManifestAuthenticity}=require('./utils/public-pool-manifest');
applyFromArgv();
const { ethers } = require('ethers');
const { RPCPool } = require('./utils/rpc');
const {
  createContracts,
  syncCurrentBotModule,
  assertKeeperTopology,
  checkBountyFunding,
  checkpointRequired,
  readBountyRate,
  TREASURY_ABI,
  ERC20_ABI,
  STRATEGY_ACTION,
  STRATEGY_ACTION_LABELS,
  STRATEGY_REASON_LABELS,
} = require('./utils/contracts');
const { PersistentActionAlerts } = require('./utils/action-alerts');
const { Rebalancer } = require('./rebalancer');
const { progressiveRetryDelay } = require('./utils/liquidity-routing');

const { strictInteger } = require('./utils/strict-integer');
const CHECK_INTERVAL_MIN = strictInteger(process.env.CHECK_INTERVAL_MIN ?? '1', 'CHECK_INTERVAL_MIN', 1, 1440);
if (!Number.isFinite(CHECK_INTERVAL_MIN) || CHECK_INTERVAL_MIN <= 0) {
  throw new Error('CHECK_INTERVAL_MIN must be a finite number greater than 0');
}
const CHECK_INTERVAL_MS = CHECK_INTERVAL_MIN * 60 * 1000;
const CHECK_ONLY = process.argv.includes('--check-only');
const PRICE_CACHE_MAX_AGE_SEC = parseInt(
  process.env.KEEPER_PRICE_CACHE_MAX_AGE_SEC || process.env.BOT_PRICE_CACHE_MAX_AGE_SEC || '300',
  10
);

function needsPriceCacheRefresh(priceCache) {
  if (!priceCache.valid || BigInt(priceCache.price0) === 0n || BigInt(priceCache.price1) === 0n) return true;
  const ts = Number(priceCache.timestamp || 0);
  return !ts || (Math.floor(Date.now() / 1000) - ts) > PRICE_CACHE_MAX_AGE_SEC;
}

async function logPriceCacheBeforeDecision(rangeManager, rpcPool) {
  const priceCache = await rpcPool.executePublicRead(async (provider) => {
    return await rangeManager.connect(provider).priceCache();
  });
  if (!needsPriceCacheRefresh(priceCache)) return false;
  console.log('  priceCache stale/invalid before keeper decision — action paths refresh it atomically before use');
  return true;
}

async function readContract(rpcPool, contract, method, ...args) {
  const read = /^(treasuryAddress|usdc|balanceOf|(?:keeper|strategyCheckpoint|deposit)Bounty(?:Enabled|Amount))$/.test(method)
    ? rpcPool.executePublicRead.bind(rpcPool) : rpcPool.executeWithRetry.bind(rpcPool);
  return await read(async (provider) => {
    return await contract.connect(provider)[method](...args);
  });
}

async function normalizeRecoveredIdle(rebalancer) {
  for (let attempt = 0; attempt < 12; attempt++) {
    try {
      const normalized = await rebalancer.compoundPosition();
      if (normalized.noAction) break;
      console.log(`  -> Recovered idle assets invested: ${normalized.txHashes[0]}`);
    } catch (error) {
      if (error?.code === 'KEEPER_STATE_REFRESH_REQUIRED') throw error;
      console.warn(`  Recovered idle normalization deferred: ${error.message}`);
      break;
    }
  }
}

/**
 * Resolves the Treasury contract. Prefers TREASURY_ADDRESS from .env (lets the keeper read
 * the USDC balance and warn when underfunded); falls back to vault.treasuryAddress() on-chain.
 * Returns { treasury, treasuryAddr, usdc } or nulls if unavailable.
 */
async function resolveTreasury(rpcPool, vault) {
  try {
    const treasuryAddr = process.env.TREASURY_ADDRESS || await readContract(rpcPool, vault, 'treasuryAddress');
    const treasury = new ethers.Contract(treasuryAddr, TREASURY_ABI, rpcPool.getProvider());
    let usdc = null;
    try {
      const usdcAddr = await readContract(rpcPool, treasury, 'usdc');
      usdc = new ethers.Contract(usdcAddr, ERC20_ABI, rpcPool.getProvider());
    } catch (_) { /* older Treasury without usdc() getter — balance check skipped */ }
    return { treasury, treasuryAddr, usdc };
  } catch (e) {
    return { treasury: null, treasuryAddr: null, usdc: null };
  }
}

async function trackAction(alerts, method, ...args) {
  try {
    await alerts[method](...args);
  } catch (error) {
    console.log(`  Keeper incident state error: ${(error.message || '').slice(0, 100)}`);
  }
}

function persistedActionName(label) {
  const value = String(label || '').toLowerCase();
  if (value.includes('compound')) return 'compound';
  if (value.includes('checkpoint')) return 'checkpoint';
  if (value.includes('rebalance')) return 'rebalance';
  if (value.includes('hedge')) return 'adjustHedge';
  if (value.includes('deposit')) return 'deposit';
  if (value.includes('syncfees')) return 'deposit';
  return 'cycle';
}

function strategyLabel(labels, value, fallback) {
  return labels[Number(value)] || `${fallback}_${Number(value)}`;
}

async function readStrategyState(rpcPool, rangeManager, strategyEngine) {
  return await rpcPool.executeConsensusRead(async (provider) => {
    const rm = rangeManager.connect(provider);
    const engine = strategyEngine.connect(provider);
    const [positions, decision, checkpointDue] = await Promise.all([
      rm.getOwnerPositions(),
      engine.previewDecision(),
      engine.checkpointDue(),
    ]);
    return { positions, decision, checkpointDue };
  }, ({ positions, decision, checkpointDue }) => [
    positions.map(String).join(','),
    ...[
      'epoch', 'validUntil', 'action', 'reason', 'currentTick', 'currentTickLower', 'currentTickUpper',
      'targetTickLower', 'targetTickUpper', 'currentScoreBps', 'targetScoreBps', 'edgeBps',
      'thresholdBps', 'uncertaintyBps', 'learningInfluenceBps', 'inRange', 'dataFresh', 'decisionHash',
    ].map((field) => String(decision[field])),
    String(checkpointDue),
  ].join(':'), 'strategy state');
}

async function reconcileSignerState(rpcPool, actionAlerts) {
  const recovered = await rpcPool.reconcilePendingSignedTx();
  if (!recovered) return;

  const origin = recovered.poolName || 'unknown pool';
  const action = persistedActionName(recovered.label);
  console.log(
    `  Shared signer recovery: ${recovered.status} ${recovered.label || 'transaction'} ` +
    `from ${origin} (${recovered.txHash})`
  );
  if (origin !== rpcPool.poolName) return;
  if (recovered.status === 'confirmed') {
    await trackAction(actionAlerts, 'success', action, `Recovered transaction confirmed: ${recovered.txHash}`);
  } else if (recovered.status === 'failed') {
    await trackAction(actionAlerts, 'failure', action, `Recovered transaction failed: ${recovered.txHash}`);
  }
  // "replaced" means the nonce was mined by another transaction. The cycle now
  // rereads every decision on-chain instead of attributing an unknown tx to this action.
}

async function main() {
  const confirmCoverage = require('./utils/author-coverage').authorCoverageMonitor();
  console.log('=== Liquid Hub Keeper Bot (Exposed or Stable Pool) ===');
  console.log(`RangeManager: ${process.env.RANGEMANAGER_ADDRESS}`);
  console.log(`RangeStrategyEngine: ${process.env.RANGE_STRATEGY_ENGINE_ADDRESS}`);
  console.log(`Vault: ${process.env.VAULT_ADDRESS}`);
  console.log(`Check interval: ${CHECK_INTERVAL_MS / 60000} minutes`);
  console.log(`Mode: ${CHECK_ONLY ? 'CHECK ONLY' : 'ACTIVE'}\n`);

  // Validate required env vars (VAULT_ADDRESS kept for Treasury discovery)
  const required = [
    'RPC_URL', 'RPC_BACKUP_1', 'RPC_BACKUP_2',
    'RPC_URL_PUBLIC', 'RPC_BACKUP_1_PUBLIC', 'RPC_BACKUP_2_PUBLIC',
    'RANGEMANAGER_ADDRESS',
    'RANGE_STRATEGY_ENGINE_ADDRESS',
    'SAFE_MODULE_ADDRESS',
    'VAULT_ADDRESS',
    'TOKEN0_ADDRESS',
    'TOKEN1_ADDRESS',
  ];
  if (!CHECK_ONLY) required.push('KEEPER_PRIVATE_KEY');
  for (const key of required) {
    if (!process.env[key]) {
      console.error(`Missing required env var: ${key}`);
      process.exit(1);
    }
  }

  const rpcPool = new RPCPool();
  await rpcPool.verifyProviderChains();
  await assertManifestAuthenticity(rpcPool);
  const provider = rpcPool.getProvider();
  const contracts = createContracts(provider);
  const { rangeManager, vault, strategyEngine, pauseController } = contracts;
  let secureBotModule = await syncCurrentBotModule(rpcPool, rangeManager, contracts.secureBotModule);
  await assertKeeperTopology(rpcPool, { rangeManager, vault, strategyEngine, secureBotModule });
  console.log('Keeper topology: RangeManager/Vault/RangeStrategyEngine/SecureBotModule/tokens verified\n');

  const actionAlerts = new PersistentActionAlerts({
    poolName: process.env.POOL_NAME || 'UNI-ARB-WETH-USDC',
  });
  await actionAlerts.init();

  // Resolve Treasury + bounty info
  const { treasury, treasuryAddr, usdc } = await resolveTreasury(rpcPool, vault);
  if (treasury) {
    try {
      console.log(`Treasury: ${treasuryAddr}`);
      for(const [label,kind,prefix]of [['Rebalance',0,'keeper'],['Strategy checkpoint',1,'strategyCheckpoint'],['Deposit',2,'deposit']]){
        const rate=await readBountyRate(rpcPool,treasury,process.env.VAULT_ADDRESS,kind,prefix);
        console.log(`${label} bounty: ${rate.enabled?ethers.formatUnits(rate.amount,6)+' USDC':'disabled'}${rate.cap===null?'':'; source/day cap '+ethers.formatUnits(rate.cap,6)+' USDC'}`);
      }
      if (usdc) {
        const bal = await readContract(rpcPool, usdc, 'balanceOf', treasuryAddr);
        console.log(`Treasury USDC balance: ${ethers.formatUnits(bal, 6)} USDC\n`);
      } else {
        console.log('');
      }
    } catch (e) {
      console.log(`Treasury bounty info unavailable: ${e.message}\n`);
    }
  } else {
    console.log('Treasury info unavailable\n');
  }

  let wallet, rebalancer;
  if (!CHECK_ONLY) {
    wallet = new ethers.Wallet(process.env.KEEPER_PRIVATE_KEY, provider);
    rebalancer = new Rebalancer(rangeManager, vault, strategyEngine, wallet, rpcPool, secureBotModule);
    rebalancer.pauseControllerAddress = contracts.pauseController?.target;
    const recoveryState = actionAlerts.state.depositRefundRecovery;
    actionAlerts.state.depositRefundRecovery = recoveryState && typeof recoveryState === 'object' && !Array.isArray(recoveryState) ? recoveryState : {};
    rebalancer.depositRefundRecovery = actionAlerts.state.depositRefundRecovery;
    console.log(`Keeper wallet: ${wallet.address}\n`);
  }

  // Main loop
  while (true) {
    try {
      await reconcileSignerState(rpcPool, actionAlerts);
      try { await confirmCoverage(rpcPool, wallet, vault); }
      catch (error) { console.warn('Pool author coverage check deferred:', error.shortMessage || error.message); }
      console.log(`[${new Date().toISOString()}] Checking bot instructions...`);

      secureBotModule = await syncCurrentBotModule(rpcPool, rangeManager, secureBotModule, rebalancer);
      const progressiveStatus = Number(await readContract(
        rpcPool, secureBotModule, 'progressiveRebalanceStatus'
      ));
      if (progressiveStatus !== 0 || await readContract(rpcPool, vault, 'isRebalancing')) {
        let progressiveResult;
        if (CHECK_ONLY) {
          console.log(`  Progressive rebalance active (state ${progressiveStatus}); an active keeper must resume it.`);
        } else {
          const result = await rebalancer.resumeProgressiveRebalanceIfActive();
          progressiveResult = result;
          if (result?.deferred) console.log(`  Progressive rebalance remains active after ${result.swapsExecuted} swaps; next cycle will resume.`);
          else await trackAction(
            actionAlerts,
            'success',
            'rebalance',
            result?.recoveredToIdle
              ? `Progressive lock released to idle balances (${result?.txHashes?.length || 0} transaction(s))`
              : `Progressive rebalance resumed (${result?.txHashes?.length || 0} transaction(s))`
          );
          if (result?.recoveredToIdle) await normalizeRecoveredIdle(rebalancer);
        }
        await trackAction(actionAlerts, 'success', 'cycle', 'Progressive rebalance handled before ordinary actions');
        if (CHECK_ONLY) break;
        await new Promise(resolve => setTimeout(resolve, progressiveRetryDelay(progressiveResult, CHECK_INTERVAL_MS)));
        continue;
      }

      // An old FIFO head may be refundable while global inflows are paused or
      // strategy admission is stale. This requires no deposit bounty and must
      // run before the ordinary decision/deposit gates.
      if (!CHECK_ONLY) {
        const refund = await rebalancer.refundBlockedMatureHead();
        if (refund) {
          console.log(`  -> Blocked matured deposit refunded: ${refund.txHash}`);
          await trackAction(actionAlerts, 'success', 'deposit', 'Blocked matured head refunded to depositor');
          await new Promise(resolve => setTimeout(resolve, CHECK_INTERVAL_MS));
          continue;
        }
      }

      try {
        await logPriceCacheBeforeDecision(rangeManager, rpcPool);
      } catch (error) {
        // This is only a diagnostic: on-chain action paths refresh the cache.
        console.warn(`  priceCache diagnostic unavailable: ${error.message}`);
      }

      let strategyState = await readStrategyState(rpcPool, rangeManager, strategyEngine);
      let { positions, decision, checkpointDue } = strategyState;
      let hasPosition = positions.length > 0;
      let tokenId = hasPosition ? positions[0] : 0n;
      let strategyAction = Number(decision.action);
      let actionLabel = strategyLabel(STRATEGY_ACTION_LABELS, decision.action, 'ACTION');
      let reasonLabel = strategyLabel(STRATEGY_REASON_LABELS, decision.reason, 'REASON');

      console.log(`  Position: ${hasPosition ? '#' + tokenId.toString() : 'none'}`);
      if (hasPosition) {
        console.log(`  Strategy action: ${actionLabel}`);
        console.log(`  Strategy reason: ${reasonLabel}`);
        console.log(`  Strategy epoch: ${decision.epoch.toString()} (${decision.dataFresh ? 'fresh' : 'not executable'})`);
      }

      // Pause reads fail closed for deposit processing only. Permissionless position
      // maintenance below remains active even when the controller cannot be read.
      let inflowsPaused = !pauseController;
      if (pauseController) {
        try {
          inflowsPaused = await rpcPool.executeWithRetry(async (p) => {
            return await pauseController.connect(p).inflowsPaused();
          });
          if (inflowsPaused) {
            console.log('  PauseController: inflows paused — skip deposit processing; strategy maintenance remains enabled');
          }
        } catch (e) {
          inflowsPaused = true;
          console.log(
            `  PauseController: unavailable (${(e.message || '').slice(0, 80)}) — ` +
            'skip deposits; strategy maintenance remains enabled'
          );
        }
      } else {
        console.log('  PauseController: not configured — skip deposits; strategy maintenance remains enabled');
      }

      // The checkpoint is permissionless and computes the canonical market state on-chain.
      // A keeper supplies no price, score, range or hedge target.
      // Retiring pools can still require maintenance while their depositors exit.
      if (await checkpointRequired(checkpointDue, inflowsPaused, pauseController, rpcPool)) {
        if (CHECK_ONLY) {
          console.log('  -> Strategy checkpoint due (check-only mode, skipping transaction)');
        } else {
        try {
            await checkBountyFunding('strategy checkpoint', 'strategyCheckpoint', treasury, treasuryAddr, usdc, rpcPool);
            console.log('  -> Recording canonical strategy checkpoint...');
            const receipt = await rpcPool.executeSignedTxWithRetry(async (p) => {
              const signer = wallet.connect(p);
              const engine = strategyEngine.connect(signer);
              return {
                wallet: signer,
                request: await engine.checkpointMarketState.populateTransaction(),
              };
            }, 'checkpointMarketState');
            console.log(`  -> Strategy checkpoint recorded: ${receipt.hash}`);
            await trackAction(actionAlerts, 'success', 'checkpoint', `Checkpoint recorded: ${receipt.hash}`);
          } catch (error) {
            const stillDue = await readContract(rpcPool, strategyEngine, 'checkpointDue').catch(() => true);
            if (stillDue) {
              console.log(`  Strategy checkpoint skipped: ${(error.reason || error.message || '').slice(0, 90)}`);
              await trackAction(actionAlerts, 'failure', 'checkpoint', error.reason || error.message);
            } else {
              console.log('  Strategy checkpoint completed by another keeper');
              await trackAction(actionAlerts, 'success', 'checkpoint', 'Checkpoint completed by another keeper');
            }
          }
        }

        strategyState = await readStrategyState(rpcPool, rangeManager, strategyEngine);
        ({ positions, decision, checkpointDue } = strategyState);
        hasPosition = positions.length > 0;
        tokenId = hasPosition ? positions[0] : 0n;
        strategyAction = Number(decision.action);
        actionLabel = strategyLabel(STRATEGY_ACTION_LABELS, decision.action, 'ACTION');
        reasonLabel = strategyLabel(STRATEGY_REASON_LABELS, decision.reason, 'REASON');
        console.log(`  Strategy refreshed: action=${actionLabel}, reason=${reasonLabel}`);
      }

      // Recovery can leave a no-NFT, unlocked Vault with assets held by RangeManager.
      // Public keepers may remint it using the same guarded no-swap path as the main bot.
      if (!CHECK_ONLY && !hasPosition) {
        try {
          const remint = await rebalancer.mintIdlePositionIfNeeded();
          if (remint) {
            console.log(`  -> Idle position reminted: ${remint.txHashes[0]}`);
            await trackAction(actionAlerts, 'success', 'mint', 'Idle position reminted');
            await normalizeRecoveredIdle(rebalancer);
            strategyState = await readStrategyState(rpcPool, rangeManager, strategyEngine);
            ({ positions, decision, checkpointDue } = strategyState);
            hasPosition = positions.length > 0;
            tokenId = hasPosition ? positions[0] : 0n;
            strategyAction = Number(decision.action);
            actionLabel = strategyLabel(STRATEGY_ACTION_LABELS, decision.action, 'ACTION');
            reasonLabel = strategyLabel(STRATEGY_REASON_LABELS, decision.reason, 'REASON');
          }
        } catch (error) {
          if (error?.code === 'KEEPER_STATE_REFRESH_REQUIRED') throw error;
          console.warn(`  Idle remint deferred: ${(error.reason || error.message || '').slice(0, 90)}`);
        }
      }

      // --- Process queued user deposit (permissionless, deposit bounty) ---
      // Convert a queued deposit into LP liquidity. The contract is atomic and self-protecting:
      // it refreshes the oracle, computes shares on the oracle, bounds swaps by the oracle (anti-MEV),
      // sets the rebalance lock (a concurrent withdraw reverts E32), and pays the deposit bounty.
      // Keepers can process the first mint and later restarts through the same bounded public FIFO path.
      if (!CHECK_ONLY && !inflowsPaused) {
        try {
          const [pending, positions, isRebalancing] = await rpcPool.executeWithRetry(async (p) => {
            const v = vault.connect(p);
            const rm = rangeManager.connect(p);
            return await Promise.all([
              v.getPendingDepositsCount(),
              rm.getOwnerPositions(),
              v.isRebalancing(),
            ]);
          });
          if (pending === 0n) {
            await trackAction(actionAlerts, 'success', 'deposit', 'No queued deposit remains');
            await trackAction(
              actionAlerts,
              'success',
              'mint',
              positions.length > 0 ? 'Initial position is available' : 'No queued deposit requires an initial mint'
            );
          } else if (strategyAction === STRATEGY_ACTION.RANGE_REBALANCE) {
            await trackAction(actionAlerts, 'success', 'mint', positions.length > 0
              ? 'Initial position is available'
              : 'Community restart is authorized after the prior position');
            console.log(`  Deposit deferred: ${actionLabel} is eligible (${reasonLabel})`);
          } else if (!isRebalancing) {
            await trackAction(
              actionAlerts,
              'success',
              'mint',
              positions.length > 0 ? 'Initial position is available' : 'Community position restart is authorized'
            );
            await checkBountyFunding('deposit', 'deposit', treasury, treasuryAddr, usdc, rpcPool);
            console.log(`  -> ${pending.toString()} deposit(s) pending, processing one on-chain...`);
            const result = await rebalancer.processDeposit();
            if (result.refunded) {
              console.log(`  -> Persistently blocked deposit refunded: ${result.txHash}`);
              await trackAction(actionAlerts, 'success', 'deposit', 'Stale head refunded to its depositor');
            } else if (result.success) {
              console.log(`  -> Deposit processed (${result.txHashes.length} tx)`);
              await trackAction(actionAlerts, 'success', 'deposit', `Deposit processed: ${result.txHashes[0]}`);
            } else if (!result.deferred) {
              await trackAction(actionAlerts, 'failure', 'deposit', result.error);
            }
          }
        } catch (e) {
          console.log(`  Deposit: skipped (${(e.reason || e.message || '').slice(0, 80)})`);
          await trackAction(actionAlerts, 'failure', 'deposit', e.reason || e.message);
        }
      }

      // Public keepers execute only the action authorized by the canonical on-chain enum.
      // Deployment is separate; operational mints and FIFO processing are public.
      if (strategyAction !== STRATEGY_ACTION.RANGE_REBALANCE) {
        console.log('  -> No rebalance needed\n');
        await trackAction(actionAlerts, 'success', 'rebalance', 'Rebalance completed elsewhere or no longer required');
      } else if (CHECK_ONLY) {
        console.log('  -> Rebalance needed (check-only mode, skipping)\n');
      } else {
        await checkBountyFunding('rebalance', 'keeper', treasury, treasuryAddr, usdc, rpcPool);
        console.log('  -> Executing REBALANCE...');
        const result = await rebalancer.executeRebalance(tokenId, decision.decisionHash);
        if (result.noAction) {
          console.log('  -> Rebalance completed elsewhere or no longer required\n');
          await trackAction(actionAlerts, 'success', 'rebalance', 'Rebalance no longer required after simulation');
        } else if (result.success) {
          console.log(`  -> Success (${result.txHashes.length} txs)\n`);
          await trackAction(actionAlerts, 'success', 'rebalance', `Rebalance executed: ${result.txHashes[0]}`);
        } else if (result.deferred) {
          console.log(`  -> Deferred: ${result.error}\n`);
        } else {
          console.error(`  -> Failed: ${result.error}\n`);
          await trackAction(actionAlerts, 'failure', 'rebalance', result.error);
        }
      }

      if (!CHECK_ONLY && hasPosition && [STRATEGY_ACTION.NO_ACTION, STRATEGY_ACTION.CHECKPOINT_ONLY].includes(strategyAction)) {
        try {
          const result = await rebalancer.compoundPosition();
          if (!result.noAction) console.log(`  -> Fees reinvested in the current NFT: ${result.txHashes[0]}`);
          await trackAction(actionAlerts, 'success', 'compound', result.noAction ? 'No material amount to compound' : `Compound: ${result.txHashes[0]}`);
        } catch (error) {
          console.log(`  Compound deferred: ${(error.reason || error.message || '').slice(0, 100)}`);
          await trackAction(actionAlerts, 'failure', 'compound', error.reason || error.message);
        }
      }

      await trackAction(actionAlerts, 'success', 'cycle', 'Keeper cycle completed');
    } catch (error) {
      console.error(`Error: ${error.message}\n`);
      await trackAction(actionAlerts, 'failure', 'cycle', error.message);
    }

    if (CHECK_ONLY) break;
    await new Promise(resolve => setTimeout(resolve, CHECK_INTERVAL_MS));
  }
}

main().catch(error => {
  console.error('Fatal error:', error);
  process.exit(1);
});

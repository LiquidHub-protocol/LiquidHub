// SPDX-License-Identifier: MIT

const { ethers } = require('ethers');
const {manifestAbi}=require('./public-pool-manifest');

// RangeManager ABI (only functions needed by keeper)
const RANGEMANAGER_ABI = [
  "error SwapChunkAboveCap()",
  "function rebalance(bytes32 expectedDecisionHash, uint256[] calldata swapAmountsIn, uint256[] calldata minAmountsOut, address tokenIn, address tokenOut) external",
  "function getOptimalSwapParams() external view returns (tuple(bool swapNeeded, bool zeroForOne, uint256 amountIn, uint256 currentBalance0, uint256 currentBalance1, uint256 targetRatio0Bps, int24 tickLower, int24 tickUpper))",
  "function getPositionDetails(uint256 tokenId) external view returns (bool inRange, int24 tickLower, int24 tickUpper, uint128 liquidity, int24 currentTick)",
  "function priceCache() external view returns (uint128 price0, uint128 price1, uint160 poolSqrtPriceX96, int24 poolTick, uint64 timestamp, bool valid)",
  "function refreshPriceCache() external",
  "function isSystemOperational() external view returns (bool)",
  "function config() external view returns (uint24 fee, uint8 token0Decimals, uint8 token1Decimals, uint16 toleranceBps, uint24 maxSlippageBps, uint64 lastRebalanceTime, bool oraclesConfigured, uint32 maxPositions)",
  "function initMultiSwapTvl() external view returns (uint256)",
  "function vault() external view returns (address)",
  "function token0() external view returns (address)",
  "function token1() external view returns (address)",
  "function pool() external view returns (address)",
  "function positionManager() external view returns (address)",
  "function strategyEngine() external view returns (address)",
  "function protocolBotAddress() external view returns (address)",
  // getOwnerPositions also identifies the public first-mint/restart path
  "function getOwnerPositions() external view returns (uint256[] memory)",
  "function getCurrentBalances() external view returns (uint256 balance0,uint256 balance1)"
];

const RANGE_STRATEGY_ENGINE_ABI = [
  "function rangeManager() external view returns (address)",
  "function pool() external view returns (address)",
  "function hedgeManager() external view returns (address)",
  "function profile() external view returns (uint8)",
  "function decisionMode() external view returns (uint8)",
  "function strategyVersion() external pure returns (uint16)",
  "function checkpointDue() external view returns (bool)",
  "function checkpointMarketState() external returns ((uint64 epoch,uint64 validUntil,uint8 action,uint8 reason,int24 currentTick,int24 currentTickLower,int24 currentTickUpper,int24 targetTickLower,int24 targetTickUpper,int32 currentScoreBps,int32 targetScoreBps,uint32 edgeBps,uint32 thresholdBps,uint32 uncertaintyBps,uint16 learningInfluenceBps,bool inRange,bool dataFresh,bytes32 decisionHash) decision)",
  "function previewDecision() external view returns ((uint64 epoch,uint64 validUntil,uint8 action,uint8 reason,int24 currentTick,int24 currentTickLower,int24 currentTickUpper,int24 targetTickLower,int24 targetTickUpper,int32 currentScoreBps,int32 targetScoreBps,uint32 edgeBps,uint32 thresholdBps,uint32 uncertaintyBps,uint16 learningInfluenceBps,bool inRange,bool dataFresh,bytes32 decisionHash) decision)",
  "function validateDecision(bytes32 expectedHash) external view returns ((uint64 epoch,uint64 validUntil,uint8 action,uint8 reason,int24 currentTick,int24 currentTickLower,int24 currentTickUpper,int24 targetTickLower,int24 targetTickUpper,int32 currentScoreBps,int32 targetScoreBps,uint32 edgeBps,uint32 thresholdBps,uint32 uncertaintyBps,uint16 learningInfluenceBps,bool inRange,bool dataFresh,bytes32 decisionHash) decision)",
  "function currentTelemetry() external view returns ((uint64 epoch,uint64 checkpointTimestamp,int24 spotTick,int24 tacticalTwapTick,int24 strategicTwapTick,int24 analyticalAnchorTick,uint24 fastVolatilityTicks,uint24 slowVolatilityTicks,uint24 upsideSemivarianceTicks,uint24 downsideSemivarianceTicks,uint16 observedFeeRateBps,uint16 forecastFeeRateBps,uint16 uncertaintyBps,uint8 candidateCount,uint8 admissibleCandidateCount,int32 expectedFeesBps,int32 transitionCostBps,int32 riskPenaltyBps,bool learningUpdated,bool learningFrozen,bytes32 decisionHash) telemetry)",
];

const STRATEGY_ACTION = Object.freeze({
  NO_ACTION: 0,
  CHECKPOINT_ONLY: 1,
  RANGE_REBALANCE: 2,
  HEDGE_ONLY: 3,
  RANGE_AND_HEDGE: 4,
  HF_REPAIR: 5,
});

const STRATEGY_ACTION_LABELS = Object.freeze([
  'NO_ACTION', 'CHECKPOINT_ONLY', 'RANGE_REBALANCE', 'HEDGE_ONLY', 'RANGE_AND_HEDGE', 'HF_REPAIR',
]);

const STRATEGY_REASON_LABELS = Object.freeze([
  'NONE', 'INITIAL_MINT_REQUIRED', 'CHECKPOINT_DUE', 'DATA_STALE', 'ORACLE_GUARD',
  'IN_RANGE_EDGE_LOW', 'OUT_OF_RANGE_EVALUATING', 'EDGE_SUFFICIENT', 'OUT_OF_RANGE_PERSISTENT',
  'OUT_OF_RANGE_DEEP', 'COOLDOWN_ACTIVE', 'HEDGE_DRIFT', 'HEALTH_FACTOR_CRITICAL', 'AAVE_CONSTRAINT',
  'NO_ADMISSIBLE_CANDIDATE', 'DECISION_ALREADY_EXECUTED', 'HEDGE_CONFIRMING',
  'HEDGE_COALESCING',
]);

// MultiUserVault ABI (only functions needed by keeper)
const VAULT_ABI = [
  "function treasuryAddress() external view returns (address)",
  "function rangeManager() external view returns (address)",
  "function token0() external view returns (address)",
  "function token1() external view returns (address)",
  "function hedgeManager() external view returns (address)",
  // --- depot permissionless ---
  // processDepositPermissionless traite 1 depot de la file (atomique) : shares (oracle) -> swaps
  // bornes oracle -> addLiquidity -> deposit bounty. Verrou anti-withdraw concurrent. REVERT si file
  // vide / installation non scellee / cache prix perime / minOut < plancher oracle. Après le
  // premier mint, un keeper peut recréer une position DN disparue à la suite d'un retrait intégral.
  // Le hedge DN est ouvert ATOMIQUEMENT on-chain dans processDepositPermissionless (DnDepositLib) +
  "function getPendingDepositsCount() external view returns (uint256)",
  "function initialPositionEstablished() external view returns (bool)",
  "function getNextDepositValueUSD() external view returns (uint256)",
  "function processDepositPermissionless(uint256[] swapAmountsIn, uint256[] minAmountsOut, address tokenIn, address tokenOut) external",
  // AUDIT H-01 : plan de swap du PROCHAIN dépôt (état post-transfert + post-hedge), à utiliser pour le dépôt
  // (PAS getOptimalSwapParams du RangeManager, qui reflète l état rebalance/post-burn).
  "function getDepositSwapParams() external view returns (bool zeroForOne, uint256 amountIn)",
  "function syncFeesForDeposits() external",
  "function isRebalancing() external view returns (bool)",
  "function getRebalanceLockStatus() external view returns (bool locked,uint64 startedAt)"
];

// Treasury ABI (for bounty info + USDC balance check)
const TREASURY_ABI = [
  "function keeperBountyEnabled() external view returns (bool)",
  "function keeperBountyAmount() external view returns (uint256)",
  "function strategyCheckpointBountyEnabled() external view returns (bool)",
  "function strategyCheckpointBountyAmount() external view returns (uint256)",
  "function hedgeBountyEnabled() external view returns (bool)",
  "function hedgeBountyAmount() external view returns (uint256)",
  "function depositBountyEnabled() external view returns (bool)",
  "function depositBountyAmount() external view returns (uint256)",
  "function sourceBounty(address source,uint8 kind) view returns(uint256 amount,uint256 cap)",
  "function sourceBountyReserve(address source) view returns(uint256)",
  "function usdc() external view returns (address)"
];

// Minimal ERC20 ABI (to read the Treasury USDC balance — lets the keeper warn the operator
// when the Treasury is underfunded and a bounty would be skipped).
const ERC20_ABI = [
  "function balanceOf(address account) external view returns (uint256)"
];

const PAUSE_CONTROLLER_ABI = [
  "function lifecycle() external view returns (uint8)",
  "function inflowsPaused() external view returns (bool)",
  "function withdrawalsPaused() external view returns (bool)"
];

const SECURE_BOT_MODULE_ABI = [
  "function refreshProgressiveRebalance(bytes32 expectedDecisionHash) external",
  "function progressiveDecisionHash() external view returns (bytes32)",
  "function progressivePlanEpoch() external view returns (uint64)",
  "function progressiveCycleBudgetUsdE8() external view returns (uint256)",
  "function compound() external returns (uint256 investedUsdE8)",
  "error SwapChunkAboveCap()",
  "function rangeManager() external view returns (address)",
  "function strategyEngine() external view returns (address)",
  "function vault() external view returns (address)",
  "function hedgeManager() external view returns (address)",
  "function progressiveRebalanceStatus() external view returns (uint8)",
  "function progressiveSwapBudgetUsdE8() external view returns (uint256)",
  "function progressiveReverseBudgetUsdE8() external view returns (uint256)",
  "function progressiveInitialZeroForOne() external view returns (bool)",
  "function beginProgressiveRebalance(bytes32 expectedDecisionHash) external",
  "function continueProgressiveRebalance(uint256 amountIn, uint256 minAmountOut) external",
  "function continueProgressiveRebalanceWithRoute(uint256 amountIn, uint256 minAmountOut, uint8 route, bytes data) external",
  "function finalizeProgressiveRebalance(uint256 amountIn, uint256 minAmountOut) external",
  "function recoverProgressiveToIdle() external",
  "function mintIdlePosition() external",
  "function getProgressiveSwapParams() external view returns (tuple(bool swapNeeded, bool zeroForOne, uint256 amountIn, uint256 currentBalance0, uint256 currentBalance1, uint256 targetRatio0Bps, int24 tickLower, int24 tickUpper))"
];

// AaveHedgeManager ABI (DN pool: monitor + permissionless hedge adjustment)
// totalCollateralBase / totalDebtBase / availableBorrowsBase: USD with 8 decimals
// (Chainlink base-currency convention)
// healthFactor: 1e18 fixed-point
// adjustHedge() is permissionless. DN refactor: it pilots on the NET EFFECTIVE SHORT
// (effectiveShort = debt - free WETH on HedgeManager - free WETH on RangeManager) vs the target
// (hedgeTargetBps × token0InLP, default 100% = strict DN). It corrects both directions without caller sizing:
// flash-repay for over-hedge; borrow, oracle-bounded token0 sale and token1 collateral supply for under-hedge.
// The keeper staticCall skips any action whose cooldown, drift threshold or safety checks are not satisfied.
const AAVE_HEDGE_ABI = [
  "function vault() external view returns (address)",
  "function rangeManager() external view returns (address)",
  "function pool() external view returns (address)",
  "function getHedgeData() external view returns (uint256 totalCollateralBase, uint256 totalDebtBase, uint256 healthFactor, uint256 availableBorrowsBase)",
  "function adjustHedge() external",
  "function repairHealthFactor() external",
  "function adjustHedgeBps() external view returns (uint16)",
  "function criticalHedgeBps() external view returns (uint16)",
  "function hfRepairTriggerBps() external view returns (uint16)", // urgent HF repair threshold
  "function hedgeTargetBps() external view returns (uint16)",   // hedge target in bps (10000 = 100%)
  // On-chain cooldown between normal permissionless adjustHedge() calls. Urgent HF repair bypasses it.
  "function hedgeAdjustCooldown() external view returns (uint32)",
  "function lastHedgeAdjustAt() external view returns (uint64)"
];

function createContracts(provider) {
  const rangeManager = new ethers.Contract(
    process.env.RANGEMANAGER_ADDRESS,
    manifestAbi('rangeManager',RANGEMANAGER_ABI),
    provider
  );
  const vault = new ethers.Contract(
    process.env.VAULT_ADDRESS,
    manifestAbi('vault',VAULT_ABI),
    provider
  );
  const strategyEngine = new ethers.Contract(
    process.env.RANGE_STRATEGY_ENGINE_ADDRESS,
    manifestAbi('engine',RANGE_STRATEGY_ENGINE_ABI),
    provider
  );
  const secureBotModule = new ethers.Contract(
    process.env.SAFE_MODULE_ADDRESS,
    manifestAbi('module',SECURE_BOT_MODULE_ABI),
    provider
  );
  // hedgeManager is optional — only attached when AAVE_HEDGE_MANAGER_ADDRESS is configured.
  let hedgeManager = null;
  if (process.env.AAVE_HEDGE_MANAGER_ADDRESS) {
    hedgeManager = new ethers.Contract(
      process.env.AAVE_HEDGE_MANAGER_ADDRESS,
      manifestAbi('hedge',AAVE_HEDGE_ABI),
      provider
    );
  }
  let pauseController = null;
  if (process.env.PAUSE_CONTROLLER_ADDRESS) {
    pauseController = new ethers.Contract(
      process.env.PAUSE_CONTROLLER_ADDRESS,
      manifestAbi('pause',PAUSE_CONTROLLER_ABI),
      provider
    );
  }
  return { rangeManager, vault, strategyEngine, secureBotModule, hedgeManager, pauseController };
}

function sameAddress(actual, expected) {
  return ethers.getAddress(actual) === ethers.getAddress(expected);
}

async function syncCurrentBotModule(rpcPool, rangeManager, currentModule, rebalancer = null) {
  // Governance rotates this link atomically with the executor grant. Follow it before
  // inspecting progressive state: a retired module can retain state 2 indefinitely.
  const address = ethers.getAddress(await rpcPool.executeConsensusRead(async (provider) => {
    const discovered = ethers.getAddress(await rangeManager.connect(provider).protocolBotAddress());
    if (discovered === ethers.ZeroAddress || await provider.getCode(discovered) === '0x') {
      throw new Error('RangeManager has no active bot module');
    }
    const module = currentModule.attach(discovered).connect(provider);
    if (!sameAddress(await module.rangeManager(), rangeManager.target)) {
      throw new Error('Active bot module does not point back to RangeManager');
    }
    return discovered;
  }, (value) => String(value).toLowerCase(), 'active bot module'));
  if (address === ethers.ZeroAddress) throw new Error('RangeManager has no active bot module');
  const module = sameAddress(await currentModule.getAddress(), address)
    ? currentModule
    : currentModule.attach(address);
  if (rebalancer) rebalancer.secureBotModule = module;
  return module;
}

async function assertKeeperTopology(rpcPool, { rangeManager, vault, strategyEngine, secureBotModule, hedgeManager }) {
  if (String(process.env.STRATEGY_PROFILE || '').trim().toUpperCase() !== 'DELTA_NEUTRAL') {
    throw new Error('Keeper topology: STRATEGY_PROFILE must be DELTA_NEUTRAL for a DN keeper');
  }
  const expected = {
    rangeManager: process.env.RANGEMANAGER_ADDRESS,
    vault: process.env.VAULT_ADDRESS,
    hedgeManager: process.env.AAVE_HEDGE_MANAGER_ADDRESS,
    strategyEngine: process.env.RANGE_STRATEGY_ENGINE_ADDRESS,
    secureBotModule: await secureBotModule.getAddress(),
    token0: process.env.TOKEN0_ADDRESS,
    token1: process.env.TOKEN1_ADDRESS,
  };

  const topology = await rpcPool.executeConsensusRead(async (provider) => {
    const rm = rangeManager.connect(provider);
    const v = vault.connect(provider);
    const hm = hedgeManager.connect(provider);
    const engine = strategyEngine.connect(provider);
    const module = secureBotModule.connect(provider);
    const [
      rmCode,
      vaultCode,
      hmCode,
      engineCode,
      moduleCode,
      rmVault,
      rmToken0,
      rmToken1,
      rmEngine,
      vaultRm,
      vaultToken0,
      vaultToken1,
      vaultHm,
      hmVault,
      hmRm,
      engineRm,
      engineHm,
      enginePool,
      rmPool,
      engineProfile,
      engineMode,
      engineVersion,
      moduleRm,
      moduleVault,
      moduleEngine,
      moduleHedge,
    ] = await Promise.all([
      provider.getCode(expected.rangeManager),
      provider.getCode(expected.vault),
      provider.getCode(expected.hedgeManager),
      provider.getCode(expected.strategyEngine),
      provider.getCode(expected.secureBotModule),
      rm.vault(),
      rm.token0(),
      rm.token1(),
      rm.strategyEngine(),
      v.rangeManager(),
      v.token0(),
      v.token1(),
      v.hedgeManager(),
      hm.vault(),
      hm.rangeManager(),
      engine.rangeManager(),
      engine.hedgeManager(),
      engine.pool(),
      rm.pool(),
      engine.profile(),
      engine.decisionMode(),
      engine.strategyVersion(),
      module.rangeManager(),
      module.vault(),
      module.strategyEngine(),
      module.hedgeManager(),
    ]);
    return {
      rmCode, vaultCode, hmCode, engineCode, moduleCode, rmVault, rmToken0, rmToken1, rmEngine, vaultRm, vaultToken0,
      vaultToken1, vaultHm, hmVault, hmRm, engineRm, engineHm, enginePool, rmPool, engineProfile,
      engineMode, engineVersion, moduleRm, moduleVault, moduleEngine, moduleHedge,
    };
  }, (value) => JSON.stringify(value, (_key, item) => typeof item === 'bigint' ? item.toString() : item),
  'keeper topology');

  if (topology.rmCode === '0x') throw new Error('Keeper topology: RangeManager has no runtime code');
  if (topology.vaultCode === '0x') throw new Error('Keeper topology: Vault has no runtime code');
  if (topology.hmCode === '0x') throw new Error('Keeper topology: AaveHedgeManager has no runtime code');
  if (topology.engineCode === '0x') throw new Error('Keeper topology: RangeStrategyEngine has no runtime code');
  if (topology.moduleCode === '0x') throw new Error('Keeper topology: SecureBotModule has no runtime code');
  if (!sameAddress(topology.rmVault, expected.vault)) throw new Error('Keeper topology: RangeManager.vault mismatch');
  if (!sameAddress(topology.vaultRm, expected.rangeManager)) throw new Error('Keeper topology: Vault.rangeManager mismatch');
  if (!sameAddress(topology.vaultHm, expected.hedgeManager)) throw new Error('Keeper topology: Vault.hedgeManager mismatch');
  if (!sameAddress(topology.hmVault, expected.vault)) throw new Error('Keeper topology: AaveHedgeManager.vault mismatch');
  if (!sameAddress(topology.hmRm, expected.rangeManager)) throw new Error('Keeper topology: AaveHedgeManager.rangeManager mismatch');
  if (!sameAddress(topology.rmEngine, expected.strategyEngine)) throw new Error('Keeper topology: RangeManager.strategyEngine mismatch');
  if (!sameAddress(topology.engineRm, expected.rangeManager)) throw new Error('Keeper topology: engine.rangeManager mismatch');
  if (!sameAddress(topology.engineHm, expected.hedgeManager)) throw new Error('Keeper topology: engine.hedgeManager mismatch');
  if (!sameAddress(topology.enginePool, topology.rmPool)) throw new Error('Keeper topology: engine.pool mismatch');
  if (!sameAddress(topology.moduleRm, expected.rangeManager)) throw new Error('Keeper topology: module.rangeManager mismatch');
  if (!sameAddress(topology.moduleVault, expected.vault)) throw new Error('Keeper topology: module.vault mismatch');
  if (!sameAddress(topology.moduleEngine, expected.strategyEngine)) throw new Error('Keeper topology: module.strategyEngine mismatch');
  if (!sameAddress(topology.moduleHedge, expected.hedgeManager)) throw new Error('Keeper topology: module.hedgeManager mismatch');
  if (Number(topology.engineProfile) !== 1) throw new Error('Keeper topology: DN keeper requires DELTA_NEUTRAL profile');
  if (![0, 1].includes(Number(topology.engineMode))) {
    throw new Error('Keeper topology: RangeStrategyEngine must use ANALYTIC_ONLY or HYBRID mode');
  }
  if (Number(topology.engineVersion) !== 3) {
    throw new Error('Keeper topology: DELTA_NEUTRAL requires RangeStrategyEngine version 3');
  }
  if (!sameAddress(topology.rmToken0, expected.token0) || !sameAddress(topology.vaultToken0, expected.token0)) {
    throw new Error('Keeper topology: token0 mismatch');
  }
  if (!sameAddress(topology.rmToken1, expected.token1) || !sameAddress(topology.vaultToken1, expected.token1)) {
    throw new Error('Keeper topology: token1 mismatch');
  }
}

/**
 * Optional remuneration must never gate a financially valid maintenance action.
 * Returns false for a known funding shortage, null for an unavailable read,
 * and true otherwise. Callers log this information and still run maintenance.
 */
async function readBountyRate(rpcPool,treasury,source,kind,prefix){
  return rpcPool.executePublicRead(async provider=>{
    const c=treasury.connect(provider);
    try{const [amount,cap]=await c.sourceBounty(source,kind);return{enabled:amount>0n,amount,cap,sourceSpecific:true};}
    catch{const enabled=await c[`${prefix}BountyEnabled`](),amount=await c[`${prefix}BountyAmount`]();return{enabled,amount,cap:null,sourceSpecific:false};}
  });
}

async function checkpointRequired(due, inflowsPaused, controller, rpcPool) {
  if (!due || !inflowsPaused || !controller) return Boolean(due);
  try {
    const lifecycle = await rpcPool.executePublicRead(provider => controller.connect(provider).lifecycle());
    return Number(lifecycle) !== 2;
  } catch {
    // Keep maintenance available during retirement when the status cannot be read.
    return true;
  }
}

async function checkBountyFunding(label, prefix, treasury, treasuryAddr, usdc, rpcPool) {
  if (!treasury || !treasuryAddr || !usdc) return true;
  try {
    return await rpcPool.executePublicRead(async (provider) => {
      const contract = treasury.connect(provider);
      const kind={keeper:0,strategyCheckpoint:1,deposit:2,hedge:3}[prefix];
      let amount,reserve;try{[amount]=await contract.sourceBounty(process.env.VAULT_ADDRESS,kind);reserve=await contract.sourceBountyReserve(process.env.VAULT_ADDRESS);}catch{if(!await contract[`${prefix}BountyEnabled`]())return true;amount=await contract[`${prefix}BountyAmount`]();}
      const balance = await usdc.connect(provider).balanceOf(treasuryAddr);
      const available=reserve===undefined?balance:(balance<reserve?balance:reserve);
      if (available < amount) {
        console.log(`  Treasury insufficiently funded for ${label} bounty (` +
          `${ethers.formatUnits(available, 6)} < ${ethers.formatUnits(amount, 6)} USDC) — action will execute without a bounty`);
        return false;
      }
      return true;
    });
  } catch (_) {
    console.warn(`  ${label} bounty information unavailable — remuneration unknown; maintenance continues`);
    return null;
  }
}

module.exports = {
  checkpointRequired,
  readBountyRate,
  checkBountyFunding,
  RANGEMANAGER_ABI,
  RANGE_STRATEGY_ENGINE_ABI,
  STRATEGY_ACTION,
  STRATEGY_ACTION_LABELS,
  STRATEGY_REASON_LABELS,
  VAULT_ABI,
  TREASURY_ABI,
  ERC20_ABI,
  AAVE_HEDGE_ABI,
  PAUSE_CONTROLLER_ABI,
  SECURE_BOT_MODULE_ABI,
  createContracts,
  syncCurrentBotModule,
  assertKeeperTopology,
};

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import "./VaultAccountingLib.sol";
import "./ProtocolAccountingLib.sol";
import "./AutonomousErrors.sol";
import "./interfaces/ILiquidityRoutes.sol";
import "./AutonomousPoolLib.sol";
import "./ProtocolSafetyLib.sol";

import "./RangeOperations.sol";
import "./interfaces/IRangeStrategyEngine.sol";
import "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import "openzeppelin-contracts/contracts/utils/math/Math.sol";

interface ISafe {
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, uint8 operation)
        external
        returns (bool success);
}

interface IERC20Sweep {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IRangeManagerBotState {
    function addLiquidityToPosition() external;
    function protocolBotAddress() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function priceCache() external view returns (RangeOperations.PriceCache memory);
    function getOwnerPositions() external view returns (uint256[] memory);
    function getCurrentBalances() external view returns (uint256 balance0, uint256 balance1);
    function getOptimalSwapParams() external view returns (RangeOperations.OptimalSwapParams memory);
    function initMultiSwapTvl() external view returns (uint256);
    function positionManager() external view returns (INonfungiblePositionManager);
    function refreshPriceCache() external;
    function executeSwap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut)
        external
        returns (uint256 amountOut);

    function config() external view returns (RangeOperations.RangeConfig memory);
}

interface IProgressiveRangeManager {
    function progressiveRebalance(
        uint8 step,
        bytes32 expectedDecisionHash,
        int24 tickLower,
        int24 tickUpper,
        uint256 amountIn,
        uint256 minAmountOut,
        address keeper
    ) external returns (int24 lower, int24 upper);

    function mintInitialPosition() external returns (uint256 tokenId, uint128 liquidity);
}

interface IProgressiveVault {
    function syncFeesForDeposits() external;
    function startRebalance() external;
    function endRebalance() external;
    function isRebalancing() external view returns (bool);
    function getRebalanceLockStatus() external view returns (bool locked, uint64 startedAt);
    function minDepositUSD() external view returns (uint256);
    function initialPositionEstablished() external view returns (bool);
}

interface IProgressiveStrategy {
    function checkpointDue() external view returns (bool);
    function checkpointMarketState() external;
}

contract SecureBotModule {
    function getOracleLpValueUsd() external view returns (uint256 valueUsd) {
        return ProtocolAccountingLib.getOracleLpValueUsd(rangeManager);
    }

    function isWithdrawValueSufficient(uint256 amount0, uint256 amount1, uint256 minValueUsd)
        external
        view
        returns (bool)
    {
        return ProtocolAccountingLib.isWithdrawValueSufficient(rangeManager, amount0, amount1, minValueUsd);
    }
    error ProgressiveDecisionMismatch();
    error ProgressivePlanExpired();
    error ProgressivePlanStale();

    address public immutable safe;
    /// @notice Operational signer committed at installation, retained for deployment verification.
    address public immutable initialBotAddress;
    address public immutable rangeManager;
    address public immutable strategyEngine;
    address public immutable vault;
    address public immutable pauseController;
    address public immutable treasury;
    address public immutable owner;

    function pendingOwner() external pure returns (address) {
        return address(0);
    }

    // Sécurité renforcée
    mapping(bytes4 => bool) private _allowedFunctions;
    uint256 public dailyLimit;
    uint256 public dailySpent;
    uint256 public lastResetDay;
    ProtocolSafetyLib.PauseState private _pauseState;
    bool public constant directExecution = true;

    // 0 idle, 1 starting, 2 active, 3 executing. The transient states also block callback reentrancy.
    uint8 public progressiveRebalanceStatus;
    uint256 private constant PROGRESSIVE_IDLE_RECOVERY_DELAY = 3600;
    uint64 public progressiveLastProgressAt;
    address public botAddress;
    address public pendingBotAddress;

    event BotSignerNominated(address indexed previousSigner, address indexed candidate);
    event BotSignerAccepted(address indexed signer);
    error InvalidBotSigner();
    int24 public progressiveTickLower;
    int24 public progressiveTickUpper;
    bytes32 public progressiveDecisionHash;
    uint64 public progressivePlanEpoch;
    uint64 private progressivePlanValidUntil;
    // All retargets share this remaining turnover cap; only Safe recovery can renew it.
    uint256 public progressiveCycleBudgetUsdE8;
    uint256 public progressiveSwapBudgetUsdE8;
    uint256 public progressiveReverseBudgetUsdE8;
    bool public progressiveInitialZeroForOne;

    // endRebalance() est exempte de la limite quotidienne: ce deverrouillage ne deplace aucun fonds.
    // Mints, depots et rebalances utilisent leurs entrees atomiques; l'ancien automate module
    // start/burn/swap/mint n'est plus expose.
    bytes4 private constant END_REBALANCE_SELECTOR = 0x0040718e; // endRebalance()
    bytes4 private constant REFRESH_PRICE_SELECTOR = 0x0be1c372; // refreshPriceCache()
    bytes4 private constant CHECKPOINT_SELECTOR = bytes4(keccak256("checkpointMarketState()"));
    bytes4 private constant REBALANCE_SELECTOR =
        bytes4(keccak256("rebalance(bytes32,uint256[],uint256[],address,address)"));

    // Events
    event FunctionExecuted(bytes4 indexed selector, uint256 dailyCount);
    event FunctionAllowed(bytes4 indexed selector, bool allowed);
    event DailyLimitUpdated(uint256 newLimit);
    event Paused(bool paused);
    event DirectExecutionUpdated(bool enabled);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event ModuleSweep(address indexed token, uint256 amount);
    event ProgressiveRebalanceStarted(bytes32 indexed decisionHash, int24 tickLower, int24 tickUpper, address keeper);
    event ProgressiveRebalanceRefreshed(bytes32 indexed decisionHash, int24 tickLower, int24 tickUpper, address keeper);
    event ProgressiveRebalanceChunk(uint256 amountIn, uint256 amountOut, address keeper);
    event ProgressiveRebalanceFinalized(bytes32 indexed decisionHash, address keeper);
    event ProgressiveRebalanceCancelled(bytes32 indexed decisionHash, address safe);

    constructor(
        address _safe,
        address _botAddress,
        address _rangeManager,
        address _strategyEngine,
        address _vault,
        address _pauseController,
        address _treasury,
        uint256 _dailyLimit
    ) {
        require(
            _safe != address(0) && _botAddress != address(0) && _rangeManager != address(0)
                && _strategyEngine != address(0) && _strategyEngine.code.length > 0 && _vault != address(0)
                && _pauseController != address(0) && _treasury != address(0),
            AutonomousCheck(0xa8e86b08)
        );
        require(_dailyLimit > 0 && _dailyLimit <= 1000, AutonomousCheck(0x30786559));
        safe = _safe;
        initialBotAddress = _botAddress;
        botAddress = _botAddress;
        rangeManager = _rangeManager;
        strategyEngine = _strategyEngine;
        vault = _vault;
        pauseController = _pauseController;
        treasury = _treasury;
        owner = _safe; // La Safe est owner
        dailyLimit = _dailyLimit;

        // Autoriser les fonctions essentielles au deploiement
        // Fonctions RangeManager
        // configurePriceFeeds (0x6509c2dd) RETIRÉ (audit V1) : repointage des oracles = gouvernance uniquement

        // Le bot rafraîchit le cache
        // via refreshPriceCache() ci-dessous, qui ne change aucune adresse.
        _allowedFunctions[0x0be1c372] = true; // refreshPriceCache()
        _allowedFunctions[CHECKPOINT_SELECTOR] = true;
        _allowedFunctions[REBALANCE_SELECTOR] = true;
        // Les setters de strategie/risk du moteur et du RangeManager restent reserves a la gouvernance.

        // Fonctions MultiUserVault
        // processPendingDeposits (0x99dd7ead) RETIRÉ (audit V1) : fonction batch supprimée du Vault.
        // processSingleDeposit (0xac1df9bd) RETIRÉ de la whitelist : le bot traite désormais aussi le
        // mint initial standard via processDepositPermissionless(), en une transaction atomique bot-only.
        _allowedFunctions[0x76919a59] = true; // processDepositPermissionless(uint256[],uint256[],address,address)
        _allowedFunctions[0x0040718e] = true; // endRebalance()

        _allowedFunctions[bytes4(keccak256("convertSourceFeeChunk(address,address,uint256)"))] = true;
        _allowedFunctions[bytes4(keccak256("convertSourceFeesToUSDC(address,address)"))] = true;
        _allowedFunctions[bytes4(keccak256("convertFeesToUSDC(address)"))] = true;
        _allowedFunctions[bytes4(keccak256("wrapNativeFees()"))] = true;
    }

    receive() external payable {}

    event LiquidityCompounded(uint256 indexed tokenId, uint256 amount0, uint256 amount1, address indexed keeper);
    event ProgressiveIdleRecovery(bool reminted, address indexed caller);

    /// @notice Collect fees and reinvest free balances into the current NFT. No caller-selected swap or range.
    /// @dev Public maintenance uses the module's existing executor grant from initial installation.
    function compound() external returns (uint256 investedUsdE8) {
        AutonomousPoolLib.requireOperating(pauseController);
        _requireCurrentModule();
        if (progressiveRebalanceStatus != 0 || IProgressiveVault(vault).isRebalancing()) return 0;
        progressiveRebalanceStatus = 3;
        investedUsdE8 = _compoundPosition();
        progressiveRebalanceStatus = 0;
    }

    function _compoundPosition() private returns (uint256) {
        return VaultAccountingLib.compoundPosition(rangeManager,vault,strategyEngine,address(0));
    }

    /// @notice Permissionless high-TVL path. It remains callable if the hot-bot relay is paused because
    ///         every decision, price, direction and amount is revalidated by RangeManager on-chain.
    function beginProgressiveRebalance(bytes32 expectedDecisionHash) external {
        AutonomousPoolLib.requireOperating(pauseController);
        _requireCurrentModule();
        require(progressiveRebalanceStatus == 0, AutonomousCheck(0xe9b99400));
        progressiveRebalanceStatus = 1;
        IProgressiveVault(vault).syncFeesForDeposits();
        IRangeManagerBotState(rangeManager).refreshPriceCache();
        IRangeStrategyEngine.Decision memory decision = IRangeStrategyEngine(strategyEngine).previewDecision();
        if (decision.decisionHash != expectedDecisionHash) {
            revert ProgressiveDecisionMismatch();
        }
        (progressiveSwapBudgetUsdE8, progressiveReverseBudgetUsdE8, progressiveInitialZeroForOne) =
            _requireProgressivePlan();
        (int24 lower, int24 upper) =
            IProgressiveRangeManager(rangeManager).progressiveRebalance(0, expectedDecisionHash, 0, 0, 0, 0, msg.sender);
        progressivePlanEpoch = decision.epoch;
        progressivePlanValidUntil = decision.validUntil;
        progressiveCycleBudgetUsdE8 = _progressiveAssetsUsd();
        progressiveTickLower = lower;
        progressiveTickUpper = upper;
        progressiveDecisionHash = expectedDecisionHash;
        progressiveLastProgressAt = uint64(block.timestamp);
        progressiveRebalanceStatus = 2;
        emit ProgressiveRebalanceStarted(expectedDecisionHash, lower, upper, msg.sender);
    }

    function _requireProgressivePlan()
        private
        view
        returns (uint256 budgetUsdE8, uint256 reverseBudgetUsdE8, bool zeroForOne)
    {
        IRangeManagerBotState rm = IRangeManagerBotState(rangeManager);
        RangeOperations.OptimalSwapParams memory plan = rm.getOptimalSwapParams();
        (budgetUsdE8, reverseBudgetUsdE8, zeroForOne) = _progressivePlanBudget(plan);
        require(
            plan.swapNeeded && budgetUsdE8 - reverseBudgetUsdE8 > rm.initMultiSwapTvl() * 1e8,
            AutonomousCheck(0xa2c7ce0c)
        );
    }

    function _progressiveCache() private view returns (RangeOperations.PriceCache memory cache) {
        IRangeManagerBotState rm = IRangeManagerBotState(rangeManager);
        cache = rm.priceCache();
        require(cache.valid && cache.price0 > 0 && cache.price1 > 0, AutonomousCheck(0x040745e3));
    }

    function _progressivePlanBudget(RangeOperations.OptimalSwapParams memory plan)
        private
        view
        returns (uint256 budgetUsdE8, uint256 reverseBudgetUsdE8, bool zeroForOne)
    {
        RangeOperations.PriceCache memory cache = _progressiveCache();
        RangeOperations.RangeConfig memory cfg = IRangeManagerBotState(rangeManager).config();
        uint256 amountUsd = Math.mulDiv(
            plan.amountIn,
            plan.zeroForOne ? cache.price0 : cache.price1,
            10 ** (plan.zeroForOne ? cfg.token0Decimals : cfg.token1Decimals)
        );
        uint256 marginBps = uint256(cfg.maxSlippageBps) + uint256(cfg.toleranceBps);
        reverseBudgetUsdE8 = Math.mulDiv(amountUsd, marginBps, 10000, Math.Rounding.Up);
        if (reverseBudgetUsdE8 == 0) reverseBudgetUsdE8 = 1;
        return (amountUsd + reverseBudgetUsdE8, reverseBudgetUsdE8, plan.zeroForOne);
    }

    function _progressiveAssetsUsd() private view returns (uint256) {
        IRangeManagerBotState rm = IRangeManagerBotState(rangeManager);
        RangeOperations.PriceCache memory cache = _progressiveCache();
        RangeOperations.RangeConfig memory cfg = rm.config();
        (uint256 balance0, uint256 balance1) = rm.getCurrentBalances();
        return Math.mulDiv(balance0, cache.price0, 10 ** cfg.token0Decimals)
            + Math.mulDiv(balance1, cache.price1, 10 ** cfg.token1Decimals);
    }

    /// @notice Retarget an interrupted cycle to the engine's fresh canonical initial-mint range.
    /// @dev A later epoch may renew the plan budget, never the total cycle turnover cap. A newly
    ///      governed module may recover an already locked Vault whose old NFT has been burned.
    function refreshProgressiveRebalance(bytes32 expectedDecisionHash) external {
        AutonomousPoolLib.requireOperating(pauseController);
        _refreshProgressiveRebalance(expectedDecisionHash, false);
    }

    function _refreshProgressiveRebalance(bytes32 expectedDecisionHash, bool safeRecovery) private {
        _requireCurrentModule();
        require(progressiveRebalanceStatus == 0 || progressiveRebalanceStatus == 2, AutonomousCheck(0xe9b99400));
        require(IProgressiveVault(vault).isRebalancing(), AutonomousCheck(0x47d615a3));
        bool newCycle = progressiveRebalanceStatus == 0;
        progressiveRebalanceStatus = 3;
        IRangeManagerBotState rm = IRangeManagerBotState(rangeManager);
        require(rm.getOwnerPositions().length == 0, AutonomousCheck(0xffc26b51));
        rm.refreshPriceCache();
        IRangeStrategyEngine.Decision memory decision =
            IRangeStrategyEngine(strategyEngine).validateDecision(expectedDecisionHash);
        require(decision.reason == IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED, AutonomousCheck(0x327b1d19));
        require(
            newCycle || safeRecovery || decision.decisionHash != progressiveDecisionHash, AutonomousCheck(0x08450a0f)
        );
        RangeOperations.PriceCache memory cache = _progressiveCache();
        require(
            cache.poolTick > decision.targetTickLower && cache.poolTick < decision.targetTickUpper,
            AutonomousCheck(0x327b1d19)
        );
        progressiveTickLower = decision.targetTickLower;
        progressiveTickUpper = decision.targetTickUpper;
        progressiveDecisionHash = expectedDecisionHash;
        progressivePlanEpoch = decision.epoch;
        progressivePlanValidUntil = decision.validUntil;
        (progressiveSwapBudgetUsdE8, progressiveReverseBudgetUsdE8, progressiveInitialZeroForOne) =
            _progressivePlanBudget(_progressiveSwapParams());
        if (newCycle || safeRecovery) progressiveCycleBudgetUsdE8 = _progressiveAssetsUsd();
        progressiveRebalanceStatus = 2;
        emit ProgressiveRebalanceRefreshed(expectedDecisionHash, progressiveTickLower, progressiveTickUpper, msg.sender);
    }

    error ProgressiveMarketGuard();

    function continueProgressiveRebalance(uint256 amountIn, uint256 minAmountOut) external {
        _continueProgressive(amountIn,minAmountOut,0,bytes(""));
    }
    function continueProgressiveRebalanceWithRoute(uint256 amountIn,uint256 minAmountOut,uint8 route,bytes calldata data)
        external returns(uint256)
    {
        require(route > 0 && route <= 4, AutonomousCheck(0x60ec026f));
        return _continueProgressive(amountIn,minAmountOut,route,data);
    }
    error ProgressiveUnfundedReversal();
    function _continueProgressive(uint256 amountIn,uint256 minAmountOut,uint8 route,bytes memory data) private returns(uint256 amountOut) {
        AutonomousPoolLib.requireOperating(pauseController);
        _requireCurrentModule();
        require(
            progressiveRebalanceStatus == 2 && IProgressiveVault(vault).isRebalancing(), AutonomousCheck(0x4452436a)
        );
        progressiveRebalanceStatus = 3;
        IRangeManagerBotState(rangeManager).refreshPriceCache();
        _requireCurrentProgressivePlan();
        RangeOperations.OptimalSwapParams memory plan = _progressiveSwapParams();
        require(plan.swapNeeded && amountIn > 0 && amountIn <= plan.amountIn, AutonomousCheck(0x60ec026f));
        _consumeProgressiveSwapBudget(plan.zeroForOne, amountIn);
        IRangeManagerBotState rm = IRangeManagerBotState(rangeManager);
        address tokenIn = plan.zeroForOne ? rm.token0() : rm.token1();
        address tokenOut = plan.zeroForOne ? rm.token1() : rm.token0();
        amountOut = route == 0 ? rm.executeSwap(tokenIn, tokenOut, amountIn, minAmountOut)
            : ILiquidityRange(rangeManager).executeRoutedSwap(plan.zeroForOne,amountIn,minAmountOut,route,data);
        // A direct-route fallback must not leave the LP pool outside the oracle guard
        // while the Vault remains locked between progressive transactions.
        rm.refreshPriceCache();
        _progressiveCache();
        // Reject a route which makes the remaining inverse correction unaffordable.
        // Rolling the whole tranche back preserves inventory and lets another route be tried.
        RangeOperations.OptimalSwapParams memory next = _progressiveSwapParams();
        if (next.swapNeeded && next.zeroForOne != progressiveInitialZeroForOne) {
            RangeOperations.PriceCache memory pc = _progressiveCache();
            RangeOperations.RangeConfig memory cfg = rm.config();
            uint256 reverseUsd = Math.mulDiv(next.amountIn, next.zeroForOne ? pc.price0 : pc.price1,
                10 ** (next.zeroForOne ? cfg.token0Decimals : cfg.token1Decimals));
            if (reverseUsd > progressiveReverseBudgetUsdE8) revert ProgressiveUnfundedReversal();
        }
        progressiveLastProgressAt = uint64(block.timestamp);
        progressiveRebalanceStatus = 2;
        emit ProgressiveRebalanceChunk(amountIn, amountOut, msg.sender);
    }

    function getProgressiveSwapParams() external view returns (RangeOperations.OptimalSwapParams memory) {
        require(progressiveRebalanceStatus == 2, AutonomousCheck(0x4452436a));
        return _progressiveSwapParams();
    }

    function _progressiveSwapParams() private view returns (RangeOperations.OptimalSwapParams memory) {
        IRangeManagerBotState rm = IRangeManagerBotState(rangeManager);
        RangeOperations.PriceCache memory cache = rm.priceCache();
        require(cache.valid, AutonomousCheck(0x040745e3));
        (uint256 balance0, uint256 balance1) = rm.getCurrentBalances();
        return RangeOperations.calculateOptimalSwapParams(
            balance0, balance1, cache, rm.config(), progressiveTickLower, progressiveTickUpper
        );
    }

    function finalizeProgressiveRebalance(uint256 amountIn, uint256 minAmountOut) external {
        AutonomousPoolLib.requireOperating(pauseController);
        _requireCurrentModule();
        require(
            progressiveRebalanceStatus == 2 && IProgressiveVault(vault).isRebalancing(), AutonomousCheck(0x4452436a)
        );
        progressiveRebalanceStatus = 3;
        IRangeManagerBotState(rangeManager).refreshPriceCache();
        _requireCurrentProgressivePlan();
        if (amountIn > 0) {
            RangeOperations.OptimalSwapParams memory plan = _progressiveSwapParams();
            require(plan.swapNeeded && amountIn <= plan.amountIn, AutonomousCheck(0x60ec026f));
            _consumeProgressiveSwapBudget(plan.zeroForOne, amountIn);
        }
        bytes32 decisionHash = progressiveDecisionHash;
        IProgressiveRangeManager(rangeManager)
            .progressiveRebalance(
                2, bytes32(0), progressiveTickLower, progressiveTickUpper, amountIn, minAmountOut, msg.sender
            );
        _clearProgressiveRebalance();
        emit ProgressiveRebalanceFinalized(decisionHash, msg.sender);
    }

    /// @notice Public release after one hour without a successful chunk, or three hours total.
    /// @dev First tries a canonical no-swap mint at a fresh guarded price. If the idle token mix
    ///      cannot mint, user shares retain their pro-rata claim on the free balances and withdrawals
    ///      reopen. There is no bounty or caller-selected recipient/range/swap.
    function recoverProgressiveToIdle() external {
        _requireCurrentModule();
        IProgressiveVault v = IProgressiveVault(vault);
        (bool locked, uint64 startedAt) = v.getRebalanceLockStatus();
        uint256 lastProgressAt = progressiveRebalanceStatus == 2 && progressiveLastProgressAt > startedAt
            ? progressiveLastProgressAt : startedAt;
        // Successful chunks renew the one-hour stall clock; the absolute three-hour cap
        // prevents tiny permissionless chunks from locking shareholder withdrawals indefinitely.
        uint256 recoveryAt = lastProgressAt + PROGRESSIVE_IDLE_RECOVERY_DELAY;
        uint256 hardLimitAt = uint256(startedAt) + 3 * PROGRESSIVE_IDLE_RECOVERY_DELAY;
        if (recoveryAt > hardLimitAt) recoveryAt = hardLimitAt;
        require(
            locked && startedAt != 0 && block.timestamp >= recoveryAt,
            AutonomousCheck(0x4452436a)
        );
        require(progressiveRebalanceStatus == 0 || progressiveRebalanceStatus == 2, AutonomousCheck(0xe9b99400));
        require(IRangeManagerBotState(rangeManager).getOwnerPositions().length == 0, AutonomousCheck(0xffc26b51));
        progressiveRebalanceStatus = 3;
        bool reminted;
        try IProgressiveRangeManager(rangeManager).mintInitialPosition() returns (uint256, uint128) {
            reminted = true;
        } catch {}
        _clearProgressiveRebalance();
        v.endRebalance();
        emit ProgressiveIdleRecovery(reminted, msg.sender);
    }

    /// @notice Public no-swap remint of recovered idle balances when the market guard permits it.
    function mintIdlePosition() external {
        AutonomousPoolLib.requireOperating(pauseController);
        _requireCurrentModule();
        // This public recovery path must never bootstrap the first position; the initial mint
        // and share accounting remain reserved to the Vault's normal deposit flow.
        require(IProgressiveVault(vault).initialPositionEstablished(), AutonomousCheck(0x4452436a));
        require(
            progressiveRebalanceStatus == 0 && !IProgressiveVault(vault).isRebalancing(), AutonomousCheck(0xe9b99400)
        );
        IRangeManagerBotState rm = IRangeManagerBotState(rangeManager);
        require(rm.getOwnerPositions().length == 0, AutonomousCheck(0xffc26b51));
        rm.refreshPriceCache();
        require(_progressiveAssetsUsd() >= IProgressiveVault(vault).minDepositUSD(), AutonomousCheck(0x60ec026f));
        IProgressiveVault(vault).startRebalance();
        IProgressiveRangeManager(rangeManager).mintInitialPosition();
        IProgressiveVault(vault).endRebalance();
    }

    function _clearProgressiveRebalance() private {
        delete progressivePlanEpoch;
        delete progressivePlanValidUntil;
        delete progressiveCycleBudgetUsdE8;
        delete progressiveTickLower;
        delete progressiveTickUpper;
        delete progressiveDecisionHash;
        delete progressiveSwapBudgetUsdE8;
        delete progressiveReverseBudgetUsdE8;
        delete progressiveInitialZeroForOne;
        delete progressiveLastProgressAt;
        progressiveRebalanceStatus = 0;
    }

    function _requireCurrentProgressivePlan() private view {
        if (block.timestamp > progressivePlanValidUntil) revert ProgressivePlanExpired();
        IRangeStrategyEngine.Decision memory decision = IRangeStrategyEngine(strategyEngine).previewDecision();
        // The absent NFT legitimately makes dataFresh false after the burn. Only
        // market/oracle guards and a changed canonical hash block continuation.
        if (decision.reason == IRangeStrategyEngine.ReasonCode.ORACLE_GUARD) revert ProgressiveMarketGuard();
        if (decision.decisionHash != progressiveDecisionHash) {
            revert ProgressivePlanStale();
        }
    }

    function _consumeProgressiveSwapBudget(bool zeroForOne, uint256 amountIn) private {
        IRangeManagerBotState rm = IRangeManagerBotState(rangeManager);
        RangeOperations.PriceCache memory cache = rm.priceCache();
        RangeOperations.RangeConfig memory cfg = rm.config();
        uint256 amountUsdE8 = Math.mulDiv(
            amountIn,
            zeroForOne ? cache.price0 : cache.price1,
            10 ** (zeroForOne ? cfg.token0Decimals : cfg.token1Decimals)
        );
        require(amountUsdE8 > 0 && amountUsdE8 <= progressiveSwapBudgetUsdE8, AutonomousCheck(0xbfc64720));
        require(amountUsdE8 <= progressiveCycleBudgetUsdE8, AutonomousCheck(0x9c1914ff));
        progressiveCycleBudgetUsdE8 -= amountUsdE8;
        if (zeroForOne != progressiveInitialZeroForOne) {
            require(amountUsdE8 <= progressiveReverseBudgetUsdE8, AutonomousCheck(0xdcf7e188));
            progressiveReverseBudgetUsdE8 -= amountUsdE8;
        }
        progressiveSwapBudgetUsdE8 -= amountUsdE8;
    }

    /// @notice Safe recovery renews the bounded cycle using the current canonical range.
    /// @dev If balancing is still needed the Vault stays locked and keepers resume the refreshed plan.
    ///      A no-swap recovery remints atomically through the normal finalization path before unlocking.
    function cancelProgressiveRebalance() external {
        require(msg.sender == owner && progressiveRebalanceStatus == 2, AutonomousCheck(0x78a71317));
        if (IRecoveryPause(pauseController).exitOnly()) {
            require(IRangeManagerBotState(rangeManager).getOwnerPositions().length == 0, "Close positions first");
            bytes32 stopped = progressiveDecisionHash;
            _clearProgressiveRebalance();
            IProgressiveVault(vault).endRebalance();
            emit ProgressiveRebalanceCancelled(stopped, msg.sender);
            return;
        }
        ProtocolSafetyLib.requireEmergency(vault);
        IProgressiveStrategy engine = IProgressiveStrategy(strategyEngine);
        if (engine.checkpointDue()) engine.checkpointMarketState();
        bytes32 decisionHash = IRangeStrategyEngine(strategyEngine).previewDecision().decisionHash;
        _refreshProgressiveRebalance(decisionHash, true);
        if (!_progressiveSwapParams().swapNeeded) {
            progressiveRebalanceStatus = 3;
            IProgressiveRangeManager(rangeManager)
                .progressiveRebalance(2, bytes32(0), progressiveTickLower, progressiveTickUpper, 0, 0, msg.sender);
            _clearProgressiveRebalance();
            emit ProgressiveRebalanceCancelled(decisionHash, msg.sender);
        }
    }

    function _requireCurrentModule() private view {
        require(IRangeManagerBotState(rangeManager).protocolBotAddress() == address(this), AutonomousCheck(0xe840bfef));
    }

    /// @notice LP/free RangeManager NAV reconstructed at the Chainlink token ratio (USD, 8 decimals).
    /// @dev Read-only and unaffected by the module kill-switch. During a guarded withdrawal fallback,
    ///      invalid is accepted only for oracle values refreshed in the current block. The sqrt valuation
    ///      remains derived exclusively from those oracle prices and never from the divergent spot.

    /// @notice Oracle-value post-check used only by the Vault's fresh-divergence withdrawal fallback.

    modifier onlyBot() {
        require(msg.sender == botAddress, AutonomousCheck(0xa33c1783));
        require(!paused(), AutonomousCheck(0xa1120cd5));
        _requireCurrentModule();
        _;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, AutonomousCheck(0xc3d67003));
        _;
    }

    modifier onlyAllowedFunction(bytes calldata data) {
        require(data.length >= 4, AutonomousCheck(0x26130482));
        bytes4 selector = bytes4(data[:4]);
        require(_allowedFunctions[selector], AutonomousCheck(0x50290082));
        _;
    }

    modifier withinDailyLimit() {
        _consumeDailyLimit();
        _;
    }

    /// @dev Reset journalier + incrementation du compteur sous la limite. Extrait du modifier pour
    ///      que executeVaultFunction puisse l'appeler conditionnellement (exemption endRebalance).
    function _consumeDailyLimit() private {
        _resetDailyCounterIfNeeded();
        require(dailySpent < dailyLimit, AutonomousCheck(0xf8773246));
        dailySpent++;
    }

    function _resetDailyCounterIfNeeded() private {
        uint256 currentDay = block.timestamp / 86400;
        if (currentDay != lastResetDay) {
            dailySpent = 0;
            lastResetDay = currentDay;
        }
    }

    // Fonction existante pour RangeManager
    function executeRangeManagerFunction(bytes calldata data) external onlyBot onlyAllowedFunction(data) {
        bytes4 selector = bytes4(data[:4]);
        require(selector == REFRESH_PRICE_SELECTOR || selector == REBALANCE_SELECTOR, AutonomousCheck(0xa70d2a2b));
        _requireInflowsForSelector(selector);
        if (selector != REFRESH_PRICE_SELECTOR) {
            _consumeDailyLimit();
        } else {
            _resetDailyCounterIfNeeded();
        }

        _execute(rangeManager, 0, data);

        emit FunctionExecuted(selector, dailySpent);
    }

    function executeStrategyEngineFunction(bytes calldata data) external onlyBot onlyAllowedFunction(data) {
        bytes4 selector = bytes4(data[:4]);
        require(selector == CHECKPOINT_SELECTOR, AutonomousCheck(0xa70d2a2b));
        _consumeDailyLimit();
        _execute(strategyEngine, 0, data);
        emit FunctionExecuted(selector, dailySpent);
    }

    // Fonctions pour MultiUserVault
    function executeVaultFunction(bytes calldata data) external onlyBot onlyAllowedFunction(data) {
        // Audit V3 (Point 2) : endRebalance() (deverrouillage, ne deplace pas de fonds) est exempte de
        // la limite quotidienne — sinon un jour de forte activite pourrait laisser le vault verrouille.
        // Toutes les autres fonctions vault (dont startRebalance) restent soumises a la limite.
        bytes4 selector = bytes4(data[:4]);
        if (selector == END_REBALANCE_SELECTOR) require(progressiveRebalanceStatus == 0, AutonomousCheck(0xe9b99400));
        _requireInflowsForSelector(selector);
        if (selector != END_REBALANCE_SELECTOR) {
            _consumeDailyLimit();
        } else {
            _resetDailyCounterIfNeeded();
        }

        _execute(vault, 0, data);

        emit FunctionExecuted(selector, dailySpent);
    }

    /// @notice Execute a whitelisted local Treasury maintenance function
    function executeTreasuryFunction(bytes calldata data) external onlyBot onlyAllowedFunction(data) withinDailyLimit {
        _execute(treasury, 0, data);

        bytes4 selector = bytes4(data[:4]);
        emit FunctionExecuted(selector, dailySpent);
    }

    function allowFunction(bytes4 selector, bool allowed) external onlyOwner {
        AutonomousPoolLib.requireInstallation(vault);
        require(_isCoreSelector(selector), AutonomousCheck(0xfac078d3));
        _allowedFunctions[selector] = allowed;
        emit FunctionAllowed(selector, allowed);
    }

    function setDailyLimit(uint256 newLimit) external onlyOwner {
        AutonomousPoolLib.requireInstallation(vault);
        require(newLimit > 0 && newLimit <= 1000, AutonomousCheck(0xb08174c0));
        uint256 currentDay = block.timestamp / 86400;
        uint256 actualSpent = (currentDay == lastResetDay) ? dailySpent : 0;
        require(newLimit >= actualSpent, AutonomousCheck(0x08620a89));
        dailyLimit = newLimit;
        emit DailyLimitUpdated(newLimit);
    }

    /// @notice Revoke the active signer immediately. Zero also cancels an outstanding nomination.
    /// The module, its capabilities, daily usage and pending maintenance stay in place.
    function nominateBotSigner(address candidate) external onlyOwner {
        if (!IAutonomousPool(vault).installationSealed()) revert InvalidBotSigner();
        if (candidate != address(0) && (candidate == botAddress || candidate == safe || candidate == address(this))) {
            revert InvalidBotSigner();
        }
        emit BotSignerNominated(botAddress, candidate);
        botAddress = address(0);
        pendingBotAddress = candidate;
    }

    function acceptBotSigner() external {
        if (pendingBotAddress == address(0) || msg.sender != pendingBotAddress) revert InvalidBotSigner();
        delete pendingBotAddress;
        botAddress = msg.sender;
        emit BotSignerAccepted(msg.sender);
    }

    /// @notice Activate or end the bounded emergency pause.
    function setPaused(bool _paused) external {
        require(msg.sender == owner || msg.sender == safe, AutonomousCheck(0xc3d67003));
        ProtocolSafetyLib.setPause(_pauseState, owner, _paused);
        emit Paused(_paused);
    }

    function pauseFor(uint64 duration) external onlyOwner {
        ProtocolSafetyLib.setPauseFor(_pauseState, safe, duration);
        emit Paused(true);
    }

    function guardianPauseUntil() external view returns (uint64) {
        return _pauseState.until;
    }

    function paused() public view returns (bool) {
        return _pauseState.active && block.timestamp < _pauseState.until;
    }

    function sweepNativeToSafe() external {
        require(msg.sender == owner, AutonomousCheck(0xc3d67003));
        uint256 amount = ProtocolSafetyLib.sweep(address(0), treasury);
        emit ModuleSweep(address(0), amount);
    }

    function sweepTokenToSafe(address token) external {
        require(msg.sender == owner, AutonomousCheck(0xc3d67003));
        uint256 amount = ProtocolSafetyLib.sweep(token, treasury);
        emit ModuleSweep(token, amount);
    }

    function _execute(address target, uint256 value, bytes memory data) private {
        (bool success, bytes memory reason) = target.call{value: value}(data);
        if (!success) _revertWithReason(reason);
    }

    function _revertWithReason(bytes memory reason) private pure {
        if (reason.length > 0) {
            assembly {
                revert(add(32, reason), mload(reason))
            }
        }
        revert("Execution failed");
    }

    // Fonctions de lecture
    function getDailyStats() external view returns (uint256 limit, uint256 spent, uint256 remaining, uint256 resetsIn) {
        uint256 currentDay = block.timestamp / 86400;
        uint256 actualSpent = (currentDay == lastResetDay) ? dailySpent : 0;

        // UI/monitoring countdown only; this timestamp modulo is not randomness.
        uint256 remainingToday = dailyLimit > actualSpent ? dailyLimit - actualSpent : 0;
        return (dailyLimit, actualSpent, remainingToday, 86400 - (block.timestamp % 86400));
    }

    function isFunctionAllowed(bytes4 selector) external view returns (bool) {
        return _allowedFunctions[selector];
    }

    function _requireInflowsForSelector(bytes4 selector) private view {
        if (
            selector == 0x76919a59 // processDepositPermissionless(uint256[],uint256[],address,address)
        ) {
            address controller = pauseController;
            // Yul shl order is shl(shift, value): left-align requireInflowsActive().
            assembly ("memory-safe") {
                mstore(0x00, shl(224, 0x5ea9e82a)) // requireInflowsActive()
                if iszero(staticcall(gas(), controller, 0x00, 0x04, 0x00, 0x00)) {
                    returndatacopy(0x00, 0x00, returndatasize())
                    revert(0x00, returndatasize())
                }
            }
        }
    }

    function _isCoreSelector(bytes4 selector) private pure returns (bool) {
        return selector == 0x0be1c372 // refreshPriceCache()
            || selector == CHECKPOINT_SELECTOR || selector == REBALANCE_SELECTOR || selector == 0x76919a59 // processDepositPermissionless(uint256[],uint256[],address,address)
            || selector == 0x0040718e // endRebalance()
            || selector == bytes4(keccak256("convertSourceFeesToUSDC(address,address)"))
            || selector == bytes4(keccak256("convertSourceFeeChunk(address,address,uint256)"))
            || selector == bytes4(keccak256("convertFeesToUSDC(address)"))
            || selector == bytes4(keccak256("wrapNativeFees()"));
    }
}

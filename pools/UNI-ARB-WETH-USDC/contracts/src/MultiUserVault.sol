// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {KeeperWork} from "./KeeperWork.sol";
import "./ProtocolAccountingLib.sol";
import {VaultAccountingLib,VaultAccountingTypes} from "./VaultAccountingLib.sol";
import "./AutonomousErrors.sol";
import "./ProtocolSafetyLib.sol";
import "./AutonomousPoolLib.sol";
import "./interfaces/IGovernancePoolIntegration.sol";

import "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import "openzeppelin-contracts/contracts/access/Ownable.sol";
import "openzeppelin-contracts/contracts/utils/math/Math.sol";
import "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import "./RangeOperations.sol";
import "./interfaces/IRangeStrategyEngine.sol";

// Interface etendue pour RangeManager

interface IRangeManagerExtended {
    function setSafeAddress(address _safe) external;
    function setAuthorizedExecutor(address _executor, bool _authorized) external;
    function strategyEngine() external view returns (address);
    function setStrategyEngine(address engine, address protocolBot) external;
}

interface IRangeManager {
    function getOwnerPositions() external view returns (uint256[] memory);
    function priceCache() external view returns (uint128, uint128, uint160, int24, uint64, bool);
    function getCurrentBalances() external view returns (uint256, uint256);
    function positionManager() external view returns (INonfungiblePositionManager);
    function removeLiquidityForWithdraw(uint256 tokenId, uint128 liquidityToRemove) external;
    function transferTokensForWithdraw(uint256 amount0, uint256 amount1, address recipient)
        external
        returns (uint256, uint256);
    function burnPosition(uint256 tokenId) external;
    function emergencyBurnPosition(uint256 tokenId) external;
    function emergencyWithdrawForUser(uint256 amount0Requested, uint256 amount1Requested, address recipient)
        external
        returns (uint256 amount0Sent, uint256 amount1Sent);
    function config() external view returns (RangeOperations.RangeConfig memory);
    // audit V1 (V3-H1) : le vault rafraîchit le cache (slot0+oracle LIVE) avant chaque mint/withdraw de shares.
    function refreshPriceCache() external;
    function addLiquidityToPosition() external;
    function mintInitialPosition() external returns (uint256 tokenId, uint128 liquidity);
    function collectFeesForVault() external returns (uint256 fees0, uint256 fees1);
    // --- depot permissionless ---
    function executeSwap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut)
        external
        returns (uint256);
    function initMultiSwapTvl() external view returns (uint256);
    function validateDepositSwapPlan(
        uint256 depositAmount0,
        uint256 depositAmount1,
        uint256[] calldata swapAmountsIn,
        uint256[] calldata minAmountsOut,
        address tokenIn,
        address tokenOut
    ) external view;
}

interface ITreasuryDeposit {
    function payDepositBounty(address keeper, address depositor, uint256 depositValueUsd) external;
}

interface IBotNav {
    function getOracleLpValueUsd() external view returns (uint256);
    function isWithdrawValueSufficient(uint256 amount0, uint256 amount1, uint256 minValueUsd)
        external
        view
        returns (bool);
}

interface IProgressiveRebalanceStatus {
    function progressiveRebalanceStatus() external view returns (uint8);
}

contract MultiUserVault is Ownable, ReentrancyGuard, VaultAccountingTypes {
    function marketPortfolioValueAtPrices(uint128 price0, uint128 price1) external view returns (uint256) {
        return ProtocolAccountingLib.marketValueAtPrices(address(rangeManager), price0, price1);
    }

    function _calculateDepositValue(uint256 a, uint256 b) private view returns (uint256) {
        return ProtocolAccountingLib.depositValue(address(rangeManager), a, b);
    }

    function _executeWithdrawFromRange(
        uint256 principal0,
        uint256 principal1,
        address recipient,
        uint256 shareAmount,
        uint256 totalSharesBefore,
        bool isFullWithdraw
    ) private returns (uint256, uint256) {
        return ProtocolAccountingLib.withdrawFromRange(
            address(rangeManager),
            address(token0),
            address(token1),
            principal0,
            principal1,
            recipient,
            shareAmount,
            totalSharesBefore,
            isFullWithdraw
        );
    }

    using SafeERC20 for IERC20;

    error E49(); // token transfer amount differs from the queued accounting amount
    error DepositNotQueueHead();

    error OnlyOperationalExecutor();
    error OnlyEmergencySafe();
    error FirstDepositTooSmall();
    error ProtectedPoolToken();
    error PendingReserveDeficit();
    error EmergencyLiquidityShortfall();
    error InvalidRecipient();
    error NoPositionToBurn();
    error WithdrawalValueTooLow();
    error NavUnavailable();

    // ===== STRUCTURES =====

    // ===== VARIABLES D'ETAT =====

    IRangeManager public rangeManager;
    IERC20 public immutable token0;
    IERC20 public immutable token1;
    address public immutable pauseController;

    mapping(address => UserInfo) public userInfo;

    // Commission et treasury
    uint256 public commissionRate;
    address public treasuryAddress;

    //securbotmodule
    address public botModule;

    // Tracking comptable des commissions envoyees au Treasury (auto-compound)
    uint256 private _totalCommissionCollectedToken0;
    uint256 private _totalCommissionCollectedToken1;

    mapping(address => bool) public hasPendingDeposit;

    PendingQueue private _pendingQueue;

    function pendingDeposits(uint256 index) external view returns(address user,uint256 amount0,uint256 amount1,uint256 timestamp) {
        PendingDeposit storage pd=_pendingQueue.items[index];
        return(pd.user,pd.amount0,pd.amount1,pd.timestamp);
    }

    function _pendingCount() internal view returns (uint256) {
        uint256 len = _pendingQueue.items.length;
        return len > _pendingQueue.head ? len - _pendingQueue.head : 0;
    }

    function _removePending(uint256 index, PendingDeposit memory pd) private {
        VaultAccountingLib.removePending(_pendingQueue,hasPendingDeposit,index,pd);
    }

    uint256 public totalShares;
    uint256 private constant DEAD_SHARES = 1_000_000; // Brûlées au premier dépôt (anti-inflation attack)

    // Systeme de tracking des fees
    mapping(address => uint256) public userFeeDebtToken0;
    mapping(address => uint256) public userFeeDebtToken1;

    bool private _processingRebalance;
    uint64 private _rebalanceStartedAt;

    uint256 public minDepositUSD;
    uint256 public maxDepositUsd; // USD 8 decimals, 0 only before deployment batch sets the production cap
    address public emergencySafe;

    // Age max (secondes) du cache prix accepte par processDepositPermissionless (anti-prix-perime).
    // Reglable par la Safe sans redeploiement. Defaut 300s, aligne bot/keepers.
    uint256 public depositMaxCacheAge = 300;
    uint256 public depositRefundDelay = 6 hours;
    // False only during the one-time deployment bootstrap. Once a position has been used successfully,
    // community keepers may recreate it after a full withdrawal through the same bounded deposit path.
    bool public initialPositionEstablished;

    // Systeme de tracking lazy des fees nettes par share
    // audit V1 (M3-B-fix, retour Codex) : COMPTA DES FEES — accFeePerShare pro-rata des SHARES courantes.
    // Modele MasterChef standard, prouve correct et O(1). Remplace l'ancien "time-weighted + accumulateur
    // monotone" qui SURCOMPTAIT apres plusieurs distributions sans checkpoint (3F au lieu de 2F). Les
    // distributions sont DISCRETES (a chaque rebalance) et les fees auto-compoundees : repartir au prorata des
    // shares courantes a chaque distribution est economiquement correct et sans le bug. Miroir exact de la DN.
    // pending = shares*acc - debt, avec debt fige a chaque interaction -> shares CONSTANT entre 2 checkpoints.
    uint256 public accFeePerShare0;
    uint256 public accFeePerShare1;

    // ===== EVENTS =====

    event Deposit(address indexed user, uint256 amount0, uint256 amount1, uint256 shares);
    event Withdraw(address indexed user, uint256 amount0, uint256 amount1, uint256 shares);
    event PendingDepositAdded(address indexed user, uint256 amount0, uint256 amount1);
    event DepositRefunded(address indexed user, uint256 amount0, uint256 amount1);
    event DepositRefundDelayUpdated(uint256 oldDelay, uint256 newDelay);
    // event DepositsProcessed supprimé avec la fonction batch processPendingDeposits (audit V1)
    event FeesDistributed(uint256 fees0, uint256 fees1);
    event CommissionRateUpdated(uint256 oldRate, uint256 newRate);
    event RangeManagerSet(address indexed rangeManager);
    event EmergencyUserRecovered(
        address indexed user, uint256 amount0Recovered, uint256 amount1Recovered, uint256 sharesRemoved
    );
    event PositionBurned(uint256 indexed tokenId, address indexed executor);
    event AllPositionsBurned(uint256 positionCount, address indexed executor);
    event MinDepositUpdated(uint256 oldMinimum, uint256 newMinimum);
    event MaxDepositUpdated(uint256 oldMaximum, uint256 newMaximum);
    event TreasuryAddressUpdated(address indexed oldTreasury, address indexed newTreasury);
    event ExecutorAuthorizedOnRangeManager(address indexed executor, bool authorized);
    event BotModuleUpdated(address indexed oldModule, address indexed newModule);
    event TokenRescued(address indexed token, address indexed to, uint256 amount);
    event EmergencySafeUpdated(address indexed oldSafe, address indexed newSafe);

    // ===== MODIFIERS =====

    modifier onlyRangeManager() {
        require(msg.sender == address(rangeManager), "E01");
        _;
    }

    modifier onlyBot() {
        if (msg.sender != owner() && msg.sender != botModule && msg.sender != address(rangeManager)) {
            revert OnlyOperationalExecutor();
        }
        _;
    }

    /// @notice Permanently closes installation before public deposits.

    uint256 private _governanceAccountingBusy;
    modifier accountingTransition() {
        _governanceAccountingBusy = 1;
        _;
        _governanceAccountingBusy = 0;
    }
    bool public installationSealed;
    event InstallationSealed(address indexed safe);

    function sealInstallation() external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        _sealInstallation();
    }

    function _sealInstallation() private {
        ProtocolSafetyLib.validateVaultInstallation(botModule, address(rangeManager));
        installationSealed = true;
        emit InstallationSealed(emergencySafe);
    }

    /// @dev Read-only controller ABI includes technicalGovernance, depositorVoting,
    /// exposure journal and lifecycle. STATICCALL never forwards authority or value.
    fallback(bytes calldata input) external returns (bytes memory output) {
        bool ok;
        (ok, output) = pauseController.staticcall(input);
        if (!ok) assembly ("memory-safe") { revert(add(output, 32), mload(output)) }
    }

    function governanceRegistry() public view returns (address) {
        return IGovernancePoolController(pauseController).governanceRegistry();
    }

    function feeRecipient() external view returns (address) {
        address rebate = IGovernancePoolController(pauseController).feeRebate();
        return rebate == address(0) ? treasuryAddress : rebate;
    }

    /// @dev Quotes cannot certify a transient withdrawal/rebalance NAV.
    function checkpointAccountingBusy() external view returns (bool) {
        return _processingRebalance || _governanceAccountingBusy != 0;
    }

    function installEngineDepositorVoting(address voting, uint32[12] calldata bounds, bool stable)
        external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        VaultAccountingLib.installPoolVoting(address(rangeManager), voting, bounds, stable);
    }

    function applyGovernanceLifecycle(uint8 action, bytes32 decisionId) external {
        require(msg.sender == governanceRegistry(), AutonomousCheck(0x486e7412));
        IGovernancePoolController(pauseController).applyLifecycleFromVault(action, decisionId);
    }

    function reportSafetyClosure() external {
        require(msg.sender == pauseController, AutonomousCheck(0x486e7412));
        IGovernancePoolRegistry(governanceRegistry()).notifySafetyClosure();
    }

    function _notifyGovernanceShares(address wallet, bool withdrawal) private {
        UserInfo storage user = userInfo[wallet];
        VaultAccountingLib.notifyGovernanceShares(pauseController, wallet, user.shares,
            user.depositedValueUSD, withdrawal, totalShares);
    }

    /// @notice Atomic terminal installation; no instance requires a subsequent Safe signature.
    function finalizeFactoryInstallation(address expectedSafe) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        VaultAccountingLib.validateFactorySafe(pauseController, expectedSafe, emergencySafe);
        _transferOwnership(expectedSafe);
        _sealInstallation();
    }

    function transferOwnership(address next) public override onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        super.transferOwnership(next);
    }

    modifier onlyEmergencySafe() {
        if (msg.sender != emergencySafe) revert OnlyEmergencySafe();
        _;
    }

    // ===== CONSTRUCTOR =====

    constructor(
        address _rangeManager,
        address _token0,
        address _token1,
        address _pauseController,
        address _treasuryAddress,
        uint256 _commissionRate,
        uint256 _minDepositUSD
    ) {
        require(_rangeManager != address(0), "E11");
        require(_token0 != address(0) && _token1 != address(0), "E12");
        require(_pauseController != address(0), "E12");
        require(_treasuryAddress != address(0), "E13");

        rangeManager = IRangeManager(_rangeManager);
        token0 = IERC20(_token0);
        token1 = IERC20(_token1);
        pauseController = _pauseController;

        treasuryAddress = _treasuryAddress;

        commissionRate = _commissionRate;
        require(commissionRate >= 1000 && commissionRate <= 2000, "E14"); // 10% to 20% of collected LP fees

        require(_minDepositUSD > 0, "E23");
        minDepositUSD = _minDepositUSD;
        emergencySafe = msg.sender;

        // audit V1 (M3-B-fix) : plus d'init time-weighted (modele accFeePerShare, accumulateurs a 0 par defaut).
    }

    function renounceOwnership() public pure override {
        revert();
    }

    // ===== FONCTIONS DE CONFIGURATION RANGEMANAGER =====
    // Ces fonctions permettent a la Safe (owner de MultiUserVault)
    // de configurer RangeManager dont MultiUserVault est l'owner

    /**
     * @notice Configure l'adresse de la Safe dans RangeManager
     * @dev Permet a la Safe d'etre autorisee directement sur RangeManager
     * Cette fonction ne peut etre appelee qu'une fois
     */
    function setupRangeManagerSafeAuthorization() external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        // Appel a la nouvelle fonction setSafeAddress de RangeManager
        // Comme MultiUserVault est l'owner de RangeManager, cet appel va reussir
        IRangeManagerExtended(address(rangeManager)).setSafeAddress(owner());
    }

    /**
     * @notice Autorise un executeur sur RangeManager
     * @param executor L'adresse a autoriser
     * @param authorized True pour autoriser, false pour revoquer
     */
    function authorizeExecutorOnRangeManager(address executor, bool authorized) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(executor != address(0), "E15");
        IRangeManagerExtended(address(rangeManager)).setAuthorizedExecutor(executor, authorized);
        emit ExecutorAuthorizedOnRangeManager(executor, authorized);
    }

    /// @dev Vault-owned RangeManager installation or published bounded safety adjustments only.
    function executeSafetyAdjustment(bytes calldata data) external onlyOwner returns (bytes memory result) {
        return ProtocolSafetyLib.executeBoundedCall(address(rangeManager), data);
    }

    /// @notice Installation-only relay to the immutable strategy engine owned by this Vault.

    // AUDIT (nettoyage code mort, parité avec la pool DN) : calculateUserShareOfFees + estimateTotalFees
    // (+ helpers privés _estimateUncollectedFees / _calculateFeeGrowth) RETIRÉS — aucun appelant on-chain
    // ni off-chain. La compta réelle passe par accFeePerShare / getUserInfoWithPendingFees.

    // ===== SETTER POUR RANGEMANAGER =====

    bool private rangeManagerSet;

    // Fonction pour configurer RangeManager
    function setRangeManager(address _rangeManager) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(!rangeManagerSet, "E16");
        require(_rangeManager != address(0), "E11");

        rangeManager = IRangeManager(_rangeManager);
        rangeManagerSet = true;

        emit RangeManagerSet(_rangeManager);
    }

    // ===== DEPOSIT FUNCTIONS =====

    error PoolTvlCapacityExceeded();
    function getAvailableDepositCapacityUsd8() public view returns(uint256) {
        return ProtocolAccountingLib.availableDepositCapacity(_pendingQueue);
    }

    /// @notice Current strategy prerequisites for processing a deposit at the cached market price.
    function depositMaintenanceReady() external view returns (bool) {
        return !_processingRebalance && _depositRangeReady(rangeManager.getOwnerPositions().length != 0);
    }

    function _depositRangeReady(bool hasPosition) private view returns (bool) {
        if (!hasPosition) return true;
        IRangeStrategyEngine.Decision memory decision =
            IRangeStrategyEngine(IRangeManagerExtended(address(rangeManager)).strategyEngine()).previewDecision();
        return decision.reason != IRangeStrategyEngine.ReasonCode.ORACLE_GUARD
            && !(decision.dataFresh && decision.action == IRangeStrategyEngine.Action.RANGE_REBALANCE);
    }

    function deposit(uint256 amount0, uint256 amount1) external nonReentrant {
        require(installationSealed, AutonomousCheck(0x60715aca));
        _requirePause(0x5ea9e82a); // requireInflowsActive()
        require(amount0 > 0 || amount1 > 0, "E21");
        require(!hasPendingDeposit[msg.sender], "E22");

        rangeManager.refreshPriceCache();
        (uint128 p0, uint128 p1,,, uint64 ts, bool valid) = rangeManager.priceCache();
        require(valid && p0 > 0 && p1 > 0 && block.timestamp - uint256(ts) <= depositMaxCacheAge, "E38");

        // Vérifier les bornes dépôt sur la valeur oracle avant transfert.
        uint256 depositValueUSD = _calculateDepositValue(amount0, amount1);
        VaultAccountingLib.validateAdditionalCapital(pauseController,depositValueUSD);
        require(depositValueUSD >= minDepositUSD, "E23");
        if (maxDepositUsd > 0) require(depositValueUSD <= maxDepositUsd, "E26");
        if(depositValueUSD>getAvailableDepositCapacityUsd8())revert PoolTvlCapacityExceeded();

        // Transferer les tokens au vault
        if (amount0 > 0) {
            _pullExact(token0, amount0);
        }
        if (amount1 > 0) {
            _pullExact(token1, amount1);
        }

        // Ajouter a la queue
        _pendingQueue.items.push(
            PendingDeposit({user: msg.sender, amount0: amount0, amount1: amount1, timestamp: block.timestamp})
        );

        hasPendingDeposit[msg.sender] = true;
        _pendingQueue.indexPlusOne[msg.sender] = _pendingQueue.items.length;
        _pendingQueue.total0 += amount0;
        _pendingQueue.total1 += amount1;

        emit PendingDepositAdded(msg.sender, amount0, amount1);
    }

    function _pullExact(IERC20 asset, uint256 amount) private {
        uint256 beforeBalance = asset.balanceOf(address(this));
        asset.safeTransferFrom(msg.sender, address(this), amount);
        if (asset.balanceOf(address(this)) - beforeBalance != amount) revert E49();
    }

    /// @notice Rembourse le dépôt en tête de file s'il reste inexécutable trop longtemps.
    /// @dev Permissionless et destination figée au déposant : libère la queue sans pouvoir détourner de fonds.
    function refundStaleHeadDeposit() external nonReentrant {
        require(_pendingCount() > 0, "E24");
        _refundStaleDeposit(_pendingQueue.head);
    }

    /// @notice Refund the matured request identified by its depositor once it reaches the queue head.
    /// @dev Keeping this overload head-only preserves FIFO order while any caller can still unblock the head.
    function refundStaleDeposit(address depositor) external nonReentrant {
        uint256 indexPlusOne = _pendingQueue.indexPlusOne[depositor];
        require(indexPlusOne != 0, "E24");
        if (indexPlusOne != _pendingQueue.head + 1) revert DepositNotQueueHead();
        _refundStaleDeposit(indexPlusOne - 1);
    }

    function _refundStaleDeposit(uint256 index) private {
        PendingDeposit memory pd = _pendingQueue.items[index];
        require(block.timestamp >= pd.timestamp + depositRefundDelay
            || IGovernancePoolController(pauseController).lifecycle() != 0, AutonomousCheck(0xebb4cb15));

        _removePending(index, pd);

        if (pd.amount0 > 0) token0.safeTransfer(pd.user, pd.amount0);
        if (pd.amount1 > 0) token1.safeTransfer(pd.user, pd.amount1);

        emit DepositRefunded(pd.user, pd.amount0, pd.amount1);
    }

    // ===== PROCESS DEPOSITS ET WITHDRAW =====

    // SÉCURITÉ (audit V1) : la fonction batch processPendingDeposits() a été SUPPRIMÉE. Elle figeait
    // currentTotalValue avant la boucle tout en incrémentant totalShares à chaque itération, ce qui
    // sur-mintait des shares aux dépôts tardifs d'un même lot (dilution des holders existants). Elle
    // était `onlyBot` mais le selector restait whitelisté dans le module → atteignable par une clé bot
    // compromise. Le traitement des dépôts se fait désormais UNIQUEMENT un par un via
    // processDepositPermissionless() (swap + mint/add atomiques), qui recalcule la valeur du vault à chaque dépôt.

    // ===== TRAITEMENT INDIVIDUEL DES DEPOTS =====

    /**
     * @notice Retourne les informations du prochain dépôt en attente
     * @return user Adresse de l'utilisateur
     * @return amount0 Montant token0
     * @return amount1 Montant token1
     * @return timestamp Timestamp du dépôt
     * @return exists True si un dépôt existe
     */
    function getNextPendingDeposit()
        external
        view
        returns (address user, uint256 amount0, uint256 amount1, uint256 timestamp, bool exists)
    {
        if (_pendingCount() == 0) {
            return (address(0), 0, 0, 0, false);
        }
        PendingDeposit memory pd = _pendingQueue.items[_pendingQueue.head];
        return (pd.user, pd.amount0, pd.amount1, pd.timestamp, true);
    }

    /// @notice Plan de swap du PROCHAIN dépôt (pool standard), isolé des donations, dust et fees historiques.
    ///         Ratio cible = celui du NFT EXISTANT (addLiquidityToPosition ajoute à CE range), pas le range cible
    ///         dynamique. À utiliser par les keepers/bot pour processDepositPermissionless.
    /// @return zeroForOne true si swap token0→token1 ; amountIn en unités natives (0 = pas de swap).
    function getDepositSwapParams() external view returns (bool zeroForOne, uint256 amountIn) {
        if (_pendingCount() == 0) return (false, 0);
        PendingDeposit memory pd = _pendingQueue.items[_pendingQueue.head];
        // Calcul déporté en library (EIP-170 — le Vault std est serré). La library lit priceCache/config/ratio
        // NFT du RangeManager et ne dimensionne le swap que sur l'apport courant.
        return RangeOperations.depositSwapParams(address(rangeManager), pd.amount0, pd.amount1);
    }

    /// @notice Cristallise les fees LP avant de calculer un plan de dépôt.
    /// @dev Permissionless/no-bounty. Utile si des fees latentes déséquilibrent les soldes libres du RM :
    ///      bot/keepers peuvent appeler ceci, puis relire getDepositSwapParams() avant processDepositPermissionless().
    function syncFeesForDeposits() external nonReentrant {
        rangeManager.collectFeesForVault();
    }

    /**
     * @notice Prepare UN depot de la file (premier element), sans minter les shares.
     * @dev H-01: les shares sont finalisees APRES swaps/addLiquidity afin que le slippage reel du
     *      depot soit impute au deposant, pas socialise aux holders existants.
     */
    function _processOneDeposit()
        private
        returns (PendingDeposit memory pd, uint256 depositValue, uint256 currentTotalValue, uint256 totalSharesBefore)
    {
        _requirePause(0x5ea9e82a); // requireInflowsActive()
        // SÉCURITÉ (audit V1 — High) : le calcul des shares utilise getCurrentBalances() (composition LP au
        // prix slot0 Uniswap, MANIPULABLE) au dénominateur, alors que depositValue vient de l'oracle Chainlink.
        // Sans garde-fou, un attaquant peut manipuler slot0, déposer et obtenir un ratio de shares biaisé.
        // On refuse donc le mint si le prix POOL diverge de l'ORACLE au-delà du seuil gouvernance.
        // V3-H1 : on REFRESH d'abord (slot0+oracle LIVE) pour éliminer le risque de cache obsolète vs le slot0
        // lu par getCurrentBalances ; updatePriceCache invalide le cache si déviation > seuil. Cohérent DN.
        {
            rangeManager.refreshPriceCache();
            (,,,,, bool _valid) = rangeManager.priceCache();
            require(_valid, "E38"); // cache invalidé (déviation pool/oracle ou feed stale) -> on bloque le mint
        }

        // Récupérer le premier dépôt EN ATTENTE (tête de file = _pendingQueue.head)
        pd = _pendingQueue.items[_pendingQueue.head];

        currentTotalValue = _calculateTotalValue();
        depositValue = _calculateDepositValue(pd.amount0, pd.amount1);
        // The head is still reserved. Revalue the entire market before converting it to shares.
        VaultAccountingLib.validateAdditionalCapital(pauseController, 0);
        totalSharesBefore = totalShares;
        if (totalSharesBefore > DEAD_SHARES) {
            require(currentTotalValue > 0, "E25");
            require(depositValue > 0, AutonomousCheck(0xb040a10f)); // audit V1 (Medium) : pas de dépôt sans valeur
        } else {
            require(depositValue > 0, AutonomousCheck(0xb040a10f));
        }

        // Envoyer les fonds de CE DEPOT UNIQUEMENT au RangeManager
        if (pd.amount0 > 0) {
            token0.safeTransfer(address(rangeManager), pd.amount0);
        }
        if (pd.amount1 > 0) {
            token1.safeTransfer(address(rangeManager), pd.amount1);
        }

        // Retirer ce dépôt de la queue : avancer la tête (O(1), audit V1 — DoS gas A) au lieu du shift O(n).
        _removePending(_pendingQueue.head, pd);

        return (pd, depositValue, currentTotalValue, totalSharesBefore);
    }

    function _finalizeProcessedDeposit(
        PendingDeposit memory pd,
        uint256 creditedValue,
        uint256 currentTotalValue,
        uint256 totalSharesBefore
    ) private returns (uint256 sharesToMint) {
        (sharesToMint,totalShares)=VaultAccountingLib.finalizeDeposit(userInfo[pd.user],
            userFeeDebtToken0,userFeeDebtToken1,pd.user,accFeePerShare0,accFeePerShare1,
            VaultAccountingLib.DepositUpdate(creditedValue,currentTotalValue,totalSharesBefore,pd.amount0,pd.amount1,false));
        _notifyGovernanceShares(pd.user,false);
        address registry=governanceRegistry();
        if(registry!=address(0)) IGovernancePoolRegistry(registry).markPoolStarted(address(this));
        emit Deposit(pd.user,pd.amount0,pd.amount1,sharesToMint);
    }

    /**
     * @notice Traite UN depot de la file de maniere PERMISSIONLESS et ATOMIQUE.
     * @dev Decentralise le dernier maillon : n'importe qui (keeper) peut convertir un depot en file
     *      en liquidite LP, sans le bot du fondateur. En UNE tx : refresh oracle -> calcul shares
     *      (oracle) -> transfert fonds au RM -> swaps bornes oracle (anti-MEV) -> addLiquidity ->
     *      deposit bounty. Verrou _processingRebalance pose pendant toute la fonction (un withdraw
     *      concurrent revert E32). Si aucune position n'existe encore, tout keeper peut traiter le depot initial
     *      et minter la premiere position avec les mêmes gardes atomiques.
     *      Le hedge DN n'est PAS touche ici : il est corrige separement par adjustHedge() permissionless.
     * @param swapAmountsIn Montants d'entree des swaps de reequilibrage (chunks), fournis par le keeper.
     * @param minAmountsOut Sorties minimales par chunk. Bornees on-chain : require(>= oracleMinOut).
     * @param tokenIn Token vendu (token0 ou token1). @param tokenOut Token achete.
     */
    function processDepositPermissionless(
        uint256[] calldata swapAmountsIn,
        uint256[] calldata minAmountsOut,
        address tokenIn,
        address tokenOut
    ) external nonReentrant {
        require(swapAmountsIn.length == minAmountsOut.length, "len");
        require(!_processingRebalance, "E32");
        // 1. File non vide (anti-drain bounty : on ne paie que sur depot reel)
        require(_pendingCount() > 0, "E24");
        // The first and subsequent mints use the same public, oracle-bounded atomic path.
        uint256[] memory positions = rangeManager.getOwnerPositions();
        bool hasPosition = positions.length > 0;
        // _processOneDeposit() refresh le cache juste avant le calcul NAV et le transfert. Il n'y a donc
        // aucun refresh isole ou duplique dans ce chemin atomique.
        if (hasPosition) rangeManager.collectFeesForVault();
        // 4. VERROU (un withdraw concurrent revert E32 ; pose pendant toute la modification de position)
        _processingRebalance = true;
        _rebalanceStartedAt = uint64(block.timestamp);

        // 5. Transfert des fonds au RangeManager. Shares finalisees APRES swaps/addLiquidity (H-01).
        (PendingDeposit memory pd, uint256 depositValue, uint256 valueBefore, uint256 sharesBefore) =
            _processOneDeposit();
        require(_depositRangeReady(hasPosition), "E48");
        rangeManager.validateDepositSwapPlan(pd.amount0, pd.amount1, swapAmountsIn, minAmountsOut, tokenIn, tokenOut);

        // 6. Swaps de reequilibrage bornes par l'oracle (anti-sandwich) + cap par chunk
        uint256 n = swapAmountsIn.length;
        if (n > 0) {
            for (uint256 i = 0; i < n; i++) {
                rangeManager.executeSwap(tokenIn, tokenOut, swapAmountsIn[i], minAmountsOut[i]);
            }
            if (hasPosition) {
                (uint256 fees0, uint256 fees1) = rangeManager.collectFeesForVault();
                valueBefore += (_calculateDepositValue(fees0, fees1) * (10000 - commissionRate)) / 10000;
            }
        }

        // 7. Add to the position or perform the public initial mint atomically.
        if (hasPosition) rangeManager.addLiquidityToPosition();
        else rangeManager.mintInitialPosition();
        initialPositionEstablished = true;

        // Use the same oracle NAV before and after placement: nominal token value can differ
        // from the LP value minted at spot, even inside the oracle/TWAP admission bounds.
        // Historic balances and the net fees crystallized above remain in valueBefore.
        uint256 valueAfter = getCurrentPortfolioValue();
        uint256 creditedValue = valueAfter > valueBefore ? valueAfter - valueBefore : 0;
        _finalizeProcessedDeposit(pd, creditedValue, valueBefore, sharesBefore);

        // 8. DEVERROU
        _processingRebalance = false;
        _rebalanceStartedAt = 0;

        // 9. Deposit bounty (silent: ne jamais bloquer l'action si treasury vide / desactive)
        if (treasuryAddress != address(0)) {
            KeeperWork.record(address(this), msg.sender);
            try ITreasuryDeposit(treasuryAddress).payDepositBounty(msg.sender, pd.user, depositValue) {} catch {}
        }
    }

    /**
     * @notice Retourne la valeur USD estimée du prochain dépôt
     * @dev Utilisé par le bot pour calculer le nombre de swaps nécessaires
     */
    function getNextDepositValueUSD() external view returns (uint256 valueUSD) {
        if (_pendingCount() == 0) {
            return 0;
        }
        PendingDeposit memory pd = _pendingQueue.items[_pendingQueue.head];
        return _calculateDepositValue(pd.amount0, pd.amount1);
    }

    function startRebalance() external onlyBot {
        require(!_processingRebalance, "E32");
        _processingRebalance = true;
        _rebalanceStartedAt = uint64(block.timestamp);
    }

    function endRebalance() external {
        if (
            msg.sender != owner() && msg.sender != botModule && msg.sender != address(rangeManager)
                && msg.sender != emergencySafe
        ) revert OnlyOperationalExecutor();
        if (msg.sender == emergencySafe) {
            require(
                IProgressiveRebalanceStatus(botModule).progressiveRebalanceStatus() == 0, AutonomousCheck(0xe9b99400)
            );
        }
        _processingRebalance = false;
        _rebalanceStartedAt = 0;
    }

    function isRebalancing() external view returns (bool) {
        return _processingRebalance;
    }

    function getRebalanceLockStatus() external view returns (bool locked, uint64 startedAt) {
        return (_processingRebalance, _rebalanceStartedAt);
    }

    function withdraw(uint256 shareAmount) external nonReentrant accountingTransition {
        _withdrawInternal(shareAmount);
    }

    /**
     * @notice Retire un pourcentage des shares de l'utilisateur
     * @param pct Le pourcentage à retirer (1-100)
     */
    function withdrawPercentage(uint256 pct) external nonReentrant accountingTransition {
        require(pct > 0 && pct <= 100, "E31");
        _withdrawInternal((userInfo[msg.sender].shares * pct) / 100);
    }

    /**
     * @notice Fonction interne de retrait partagée
     * @param shareAmount Le nombre de shares à retirer
     */
    function _withdrawInternal(uint256 shareAmount) internal {
        // ===== CHECKS =====
        require(!_processingRebalance, "E32");
        UserInfo storage user = userInfo[msg.sender];
        require(user.shares >= shareAmount && shareAmount > 0 && totalShares > 0, "E33");
        // Anti-flash-loan: refuse tout withdraw dans le meme bloc que le processing du dernier
        // depot de l'utilisateur. Casse l'atomicite requise par l'exploit (V1+V3 audit).
        require(block.number > user.lastDepositBlock, AutonomousCheck(0x92b775d5));
        _requireWithdrawalAllowed(user.lastDepositTime);

        // Refresh dans la transaction de retrait. Une divergence pool/oracle/TWAP n'autorise jamais
        // aveuglément le burn: le fallback ci-dessous exige des oracles frais puis vérifie la valeur USD
        // réellement récupérée. Un feed stale, illisible ou nul reste fail-closed.
        rangeManager.refreshPriceCache();

        uint256 totalSharesBefore = totalShares;
        bool isFullWithdraw = totalSharesBefore - shareAmount <= DEAD_SHARES;

        // Mise à jour fees avant calculs (regle sur l'ancien solde de shares, fige la dette).
        _updateUserFees(msg.sender);
        _handleUnclaimedFeesOnWithdraw();

        // Calculer montants pour le retrait (commission = 0, deja au Treasury)
        (uint256 principal0, uint256 principal1) = _calculateWithdrawAmounts(shareAmount, totalSharesBefore);
        uint256 minWithdrawValueUsd = _withdrawOracleGuard(shareAmount, totalSharesBefore);

        // ===== EFFECTS =====
        _finalizeWithdrawal(user, shareAmount);

        // ===== INTERACTIONS =====
        (uint256 toSend0, uint256 toSend1) =
            _executeWithdraw(principal0, principal1, shareAmount, totalSharesBefore, isFullWithdraw);

        if (
            minWithdrawValueUsd != 0
                && !IBotNav(botModule).isWithdrawValueSufficient(toSend0, toSend1, minWithdrawValueUsd)
        ) revert WithdrawalValueTooLow();
        if (toSend0 > 0) token0.safeTransfer(msg.sender, toSend0);
        if (toSend1 > 0) token1.safeTransfer(msg.sender, toSend1);

        _notifyGovernanceShares(msg.sender, true);
        emit Withdraw(msg.sender, toSend0, toSend1, shareAmount);
    }

    function _requirePause(uint256 selector) private view {
        address controller = pauseController;
        // Yul shl order is shl(shift, value): left-align the 4-byte selector in calldata.
        assembly ("memory-safe") {
            mstore(0x00, shl(224, selector))
            if iszero(staticcall(gas(), controller, 0x00, 0x04, 0x00, 0x00)) {
                returndatacopy(0x00, 0x00, returndatasize())
                revert(0x00, returndatasize())
            }
        }
    }

    function _requireWithdrawalAllowed(uint256 lastDepositTime) private view {
        address controller = pauseController;
        // Yul shl order is shl(shift, value): left-align requireWithdrawalsActiveAfter(uint256).
        assembly ("memory-safe") {
            mstore(0x00, shl(224, 0xedde0818)) // requireWithdrawalsActiveAfter(uint256)
            mstore(0x04, lastDepositTime)
            if iszero(staticcall(gas(), controller, 0x00, 0x24, 0x00, 0x00)) {
                returndatacopy(0x00, 0x00, returndatasize())
                revert(0x00, returndatasize())
            }
        }
    }

    // ===== FEES MANAGEMENT =====

    /// @notice Distribue des fees nettes : incremente l'accumulateur par-share. O(1), aucune boucle.
    /// @dev audit V1 (M3-B-fix) — modele accFeePerShare (MasterChef). Taux += fees*1e36/totalShares. MONOTONE.
    ///      Chaque user regle SES fees a la demande (pending = shares*acc - debt). `shares` constant entre 2
    ///      checkpoints -> formule exacte (corrige le surcomptage multi-distribution de l'ancien modele TW).
    ///      Miroir exact de la pool DN.
    function _distributeFees(uint256 fees0, uint256 fees1) private {
        if (totalShares == 0) return;
        if (fees0 == 0 && fees1 == 0) return;

        // Precision 1e36 anti-perte d'arrondi sur tokens a faibles decimales (ex: USDC 6 dec).
        accFeePerShare0 += (fees0 * 1e36) / totalShares;
        accFeePerShare1 += (fees1 * 1e36) / totalShares;

        emit FeesDistributed(fees0, fees1);
    }

    function recordFeesCollected(uint256 fees0, uint256 fees1, uint256 commission0, uint256 commission1)
        external
        onlyRangeManager
    {
        if (fees0 > 0 || fees1 > 0) {
            _totalCommissionCollectedToken0 += commission0;
            _totalCommissionCollectedToken1 += commission1;
        }
        // Distribuer les fees NETTES aux users (brutes - commission deja envoyee au Treasury)
        uint256 netFees0 = fees0 > commission0 ? fees0 - commission0 : 0;
        uint256 netFees1 = fees1 > commission1 ? fees1 - commission1 : 0;
        _distributeFees(netFees0, netFees1);
        VaultAccountingLib.recordGovernanceFees(pauseController, fees0, fees1, commission0, commission1);
    }

    // La distribution reste O(1) : le modele lazy regle chaque utilisateur lors de sa prochaine interaction.

    /// @dev audit V1 (M3-B-fix) — REGLE les fees du user (lazy). pending = shares*acc - debt, credite dans
    ///      totalFeesEarned, puis dette = shares*acc. Appele AVANT toute modification de user.shares.
    function _updateUserFees(address userAddress) private {
        VaultAccountingLib.updateFees(userInfo[userAddress],userFeeDebtToken0,userFeeDebtToken1,
            userAddress,accFeePerShare0,accFeePerShare1);
    }

    // ===== WITHDRAW PROTOCOL FEES =====

    // ===== HELPERS =====

    function _calculateTotalValue() private view returns (uint256) {
        return getCurrentPortfolioValue();
    }

    function getCurrentPortfolioValue() public view returns (uint256) {
        address module = botModule;
        if (module == address(0)) {
            if (totalShares != 0) revert NavUnavailable();
            return 0;
        }
        try IBotNav(module).getOracleLpValueUsd() returns (uint256 valueUsd) {
            return valueUsd;
        } catch {
            // A failed oracle/module read is not a real $0 portfolio. State
            // changes already reject it; views must give the same signal.
            revert NavUnavailable();
        }
    }

    // ===== VIEW FONCTIONS =====

    function getPendingDepositsCount() external view returns (uint256) {
        return _pendingCount();
    }

    /// @notice Raw queued tokens reserved against shared market admission.
    /// The market risk validator values them with its current USD oracles.
    function pendingDepositTotals() external view returns (uint256 amount0, uint256 amount1) {
        return (_pendingQueue.total0, _pendingQueue.total1);
    }

    /**
     * @notice Retourne les informations utilisateur avec fees comptables
     * @dev totalFeesEarnedToken0/1 (deja credites) + pendingFees (modele accFeePerShare : shares*acc - debt, pas encore credites)
     */
    function getUserInfoWithPendingFees(address user)
        external
        view
        returns (
            uint256 shares,
            uint256 depositedToken0,
            uint256 depositedToken1,
            uint256 depositedValueUSD,
            uint256 lastDepositTime,
            uint256 totalFeesToken0,
            uint256 totalFeesToken1,
            uint256 firstDepositTime
        )
    {
        UserInfo memory info = userInfo[user];
        shares = info.shares;
        depositedToken0 = info.depositedToken0;
        depositedToken1 = info.depositedToken1;
        depositedValueUSD = info.depositedValueUSD;
        lastDepositTime = info.lastDepositTime;
        firstDepositTime = info.firstDepositTime;

        (totalFeesToken0, totalFeesToken1) = _currentUserFees(user);
    }

    function _currentUserFees(address user) private view returns (uint256 fees0, uint256 fees1) {
        UserInfo storage info = userInfo[user];
        uint256 shares = info.shares;
        if (shares == 0 || totalShares == 0) return (0, 0);

        fees0 = info.totalFeesEarnedToken0;
        fees1 = info.totalFeesEarnedToken1;
        uint256 accrued0 = shares * accFeePerShare0;
        uint256 accrued1 = shares * accFeePerShare1;
        if (accrued0 > userFeeDebtToken0[user]) fees0 += (accrued0 - userFeeDebtToken0[user]) / 1e36;
        if (accrued1 > userFeeDebtToken1[user]) fees1 += (accrued1 - userFeeDebtToken1[user]) / 1e36;
    }

    // ===== FONCTIONS DE RETRAITS ET DE COLLECTE =====

    /**
     * @notice Retourne le total des commissions envoyees au Treasury (comptable)
     */
    function getTotalCommissions() external view returns (uint256 total0, uint256 total1) {
        return (_totalCommissionCollectedToken0, _totalCommissionCollectedToken1);
    }

    /**
     * @notice Fonction de retrait utilisateurs
     */

    // AUDIT (nettoyage code mort) : _estimateUncollectedFees + _calculateFeeGrowth RETIRÉS — n'étaient
    // appelés que par estimateTotalFees (elle-même retirée). Parité avec la pool DN.

    /**
     * @notice Collecte les fees non reclamees avant un retrait
     * @dev Commission deduite dans le RangeManager → Treasury. Fees nettes restent sur le RM.
     */
    function _handleUnclaimedFeesOnWithdraw() private {
        uint256[] memory positions = rangeManager.getOwnerPositions();
        if (positions.length == 0) return;
        rangeManager.collectFeesForVault();
        _updateUserFees(msg.sender);
    }

    /**
     * @notice Calcule les montants pour le retrait (auto-compound: commission deja au Treasury)
     */
    function _calculateWithdrawAmounts(uint256 shareAmount, uint256 totalSharesBefore)
        private
        view
        returns (uint256 principal0, uint256 principal1)
    {
        (uint256 totalToken0, uint256 totalToken1) = rangeManager.getCurrentBalances();
        principal0 = (totalToken0 * shareAmount) / totalSharesBefore;
        principal1 = (totalToken1 * shareAmount) / totalSharesBefore;
    }

    /**
     * @notice Execute le retrait et envoie les fonds (auto-compound: pas de fees separees)
     */
    function _executeWithdraw(
        uint256 principal0,
        uint256 principal1,
        uint256 shareAmount,
        uint256 totalSharesBefore,
        bool isFullWithdraw
    ) private returns (uint256 toSend0, uint256 toSend1) {
        // SÉCURITÉ (audit V1) : ne JAMAIS envoyer balanceOf(vault) entier — le vault détient aussi
        // les dépôts EN ATTENTE d'autres users (deposit() transfère sur le vault, le bot ne les forwarde
        // au RangeManager qu'au cycle suivant). Envoyer balanceOf entier permettrait à un shareholder
        // de voler le dépôt en attente d'une victime. On snapshot AVANT le retrait depuis le RM et on
        // n'envoie QUE le delta (= exactement les fonds retirés du RM pour CE withdraw).
        uint256 before0 = token0.balanceOf(address(this));
        uint256 before1 = token1.balanceOf(address(this));

        _executeWithdrawFromRange(principal0, principal1, address(this), shareAmount, totalSharesBefore, isFullWithdraw);

        uint256 after0 = token0.balanceOf(address(this));
        uint256 after1 = token1.balanceOf(address(this));
        toSend0 = after0 > before0 ? after0 - before0 : 0;
        toSend1 = after1 > before1 ? after1 - before1 : 0;
    }

    /// @dev Normal withdrawals keep the existing valid-cache path. During a pure market divergence,
    ///      a fallback is opened only when both oracle values were freshly validated in this block.
    function _withdrawOracleGuard(uint256 shareAmount, uint256 totalSharesBefore)
        private
        view
        returns (uint256 minValueUsd)
    {
        bool valid;
        (,,,,, valid) = rangeManager.priceCache();
        if (valid) return 0;

        // getCurrentPortfolioValue() appelle le module oracle: un prix nul/stale ou non rafraichi
        // dans ce bloc revert fail-closed avant tout changement d'etat du retrait.
        uint256 nav = getCurrentPortfolioValue();
        require(nav > 0, "E38");
        RangeOperations.RangeConfig memory cfg = rangeManager.config();
        uint256 userValue = Math.mulDiv(nav, shareAmount, totalSharesBefore);
        minValueUsd = Math.mulDiv(userValue, 10_000 - cfg.maxSlippageBps, 10_000);
        if (minValueUsd == 0) revert WithdrawalValueTooLow();
    }

    // audit V1 (M3-B-fix4, retour Codex/Slither) : _calculateSendAmount() SUPPRIMEE — fonction morte (aucun
    // appelant). Nettoyage surface d'audit.

    /**
     * @notice Finalise le retrait en mettant à jour l'état
     */
    function _finalizeWithdrawal(UserInfo storage user, uint256 shareAmount) private {
        // audit V1 (M3-B-fix) : modele accFeePerShare -> plus de time-weighted global a maintenir.
        _updateUserStateAfterWithdrawal(user, shareAmount);
        totalShares -= shareAmount;
    }

    /**
     * @notice Met à jour l'état utilisateur après un retrait. Les fees ont deja ete reglees par
     *         _updateUserFees(msg.sender) en amont du withdraw (dette = ancien_solde * acc).
     */
    function _updateUserStateAfterWithdrawal(UserInfo storage user, uint256 shareAmount) private {
        VaultAccountingLib.reduceUser(user,userFeeDebtToken0,userFeeDebtToken1,
            msg.sender,shareAmount,accFeePerShare0,accFeePerShare1);
    }

    // audit V1 (M3-B-fix4, retour Codex/Slither) : _collectAllFeesInternal() SUPPRIMEE — fonction morte (aucun
    // appelant) qui contenait ENCORE l'ancien pattern dangereux decreaseLiquidity(0) + try/catch collect (no-op
    // trompeur + collecte non fail-closed). La cristallisation reelle passe par rangeManager.collectFeesForVault()
    // (deposit & withdraw), deja fail-closed. On retire ce code mort pour eviter toute reintroduction future.

    // ===== FONCTIONS DE CONFIGURATION =====

    function updateCommissionRate(uint256 newRate) external onlyOwner nonReentrant {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(newRate >= 1000 && newRate <= 2000, "E14");
        uint256 oldRate = commissionRate;
        // Crystallize all fees already earned by the NFT while the old rate is still active.
        // The RangeManager is fail-closed: if collection fails, the rate remains unchanged.
        rangeManager.collectFeesForVault();
        commissionRate = newRate;
        emit CommissionRateUpdated(oldRate, newRate);
    }

    function updateTreasuryAddress(address newTreasury) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(newTreasury != address(0), "E17");
        address oldTreasury = treasuryAddress;
        treasuryAddress = newTreasury;
        emit TreasuryAddressUpdated(oldTreasury, newTreasury);
    }

    function setMinDepositUSD(uint256 _newMinimum) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(_newMinimum > 0 && (maxDepositUsd == 0 || _newMinimum <= maxDepositUsd), "E23");
        uint256 oldMinimum = minDepositUSD;
        minDepositUSD = _newMinimum;
        emit MinDepositUpdated(oldMinimum, _newMinimum);
    }

    function setMaxDepositUsd(uint256 _newMaximum) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(_newMaximum >= minDepositUSD && _newMaximum <= rangeManager.initMultiSwapTvl() * 1e9, "E18");
        uint256 oldMaximum = maxDepositUsd;
        maxDepositUsd = _newMaximum;
        emit MaxDepositUpdated(oldMaximum, _newMaximum);
    }

    /// @notice Age max du cache prix (s) accepte par processDepositPermissionless. Gouvernance.
    function setDepositMaxCacheAge(uint256 _maxAge) external onlyOwner {
        require(_maxAge >= 60 && _maxAge <= 86400, "E18");
        depositMaxCacheAge = _maxAge;
    }

    function setDepositRefundDelay(uint256 refundDelay) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(refundDelay >= 3600 && refundDelay <= 30 days, "E18");
        uint256 oldDelay = depositRefundDelay;
        depositRefundDelay = refundDelay;
        emit DepositRefundDelayUpdated(oldDelay, refundDelay);
    }

    /// @notice Atomically rotates the operational module and RangeManager identity, preserving the engine.

    function setBotModule(address _module) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(_module != address(0), "E19");
        address oldModule = botModule;
        botModule = _module;
        IRangeManagerExtended rm = IRangeManagerExtended(address(rangeManager));
        address engine = rm.strategyEngine();
        if (engine != address(0)) rm.setStrategyEngine(engine, _module);
        emit BotModuleUpdated(oldModule, _module);
    }

    /// @dev Emergency authority is separate from sealed installation; recovery fixes the beneficiary.
    function setEmergencySafe(address newSafe) external onlyOwner {
        require(!installationSealed, AutonomousCheck(0x9a247fa1));
        require(newSafe != address(0), "E19");
        emit EmergencySafeUpdated(emergencySafe, newSafe);
        emergencySafe = newSafe;
    }

    /// @notice Recover airdrops or erroneous direct transfers held by this Vault.

    ///      This function cannot access RangeManager balances, LP liquidity or pending user deposits.
    /// @param tokenAddr Token to rescue
    /// @param to Recipient address
    /// @param amount Amount to rescue
    function rescueToken(address tokenAddr, address to, uint256 amount) external nonReentrant {
        if (!ProtocolSafetyLib.recoveryAllowed(pauseController, emergencySafe, address(0), 0)) {
            revert OnlyEmergencySafe();
        }
        ProtocolSafetyLib.rescueVaultToken(treasuryAddress, tokenAddr, address(token0), address(token1), to, amount);
    }

    // ===== FONCTIONS DE RECUPERATION USER ET TOKENS PERDUS =====

    /**
     * @notice Recupere les fonds d'un utilisateur depuis RangeManager ou le Vault
     * @notice Precision : Les tokens de pool ne peuvent etre recuperes que par le depositaire
     * @param userAddress L'adresse de l'utilisateur a recuperer
     * @dev Les totaux pending et l'index utilisateur rendent ce chemin O(1), y compris avec une longue file.
     */
    function EmergencyRecoverUser(address userAddress) external nonReentrant accountingTransition {
        totalShares=VaultAccountingLib.recoverStandard(userInfo,userFeeDebtToken0,userFeeDebtToken1,hasPendingDeposit,
            _pendingQueue,VaultAccountingLib.Recovery(address(rangeManager),address(token0),address(token1),
                pauseController,emergencySafe,address(0),totalShares),userAddress);
    }

    /**
     * @notice - Burn le NFT en cas de problème sur la position
     * @dev Les fonds restent dans RangeManager apres le burn en attente d'un nouveau MINT
     */
    function EmergencyBurnPositions() external nonReentrant {
        if (!ProtocolSafetyLib.recoveryAllowed(pauseController, emergencySafe, address(0), 2)) {
            revert OnlyEmergencySafe();
        }

        // 1. Recuperer toutes les positions NFT
        uint256[] memory positions = rangeManager.getOwnerPositions();

        if (positions.length == 0) revert NoPositionToBurn();

        // 2. Pour chaque position, retirer la liquidite puis burn le NFT.
        //    Fail-closed : si un burn echoue, toute la transaction revert et aucun succes global trompeur
        //    n'est emis. Avec maxPositions=1 en production, ce chemin reste simple et lisible.
        for (uint256 i = 0; i < positions.length; i++) {
            uint256 tokenId = positions[i];

            IRangeManager(address(rangeManager)).emergencyBurnPosition(tokenId);
            emit PositionBurned(tokenId, msg.sender);
        }

        // 3. Les fonds restent dans RangeManager
        // Pas de transfert vers le vault ou la safe

        // 4. Conserver l'association avec les utilisateurs
        // Les userInfo restent intacts pour tracer qui a depose quoi

        emit AllPositionsBurned(positions.length, msg.sender);
    }
}

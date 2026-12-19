// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {KeeperWork} from "./KeeperWork.sol";
import "./StrategyStateLib.sol";
import "./VaultAccountingLib.sol";
import "./interfaces/ILiquidityRoutes.sol";
interface IRotationEngine { function invalidateOracleDecision() external; }
import {AutonomousRevenueLib} from "./AutonomousRevenueLib.sol";
import "./ProtocolAccountingLib.sol";
import "./AutonomousErrors.sol";
import "./ProtocolSafetyLib.sol";
import "./AutonomousPoolLib.sol";

import "openzeppelin-contracts/contracts/access/Ownable.sol";
import "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import "v3-core/contracts/interfaces/IUniswapV3Factory.sol";
import "v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import "v3-periphery/contracts/interfaces/ISwapRouter.sol";
import "./RangeOperations.sol";
import "./interfaces/IRangeStrategyEngine.sol";

interface ITreasury {
    function payKeeperBounty(address keeper) external;
}

interface IProtocolBotIdentity {
    function botAddress() external view returns (address);
}

interface IMultiUserVault {
    function getCurrentPortfolioValue() external view returns (uint256);
    function maxDepositUsd() external view returns (uint256);
    function startRebalance() external;
    function endRebalance() external;
    function isRebalancing() external view returns (bool);
}

/**
 * @title RangeManager
 * @notice Manages Uniswap V3 liquidity positions for the MultiUserVault
 * @dev OWNERSHIP MODEL: This contract intentionally uses Ownable pattern.
 *      Ownership is NOT a security risk here - it's a requirement:
 *      - Owner (MultiUserVault) installs sealed rules and relays bounded safety adjustments; executors perform recurring operations
 *      - safeAddress is only the emergency rescue address
 *      - Required for: oracle configuration, emergency recovery, protocol upgrades
 *      - Renouncing ownership would break critical vault operations
 *      Security scanners may flag this as a risk, but for DeFi vault contracts
 *      managing user funds, administrative control is essential, not optional.
 */

contract RangeManager is Ownable, ReentrancyGuard {
    function liquidityRoutes() external view returns (LiquidityRoutes memory) {
        // All sixteen fields are static ABI words, already sanitized by the storage-to-memory copy.
        // Returning the tuple directly avoids duplicating its encoder in this size-bounded contract.
        LiquidityRoutes memory result=_liquidityRoutes;
        assembly ("memory-safe") { return(result,512) }
    }
    function configureLiquidityRoutes(bytes calldata routes) external onlyVaultOwner {
        AutonomousPoolLib.requireInstallation(vault);
        VaultAccountingLib.configureLiquidityRoutes(_liquidityRoutes,routes);
    }
    function executeDirectLiquiditySwap(bool z,uint256 amount,uint256 minimum,uint8 route,bytes calldata data)
        external returns (uint256)
    {
        if (msg.sender != address(this)) revert E01();
        if (route == 0) return ProtocolAccountingLib.executeValidatedSwap(z,amount,minimum);
        return StrategyStateLib.executeLiquidityRoute(z,amount,minimum,route,data);
    }
    function executeRoutedSwap(bool z,uint256 amount,uint256 minimum,uint8 route,bytes calldata data)
        external onlyAuthorized nonReentrant returns (uint256)
    {
        _refreshAndRequireValid();
        return StrategyStateLib.executeValidatedRoutedSwap(z,amount,minimum,route,data);
    }

    function getOwnerPositions() public view returns (uint256[] memory positions) {
        positions = new uint256[](positionCount);
        for (uint256 i = 0; i < positionCount; i++) {
            positions[i] = indexToPosition[uint32(i)];
        }
    }

    function configureTolerance(uint16 _toleranceBps) external onlyVaultOwner {
        ProtocolSafetyLib.configureTolerance(config, vault, _toleranceBps);
    }

    function configureSlippage(uint24 _maxSlippageBps) external onlyVaultOwner {
        ProtocolSafetyLib.configureSlippage(config, _maxSlippageBps);
    }

    function _optimalSwapParams(int24 a, int24 b) private view returns (RangeOperations.OptimalSwapParams memory) {
        return ProtocolAccountingLib.optimalSwapParams(a, b);
    }

    /// @notice Linked source of the oracle/TWAP valuation shared by deposits and governance floor checks.
    function depositPriceLibrary() external pure returns (address) {
        return address(ProtocolAccountingLib);
    }

    function _updatePriceCacheInternal() external {
        require(msg.sender == address(this), "E39");
        ProtocolAccountingLib.updateRangeCache(
            priceCache, config, protectionConfig, _protectionOverride, token0PriceFeed, token1PriceFeed, pool
        );
    }

    function _addPosition(uint256 id) private {
        positionCount =
            ProtocolAccountingLib.addPosition(isOwnedPosition, positionIndex, indexToPosition, positionCount, id);
    }

    function _removePosition(uint256 id) private {
        positionCount =
            ProtocolAccountingLib.removePosition(isOwnedPosition, positionIndex, indexToPosition, positionCount, id);
    }

    function setOracleParams(uint16 _maxOracleDeviationBps, uint32 _maxAge0, uint32 _maxAge1) external onlyVaultOwner {
        ProtocolSafetyLib.configureOracleParams(protectionConfig, _maxOracleDeviationBps, _maxAge0, _maxAge1);
    }

    function _executeValidatedSwap(bool z, uint256 a, uint256 m) private returns (uint256) {
        return ProtocolAccountingLib.executeValidatedSwap(z, a, m);
    }

    using SafeERC20 for IERC20;
    using RangeOperations for *;

    error E01();
    error E03();
    error E04();
    error E06();
    error E07();
    error E13();
    error E15();
    error E16();
    error E19();
    error E20();
    error E21();
    error E40();
    error E94();
    error E99();

    uint256 private constant MAX_UINT128 = type(uint128).max;
    uint256 private constant MIN_REBALANCE_INTERVAL = 300;
    uint256 private constant MAIN_BOT_KEEPER_DELAY = 60;

    // ===== SYSTEME D'AUTORISATION DOUBLE =====
    address public safeAddress;
    mapping(address => bool) public authorizedExecutors;

    event SafeAddressSet(address indexed safe);
    event ExecutorAuthorized(address indexed executor, bool authorized);

    // ===== VARIABLES IMMUTABLE =====

    INonfungiblePositionManager public immutable positionManager;
    IUniswapV3Factory public immutable factory;
    IUniswapV3Pool public immutable pool;
    address public immutable token0;
    address public immutable token1;

    // ===== MULTI-USER VAULT INTEGRATION =====
    address public immutable vault;

    // ===== SWAP & TREASURY =====

    address public immutable swapBridgeToken;
    address public treasuryAddress;
    uint256 public initMultiSwapTvl;
    IRangeStrategyEngine public strategyEngine;
    address public protocolBotAddress;
    address private protocolBotOperator;

    // ===== VARIABLES D'ETAT (utilisant les structs de la library) =====

    RangeOperations.RangeConfig public config;
    RangeOperations.ProtectionConfig public protectionConfig;
    RangeOperations.PriceCache public priceCache;

    // ===== ORACLES =====

    AggregatorV3Interface private token0PriceFeed;
    AggregatorV3Interface private token1PriceFeed;

    // ===== GESTION POSITIONS =====

    uint32 private positionCount;
    mapping(uint256 => uint32) private positionIndex;
    mapping(uint32 => uint256) private indexToPosition;
    mapping(uint256 => bool) private isOwnedPosition;

    address public immutable pauseController;
    ProtocolSafetyLib.ProtectionOverrideState private _protectionOverride;

    function protectionOverrideUntil() external view returns (uint64) {
        return _protectionOverride.until;
    }

    function nextProtectionOverrideAt() external view returns (uint64) {
        return _protectionOverride.nextAt;
    }

    function _effectiveMev() private view returns (bool) {
        return
            block.timestamp < _protectionOverride.until
                ? _protectionOverride.mev
                : protectionConfig.mevProtectionEnabled;
    }

    function effectiveProtections() external view returns (bool twap, bool mev, uint16 ticks) {
        if (block.timestamp < _protectionOverride.until) {
            return (_protectionOverride.twap, _protectionOverride.mev, _protectionOverride.ticks);
        }
        return (
            protectionConfig.sandwichDetectionEnabled,
            protectionConfig.mevProtectionEnabled,
            protectionConfig.maxTwapDeviationTicks
        );
    }

    function transferOwnership(address) public pure override {
        revert E01(); // Ownership is permanently bound to the installed Vault.
    }
    // ===== EVENTS =====

    event PositionCreated(
        uint256 indexed tokenId, int24 tickLower, int24 tickUpper, uint128 totalValueUSD, string rangeMode
    );

    event TokenWithdrawn(address indexed token, uint256 amount, string reason);
    event PriceCacheUpdated(uint128 price0, uint128 price1, int24 poolTick);
    event ToleranceUpdated(uint16 oldToleranceBps, uint16 newToleranceBps);
    event TreasuryAddressUpdated(address indexed oldTreasury, address indexed newTreasury); // audit LOW-5
    event InitMultiSwapTvlUpdated(uint256 oldValue, uint256 newValue);
    event LiquidityAdded(uint256 indexed tokenId, uint256 amount0, uint256 amount1, uint128 liquidity);
    event StrategyEngineSet(address indexed strategyEngine, address indexed protocolBot);

    // ===== NOUVEAUX MODIFIERS =====

    /**
     * @dev Droits operationnels uniquement: bot module / executors peuvent maintenir la position,
     * mais les reglages de gouvernance passent par onlyVaultOwner.
     */
    modifier onlyAuthorized() {
        if (!(msg.sender == owner() || authorizedExecutors[msg.sender])) revert E99();
        _;
    }

    /**
     * @dev Modifier strictement pour le owner (MultiUserVault)
     * Utilise pour les fonctions de gestion des autorisations
     */
    modifier onlyVaultOwner() {
        if (msg.sender != owner()) revert E01();
        _;
    }

    modifier operationalChecks() {
        // Failure counters are informational only: state changes made before a revert are rolled back by the EVM.
        // Liveness must rely on the bot/module watchdog, oracle/deviation checks and Safe intervention.
        if (_effectiveMev()) {
            if (block.timestamp - config.lastRebalanceTime < MIN_REBALANCE_INTERVAL) revert E03();
        }
        if (!config.oraclesConfigured) revert E04();
        _;
    }

    modifier maxPositionsCheck() {
        if (positionCount >= config.maxPositions) revert E06();
        _;
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert E07();
        _;
    }

    modifier onlyVaultOrAuthorized() {
        if (!(msg.sender == address(this) || msg.sender == vault || msg.sender == owner()
                    || authorizedExecutors[msg.sender])) revert E94();
        _;
    }

    // ===== CONSTRUCTOR =====

    constructor(
        address _vault,
        address _pauseController,
        address _positionManager,
        address _factory,
        address _token0,
        address _token1,
        uint24 _fee,
        uint8 _token0Decimals,
        uint8 _token1Decimals,
        address _swapRouter,
        address _swapBridgeToken,
        address _treasuryAddress,
        uint256 _initMultiSwapTvl
    ) {
        require(_vault != address(0), "E09");
        require(_pauseController != address(0), "E09");
        pauseController = _pauseController;
        vault = _vault;

        require(
            _positionManager != address(0) && _factory != address(0) && _token0 != address(0) && _token1 != address(0)
                && _token0 != _token1 && _token0 < _token1,
            "E10"
        );

        require(_initMultiSwapTvl > 0 && _initMultiSwapTvl <= 1_000_000, "E97");

        positionManager = INonfungiblePositionManager(_positionManager);
        factory = IUniswapV3Factory(_factory);
        token0 = _token0;
        token1 = _token1;

        address poolAddress = IUniswapV3Factory(_factory).getPool(_token0, _token1, _fee);
        require(poolAddress != address(0), "E11");
        pool = IUniswapV3Pool(poolAddress);

        config = RangeOperations.RangeConfig({
            fee: _fee,
            token0Decimals: _token0Decimals,
            token1Decimals: _token1Decimals,
            toleranceBps: 50, //0,50% en basis points
            maxSlippageBps: 100, //1% en basis points
            lastRebalanceTime: 0,
            oraclesConfigured: false,
            maxPositions: 1
        });

        protectionConfig = RangeOperations.ProtectionConfig({
            sandwichDetectionEnabled: false,
            mevProtectionEnabled: true,
            maxTwapDeviationTicks: 50,
            maxOracleDeviationBps: 100,
            maxAge0: 3600, // âge maximal par défaut : 1h, cohérent avec les autres profils
            maxAge1: 3600
        });

        // Swap & Treasury config
        require(_swapRouter != address(0), "E51");
        require(_swapBridgeToken != address(0) && _swapBridgeToken != _token0 && _swapBridgeToken != _token1, "E51");
        require(_treasuryAddress != address(0), "E98");
        swapRouter = ISwapRouter(_swapRouter);
        swapBridgeToken = _swapBridgeToken;
        treasuryAddress = _treasuryAddress;
        initMultiSwapTvl = _initMultiSwapTvl;

        // Router allowances are scoped to a single swap.



        _transferOwnership(_vault);
    }

    // ===== FONCTIONS DE GESTION DES AUTORISATIONS =====

    /**
     * @notice Configure l'adresse de la Safe
     * @dev Appelable par le Vault pendant son installation, avant le scellement.
     * @param _safe L'adresse de la Safe
     */
    function setSafeAddress(address _safe) external onlyVaultOwner {
        AutonomousPoolLib.requireInstallation(vault);
        if (_safe == address(0)) revert E13();
        safeAddress = _safe;
        emit SafeAddressSet(_safe);
    }

    /**
     * @notice Autorise ou rEvoque un exEcuteur
     * @dev Installation-only through the Vault relay.
     * @param _executor L'adresse a autoriser/rEvoquer
     * @param _authorized True pour autoriser, false pour revoquer
     * @dev SECURITY NOTE: safeAddress n'a pas de droits de configuration ici. Il sert uniquement au rescueToken().
     *      Operational authorisations are installed through the Vault and cannot change after sealing.
     */
    function setAuthorizedExecutor(address _executor, bool _authorized) external {
        AutonomousPoolLib.requireInstallation(vault);
        if (_executor == address(0)) revert E15();
        if (msg.sender != owner()) revert E16();
        _setExecutor(_executor, _authorized);
        emit ExecutorAuthorized(_executor, _authorized);
    }

    function _setExecutor(address executor, bool authorized) private {
        if (authorizedExecutors[executor] == authorized) return;
        authorizedExecutors[executor] = authorized;
        if (authorized) ++authorizedExecutorCount;
        else --authorizedExecutorCount;
    }

    /// @notice Returns whether `caller` belongs to the protocol-operated execution path.
    /// @dev RangeStrategyEngine uses this view to enforce the community keeper priority window on-chain.
    function isProtocolBotCaller(address caller) public view returns (bool) {
        return caller != address(0)
            && (caller == protocolBotAddress
                || caller == safeAddress
                || authorizedExecutors[caller]
                || (protocolBotAddress != address(0) && caller == IProtocolBotIdentity(protocolBotAddress).botAddress()));
    }

    // ===== FONCTIONS DE CONFIGURATION (gouvernance via Vault owner) =====

    /// @notice Binds the immutable engine; the installed module supplies the current operational signer.
    function setStrategyEngine(address engine, address protocolBot) external onlyVaultOwner {
        AutonomousPoolLib.requireInstallation(vault);
        if (address(strategyEngine) != address(0) && engine != address(strategyEngine)) revert E40();
        address botOperator = ProtocolSafetyLib.validateEngine(
            engine, protocolBot, address(pool), address(0), false
        );
        _setExecutor(protocolBotAddress, false);
        _setExecutor(protocolBotOperator, false);
        _setExecutor(protocolBot, true);
        strategyEngine = IRangeStrategyEngine(engine);
        protocolBotAddress = protocolBot;
        protocolBotOperator = botOperator;
        emit StrategyEngineSet(engine, protocolBot);
    }

    function configureProtections(bool twap, bool mev, uint16 ticks) external onlyVaultOwner {
        ProtocolSafetyLib.configureProtections(protectionConfig, _protectionOverride, vault, twap, mev, ticks);
    }

    /// @notice (audit V1 — V3-M1) Paramètres oracle : seuil de déviation pool/oracle + heartbeats par feed.

    ///      désactivé : la NAV oracle du BotModule utilise le sqrt spot borné comme seed. Heartbeats 1h-48h.

    /**
     * @notice Configure les oracles de prix Chainlink
     * @dev SECURITY: gouvernance via Vault owner. Le bot ne whitelist pas cette fonction.
     */
    // SÉCURITÉ (audit V1) : configurePriceFeeds REPOINTE les oracles Chainlink. C'est une opération de
    // GOUVERNANCE rare et sensible (un mauvais feed empoisonne tous les prix) -> retiree du SecureBotModule
    // (une clé bot compromise ne peut plus repointer). Le rafraîchissement
    // courant du cache (avant chaque tx) se fait via refreshPriceCache() ci-dessous, qui NE change aucune
    // adresse.
    /// @notice Fixed USD oracle bindings for independent installation verification.
    function oracleFeeds() external view returns (address feed0, address feed1) {
        return (address(token0PriceFeed), address(token1PriceFeed));
    }

    function configurePriceFeeds(
        address _token0PriceFeed,
        address _token1PriceFeed,
        address _nativePriceFeedForBatchCheck
    ) external onlyVaultOwner {
        AutonomousPoolLib.requireInstallation(vault);
        require(
            _token0PriceFeed != address(0) && _token1PriceFeed != address(0)
                && _nativePriceFeedForBatchCheck != address(0),
            "E23"
        );

        token0PriceFeed = AggregatorV3Interface(_token0PriceFeed);
        token1PriceFeed = AggregatorV3Interface(_token1PriceFeed);

        _updatePriceCache();
        require(priceCache.valid, "E38");

        config.oraclesConfigured = true;
    }

    /// @notice Rafraîchit le cache de prix (lit les feeds Chainlink déjà configurés). NE modifie AUCUNE
    ///         adresse d'oracle — sûr en permissionless : l'appelant paie le gas et ne choisit aucun paramètre.
    /// @dev audit V1 — V3-H1 : le MultiUserVault l'appelle AVANT chaque mint/withdraw pour que le cache reflète
    ///      slot0+oracle LIVE. Ouvert aussi aux keepers/users pour éviter qu'un cache stale bloque l'action
    ///      suivante. Miroir exact de la pool DN.
    function refreshPriceCache() external {
        _updatePriceCache();
    }

    // ===== FONCTIONS PRINCIPALES (modifiees avec onlyAuthorized) =====

    function mintInitialPosition()
        external
        onlyAuthorized
        nonReentrant
        operationalChecks
        maxPositionsCheck
        returns (uint256 tokenId, uint128 liquidity)
    {
        AutonomousPoolLib.requireOperating(pauseController);
        require(config.oraclesConfigured, "E26");
        // Normal initial mint comes from the Vault. The only direct module exception is Safe recovery of a
        // progressive cycle after its NFT was burned: the Vault must still be locked and no position may exist.
        bool progressiveRecovery = msg.sender == protocolBotAddress && IMultiUserVault(vault).isRebalancing();
        require(msg.sender == vault || progressiveRecovery, "E99");
        if (progressiveRecovery) require(positionCount == 0, "E90");
        _refreshAndRequireValid();
        IRangeStrategyEngine.Decision memory decision = _validatedStrategyDecision();
        require(decision.reason == IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED, "E90");

        try this._mintInternal(decision.targetTickLower, decision.targetTickUpper) returns (
            uint256 _tokenId, uint128 _liquidity
        ) {
            return (_tokenId, _liquidity);
        } catch (bytes memory reason) {
            if (reason.length > 0) {
                assembly {
                    revert(add(32, reason), mload(reason))
                }
            } else {
                revert("E27");
            }
        }
    }

    // Le chemin recurrent est adaptatif: rebalance() reste atomique sous le cap; le SecureBotModule
    // orchestre un etat progressif reprenable au-dessus, sans exposer les anciennes jambes manuelles.

    /**
     * @notice Internal mint function - callable only via try/catch from this contract
     * @dev SECURITY NOTE: This function uses `external` visibility with `msg.sender == address(this)`
     *      check intentionally. This is a standard Solidity pattern for try/catch error handling.
     *      In Solidity, try/catch only works with external calls, so to catch errors from internal
     *      logic, we must:
     *      1. Make the function external
     *      2. Call it via `this._mintInternal()` (external call to self)
     *      3. Protect with `require(msg.sender == address(this))` to prevent external exploitation
     *      This is NOT a security vulnerability - it's a design pattern. The only entry point is
     *      mintInitialPosition() which is protected by onlyAuthorized modifier.
     * @return tokenId The ID of the newly minted position
     * @return liquidity The amount of liquidity minted
     */
    function _mintInternal(int24 tickLower, int24 tickUpper) external returns (uint256 tokenId, uint128 liquidity) {
        require(msg.sender == address(this), "E29"); // Self-call only - see NatSpec above

        // audit V1 (V3-H2) : refresh + barrière déviation/staleness AVANT de minter (cohérent DN). Cache invalidé
        // si le pool diverge de l'oracle => on refuse de poser de la liquidité sur un prix manipulé.
        _refreshAndRequireValid();
        strategyEngine.validateMintRange(tickLower, tickUpper, priceCache.poolTick);

        // PAS DE SWAP ICI - les swaps sont faits via executeSwap (multi-swap) avant d'appeler cette fonction

        // Minter la nouvelle position avec les balances actuelles
        (tokenId, liquidity) = RangeOperations.mintNewPosition(
            token0, token1, config, tickLower, tickUpper, positionManager, priceCache.poolSqrtPriceX96, address(this)
        );

        _addPosition(tokenId);

        uint256 totalValueUSD = _getCurrentPortfolioValue();
        config.lastRebalanceTime = uint64(block.timestamp);

        emit PositionCreated(tokenId, tickLower, tickUpper, _safeUint128(totalValueUSD), "m");

        return (tokenId, liquidity);
    }

    /**
     * @notice Retire de la liquidite pour un withdraw utilisateur
     * @dev Pas de commission ici : les fees sont deja commissionnees par collectFeesForVault()
     *      appele dans _handleUnclaimedFeesOnWithdraw() du Vault avant ce call.
     */
    function removeLiquidityForWithdraw(uint256 tokenId, uint128 liquidityToRemove) external onlyVault nonReentrant {
        if (liquidityToRemove > 0) {
            // Le Vault a rafraichi le cache dans cette meme transaction. Un retrait peut continuer
            // pendant une divergence uniquement avec deux prix oracle frais; le Vault impose ensuite
            // un plancher USD sur les montants effectivement recuperes.
            require(priceCache.timestamp == block.timestamp, "E38");
            RangeOperations.decreaseLiquidityPartialCore(
                tokenId, liquidityToRemove, positionManager, pool, config.maxSlippageBps, address(this)
            );
            emit TokenWithdrawn(token0, 0, "w");
        }
    }

    /**
     * @notice Transfere les tokens pour un withdraw utilisateur
     */
    function transferTokensForWithdraw(uint256 amount0Requested, uint256 amount1Requested, address recipient)
        external
        onlyVault
        returns (uint256 amount0Sent, uint256 amount1Sent)
    {
        uint256 balance0 = IERC20(token0).balanceOf(address(this));
        uint256 balance1 = IERC20(token1).balanceOf(address(this));
        amount0Sent = balance0 >= amount0Requested ? amount0Requested : balance0;
        amount1Sent = balance1 >= amount1Requested ? amount1Requested : balance1;
        if (amount0Sent > 0) {
            IERC20(token0).safeTransfer(recipient, amount0Sent);
            emit TokenWithdrawn(token0, amount0Sent, "u");
        }
        if (amount1Sent > 0) {
            IERC20(token1).safeTransfer(recipient, amount1Sent);
            emit TokenWithdrawn(token1, amount1Sent, "u");
        }
    }

    /**
     * @notice Collecte les fees accumulées dans la position NFT et les envoie au vault
     * @dev Appelée par le vault avant un withdraw pour que l'utilisateur récupère ses pending fees
     * @return fees0 Montant de token0 collecté
     * @return fees1 Montant de token1 collecté
     */
    function collectFeesForVault() external onlyVault returns (uint256 fees0, uint256 fees1) {
        uint256[] memory positions = getOwnerPositions();
        if (positions.length == 0) return (0, 0);

        return _collectFeesForVault(positions[0]);
    }

    function _collectFeesForVault(uint256 tokenId) private returns (uint256 fees0, uint256 fees1) {
        (fees0, fees1) = RangeOperations.collectFeesForVaultCore(
            tokenId, token0, token1, address(this), treasuryAddress, vault, positionManager
        );
        if (fees0 > 0 || fees1 > 0) emit FeesCollectedForVault(fees0, fees1);
    }

    event FeesCollectedForVault(uint256 fees0, uint256 fees1);

    /**
     * @notice Ajoute de la liquidite a la position existante
     * @dev Les swaps doivent etre faits AVANT via executeSwap (multi-swap) par le bot
     *      Cette fonction ajoute simplement la liquidite avec les balances actuelles
     */
    function addLiquidityToPosition() external onlyVaultOrAuthorized nonReentrant {
        AutonomousPoolLib.requireOperating(pauseController);
        // audit V1 (V3-H2) : barrière déviation/staleness avant d'ajouter de la liquidité (composition LP
        // sensible au prix du pool). Cache invalidé si le pool diverge de l'oracle => on refuse. Cohérent DN.
        uint256 tokenId = _refreshAndFirstPosition();
        require(!RangeOperations.isPositionOutOfRange(tokenId, positionManager, priceCache), "E32");

        // Déléguer à la library SANS SWAP (les swaps sont faits avant via executeSwap)
        (uint128 liquidity, uint256 amount0Added, uint256 amount1Added) = RangeOperations.addLiquidityWithoutSwap(
            token0, token1, tokenId, positionManager, priceCache.poolSqrtPriceX96, config.maxSlippageBps, address(this)
        );

        emit LiquidityAdded(tokenId, amount0Added, amount1Added, liquidity);
    }

    // ===== FONCTIONS DE CONSULTATION =====

    /**
     * @notice Fonction publique pour calculer les target ticks (appelable par le bot)
     * @dev Utilise le cache prix interne mis a jour
     * @return tickLower Le tick inferieur calcule
     * @return tickUpper Le tick superieur calcule
     */
    function calculateTargetTicks() external view returns (int24 tickLower, int24 tickUpper) {
        _requireOperational();
        IRangeStrategyEngine.Decision memory decision = _validatedStrategyDecision();
        tickLower = decision.targetTickLower;
        tickUpper = decision.targetTickUpper;
        require(tickLower < priceCache.poolTick && tickUpper > priceCache.poolTick, "E90");
    }

    /**
     * @notice Fonction publique pour verifier si une position est out of range
     * @param tokenId L'ID de la position a verifier
     * @return bool True si la position est hors du range
     */
    function isPositionOutOfRange(uint256 tokenId) external view returns (bool) {
        // Verifier que le cache est valide
        if (!priceCache.valid) {
            return false;
        }

        // Utiliser la library avec le cache interne
        return RangeOperations.isPositionOutOfRange(tokenId, positionManager, priceCache);
    }

    /**
     * @notice Fonction helper pour obtenir les details d'une position
     * @param tokenId L'ID de la position
     * @return inRange Si la position est dans le range
     * @return tickLower Le tick inferieur de la position
     * @return tickUpper Le tick superieur de la position
     * @return liquidity La liquidite de la position
     * @return currentTick Le tick actuel de la pool
     */
    function getPositionDetails(uint256 tokenId)
        external
        view
        returns (bool inRange, int24 tickLower, int24 tickUpper, uint128 liquidity, int24 currentTick)
    {
        // Déporté en library (audit V1 — cohérence avec le DN + gain bytecode).
        return RangeOperations.getPositionDetails(positionManager, priceCache, tokenId);
    }

    function getCurrentBalances() external view returns (uint256 balance0,uint256 balance1) {
        return VaultAccountingLib.currentRangeBalances();
    }

    function isSystemOperational() external view returns (bool) {
        return config.oraclesConfigured && priceCache.valid;
    }

    /**
     * @notice Calcule les parametres optimaux pour le swap avant mint/rebalance
     * @dev Delegue le calcul a la library RangeOperations
     */
    function getOptimalSwapParams() external view returns (RangeOperations.OptimalSwapParams memory) {
        _requireOperational();
        IRangeStrategyEngine.Decision memory decision = _validatedStrategyDecision();
        return _optimalSwapParams(decision.targetTickLower, decision.targetTickUpper);
    }

    function validateDepositSwapPlan(
        uint256 depositAmount0,
        uint256 depositAmount1,
        uint256[] calldata swapAmountsIn,
        uint256[] calldata minAmountsOut,
        address tokenIn,
        address tokenOut
    ) external view onlyVault {
        ProtocolSafetyLib.validateDeposit(
            depositAmount0, depositAmount1, swapAmountsIn, minAmountsOut, tokenIn, tokenOut
        );
    }

    // ===== FONCTIONS INTERNES =====

    function _validatedStrategyDecision() private view returns (IRangeStrategyEngine.Decision memory) {
        return ProtocolSafetyLib.currentDecision(address(strategyEngine));
    }

    /// @dev (audit V1 — V3-H2) Refresh + barrière déviation/staleness mutualisée. updatePriceCache invalide le
    ///      cache si le pool diverge de l'oracle ou si un feed est stale ; on revert alors avant toute action LP.
    function _refreshAndRequireValid() private {
        _updatePriceCache();
        require(priceCache.valid, "E38");
    }

    /// @dev (audit V1 — V3-H2) Prologue mutualisé add/decrease : refresh+barrière déviation puis 1ère position.
    function _refreshAndFirstPosition() private returns (uint256) {
        _refreshAndRequireValid();
        uint256[] memory positions = getOwnerPositions();
        require(positions.length > 0, "E35");
        return positions[0];
    }

    /// @dev Garde mutualisée : oracles configurés + cache valide (factorisée pour le bytecode).
    function _requireOperational() private view {
        require(config.oraclesConfigured, "E37");
        require(priceCache.valid, "E38");
    }

    /// @dev Pays le bounty de rebalance sans jamais bloquer l'action principale.
    function _payBounty(address keeper) private {
        KeeperWork.record(vault, keeper);
        if (treasuryAddress == address(0)) return;
        try ITreasury(treasuryAddress).payKeeperBounty(keeper) {} catch {}
    }

    function _updatePriceCache() private {
        if (address(token0PriceFeed) == address(0) || address(token1PriceFeed) == address(0)) {
            delete priceCache;
            return;
        }
        // SIMPLIFIÉ (audit V1 — gain bytecode, cohérence DN) : le pré-check try/catch latestRoundData +
        // price<=0 était REDONDANT avec ProtocolAccountingLib.updatePriceCache. Un seul try/catch suffit.
        try this._updatePriceCacheInternal() {
            emit PriceCacheUpdated(priceCache.price0, priceCache.price1, priceCache.poolTick);
        } catch {
            // Never retain a same-block timestamp from an earlier refresh when a feed is now unreadable.
            // Only updatePriceCache()'s explicit market-divergence branch may preserve fresh oracle values.
            delete priceCache;
        }
    }



    function _getCurrentPortfolioValue() private view returns (uint256) {
        return IMultiUserVault(vault).getCurrentPortfolioValue();
    }

    function _safeUint128(uint256 value) private pure returns (uint128) {
        require(value <= MAX_UINT128, "E40");
        return uint128(value);
    }

    /**
     * @notice Fonction d'urgence pour retirer des fonds pour un utilisateur
     * @dev Appelee uniquement par le Vault en cas d'urgence
     * @param amount0Requested Montant de token0 demande
     * @param amount1Requested Montant de token1 demande
     * @param recipient L'adresse qui recevra les tokens
     * @return amount0Sent Montant de token0 effectivement envoye
     * @return amount1Sent Montant de token1 effectivement envoye
     */
    function emergencyWithdrawForUser(uint256 amount0Requested, uint256 amount1Requested, address recipient)
        external
        onlyVault
        nonReentrant
        returns (uint256 amount0Sent, uint256 amount1Sent)
    {
        require(recipient != address(0), "E41");
        (amount0Sent, amount1Sent) = AutonomousRevenueLib.emergencyWithdrawCore(
            token0, token1, amount0Requested, amount1Requested, recipient, address(this)
        );
        emit EmergencyWithdraw(recipient, amount0Sent, amount1Sent, msg.sender);
        return (amount0Sent, amount1Sent);
    }

    // Event pour emergencyWithdrawForUser
    event EmergencyWithdraw(address indexed recipient, uint256 amount0, uint256 amount1, address indexed initiator);

    event TokenRescued(address indexed token, address indexed to, uint256 amount);

    /**
     * @notice Recover ERC-20 tokens accidentally sent to this contract.
     * @dev Incident-only Safe recovery. Pool tokens (token0/token1) are excluded
     *      to avoid interfering with rebalance flows; use the Vault path for those.
     */
    function rescueToken(address tokenAddr, address to, uint256 amount) external {
        ProtocolSafetyLib.rescueRangeToken(owner(), safeAddress, token0, token1, tokenAddr, to, amount);
    }

    /**
     * @notice Burn une position NFT apres avoir retire toute la liquidite
     * @dev Appelee par le Vault ou les adresses autorisees (pour multi-swap)
     *      Collecte les fees et les transfère au vault (comme rebalancePosition)
     * @param tokenId L'ID de la position a burn
     */
    function burnPosition(uint256 tokenId) external onlyVaultOrAuthorized nonReentrant {
        _refreshAndRequireValid();
        _burnTrackedPosition(tokenId);
    }

    /// @notice Removes all liquidity and burns one tracked NFT during Safe-led recovery.
    /// @dev Vault-only and intentionally independent from Chainlink/TWAP availability. No swap is performed;
    ///      the position principal and collected fees remain in this RangeManager for user recovery.
    function emergencyBurnPosition(uint256 tokenId) external onlyVault nonReentrant {
        _burnTrackedPosition(tokenId);
    }

    function _burnTrackedPosition(uint256 tokenId) private {
        require(isOwnedPosition[tokenId], "E42");
        (uint128 liquidity, uint256 fees0, uint256 fees1) = RangeOperations.burnPositionCore(
            tokenId, token0, token1, address(this), treasuryAddress, vault, positionManager, pool, config.maxSlippageBps
        );

        _removePosition(tokenId);
        emit PositionBurned(tokenId, liquidity, fees0, fees1);
    }

    // Event pour burnPosition
    event PositionBurned(
        uint256 indexed tokenId, uint128 liquidityBurned, uint256 fees0Collected, uint256 fees1Collected
    );

    /**
     * @notice Execute a swap via Uniswap V3
     * @notice Execute a swap via Uniswap V3 SwapRouter
     * @param tokenIn Source token address
     * @param tokenOut Destination token address
     * @param amountIn Amount to swap
     * @param minAmountOut Minimum output (slippage protection)
     * @return amountOut Actual amount received
     */
    function executeSwap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut)
        external
        onlyAuthorized
        nonReentrant
        returns (uint256 amountOut)
    {
        require((tokenIn == token0 && tokenOut == token1) || (tokenIn == token1 && tokenOut == token0), "E43");
        // SÉCURITÉ (audit V1 — High) : executeSwap est appelable par le bot via le module. Sans plancher,
        // une clé bot compromise pourrait burn la position puis swapper avec minAmountOut=0 et capter la
        // perte par sandwich. Check déviation + plancher oracle (déporté en lib pour le bytecode). Cache
        // rafraîchi avant pour un prix courant (la barrière déviation est intégrée au refresh — V3).
        _refreshAndRequireValid();
        return _executeValidatedSwap(tokenIn == token0, amountIn, minAmountOut);
    }

    /// @notice One state-machine step for a resumable high-TVL rebalance.
    /// @dev step 0 validates and burns; step 2 validates the final remainder, remints and unlocks.
    function progressiveRebalance(
        uint8 step,
        bytes32 expectedDecisionHash,
        int24 tickLower,
        int24 tickUpper,
        uint256 amountIn,
        uint256 minAmountOut,
        address keeper
    ) external onlyAuthorized nonReentrant returns (int24 lower, int24 upper) {
        AutonomousPoolLib.requireOperating(pauseController);
        _refreshAndRequireValid();
        if (step == 0) {
            IRangeStrategyEngine.Decision memory decision = _validatedRebalanceDecision(expectedDecisionHash, keeper);
            uint256 tokenId = indexToPosition[0];
            _collectFeesForVault(tokenId);
            strategyEngine.recordExecution(decision.decisionHash, decision.action, keeper);
            IMultiUserVault(vault).startRebalance();
            _burnTrackedPosition(tokenId);
            return (decision.targetTickLower, decision.targetTickUpper);
        }
        require(positionCount == 0 && IMultiUserVault(vault).isRebalancing(), "E90");
        RangeOperations.OptimalSwapParams memory plan = _optimalSwapParams(tickLower, tickUpper);
        require(step == 2, "E90");
        ProtocolSafetyLib.requireSubmittedSwapPlan(
            plan.swapNeeded ? plan.amountIn : 0, plan.zeroForOne, plan.zeroForOne, amountIn, config.toleranceBps
        );
        if (amountIn > 0) _executeValidatedSwap(plan.zeroForOne, amountIn, minAmountOut);
        this._mintInternal(tickLower, tickUpper);
        IMultiUserVault(vault).endRebalance();
        _payBounty(keeper);
        return (tickLower, tickUpper);
    }

    /// @notice Atomic rebalance: burn, at most one bounded swap, mint and pay keeper bounty. Permissionless.
    /// @dev A larger canonical swap must use the resumable SecureBotModule path. Pass empty arrays if no swap is needed.
    ///      Intentionally keeps the position-maintenance path open when PauseController blocks user flows:
    ///      live oracle/deviation checks, the validated strategy decision, oracle minOuts, swap caps and the vault
    ///      lock guard remain active.
    /// @param swapAmountsIn Amounts to swap per chunk (must match minAmountsOut length)
    /// @param minAmountsOut Minimum swap outputs per chunk (slippage protection)
    /// @param tokenIn Source token for all swaps
    /// @param tokenOut Destination token for all swaps
    function rebalance(
        bytes32 expectedDecisionHash,
        uint256[] calldata swapAmountsIn,
        uint256[] calldata minAmountsOut,
        address tokenIn,
        address tokenOut
    ) external nonReentrant {
        AutonomousPoolLib.requireOperating(pauseController);
        require(swapAmountsIn.length == minAmountsOut.length, "E90");
        // SÉCURITÉ (audit V1 — High 2 / V3-H2) : rafraîchir le cache AVANT de valider les minOuts. La barrière
        // de déviation pool/oracle est INTÉGRÉE au refresh (updatePriceCache invalide le cache si divergence) :
        // le require(priceCache.valid) ci-dessous la rend INCONDITIONNELLE, y compris dans le cas n==0 (rebalance
        // sans swap) qui auparavant n'était pas couvert. validateMinOutsAgainstOracle reste appelée pour les
        // swaps (plancher minOut), mais ne dépend plus de la présence de swaps pour la déviation. Cohérent DN.
        _refreshAndRequireValid();

        IRangeStrategyEngine.Decision memory decision = _validatedRebalanceDecision(expectedDecisionHash, msg.sender);
        uint256 tokenId = indexToPosition[0];

        // Crystallise les fees avant de figer le plan. Toute la sequence reste atomique : une validation,
        // un swap ou un mint qui revert annule aussi collect, commission et accounting Vault.
        _collectFeesForVault(tokenId);
        bool tokenInIsToken0 = ProtocolAccountingLib.validateAtomicSwap(
            decision.targetTickLower,decision.targetTickUpper,swapAmountsIn,minAmountsOut,tokenIn,tokenOut
        );
        strategyEngine.recordExecution(decision.decisionHash, decision.action, msg.sender);

        // 1. Lock vault
        IMultiUserVault(vault).startRebalance();

        // 2. Burn existing position if any
        if (tokenId > 0) {
            _burnTrackedPosition(tokenId);
        }

        if (swapAmountsIn.length > 0 && swapAmountsIn[0] > 0)
            _executeValidatedSwap(tokenInIsToken0,swapAmountsIn[0],minAmountsOut[0]);

        // 4. Mint new position
        this._mintInternal(decision.targetTickLower, decision.targetTickUpper);

        // 5. Unlock vault
        IMultiUserVault(vault).endRebalance();

        // 6. Pay keeper bounty (silent - don't revert if bounty fails)
        _payBounty(msg.sender);
    }

    function _validatedRebalanceDecision(bytes32 expectedDecisionHash, address keeper)
        private
        view
        returns (IRangeStrategyEngine.Decision memory decision)
    {
        if (_effectiveMev()) require(block.timestamp - config.lastRebalanceTime >= MIN_REBALANCE_INTERVAL, "E03");
        require(positionCount == 1, "E90");
        return ProtocolSafetyLib.validateDecision(
            address(strategyEngine),
            expectedDecisionHash,
            isProtocolBotCaller(keeper),
            uint8(IRangeStrategyEngine.Action.RANGE_REBALANCE)
        );
    }

    /// @dev Bounds one swap to roughly config.maxSlippageBps of price movement from the validated live pool price.
    function _swapSqrtPriceLimit(bool zeroForOne) private view returns (uint160) {
        return RangeOperations.boundedSwapSqrtPriceLimit(priceCache.poolSqrtPriceX96, config.maxSlippageBps, zeroForOne);
    }

    // ===== ADMIN SETTERS =====

    function setInitMultiSwapTvl(uint256 _initMultiSwapTvl) external onlyVaultOwner {
        AutonomousPoolLib.requireInstallation(vault);
        require(_initMultiSwapTvl > 0 && _initMultiSwapTvl <= 1_000_000, "E97");
        require(IMultiUserVault(vault).maxDepositUsd() <= _initMultiSwapTvl * 1e9, "E97");
        emit InitMultiSwapTvlUpdated(initMultiSwapTvl, _initMultiSwapTvl);
        initMultiSwapTvl = _initMultiSwapTvl;
    }

    function setTreasuryAddress(address _treasuryAddress) external onlyVaultOwner {
        AutonomousPoolLib.requireInstallation(vault);
        require(_treasuryAddress != address(0), "E98"); // audit LOW : garde address(0)
        emit TreasuryAddressUpdated(treasuryAddress, _treasuryAddress); // audit LOW-5 : observabilité
        treasuryAddress = _treasuryAddress;
    }

    // ===== EVENTS =====

    event SwapExecuted(address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut);
    // Appended configuration: preserve all pre-existing storage positions.
    LiquidityRoutes private _liquidityRoutes;
    function applyReviewedDependency(uint8 role, address replacement, bytes calldata routes) external nonReentrant {
        if (msg.sender != pauseController || replacement.code.length == 0) revert E13();
        if (role < 2) {
            if (role == 0) token0PriceFeed = AggregatorV3Interface(replacement);
            else token1PriceFeed = AggregatorV3Interface(replacement);
            _updatePriceCache();
            if (!priceCache.valid) revert E13();
            IRotationEngine(address(strategyEngine)).invalidateOracleDecision();
        } else if (role == 2) {
            swapRouter = ISwapRouter(replacement);
        } else {
            VaultAccountingLib.configureLiquidityRoutes(_liquidityRoutes, routes);
        }
    }
    // Appended to preserve the storage layout authenticated by governance proofs.
    uint256 public authorizedExecutorCount;
    // Appended after the existing layout. The controller accepts only the validator's timelocked module.
    ISwapRouter public swapRouter;
}

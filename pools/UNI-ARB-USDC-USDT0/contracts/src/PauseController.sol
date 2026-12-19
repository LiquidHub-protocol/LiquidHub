// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import "./AutonomousErrors.sol";
import {IHedgeLiquidityJournal, IRiskNativeHedge} from "./MinimumHedgeLiquidity.sol";
import {IRangeStrategyEngine} from "./interfaces/IRangeStrategyEngine.sol";
import {ProtocolAccountingLib} from "./ProtocolAccountingLib.sol";
import {ILiquidityRange, LiquidityRoutes} from "./interfaces/ILiquidityRoutes.sol";
import {RangeOperations} from "./RangeOperations.sol";

interface IPauseGovernanceVault {
    function installationSealed() external view returns (bool);
    function reportSafetyClosure() external;
    function minDepositUSD() external view returns (uint256);
    function maxDepositUsd() external view returns (uint256);
    function dnMaxDepositUsd() external view returns (uint256);
    function depositMaxCacheAge() external view returns (uint256);
    function getAvailableDepositCapacityUsd8() external view returns (uint256);
    function depositMaintenanceReady() external view returns (bool);
    function totalShares() external view returns (uint256);
    function getPendingDepositsCount() external view returns (uint256);
    function rangeManager() external view returns (address);
}

interface IPauseRange {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function priceCache() external view returns (uint128, uint128, uint160, int24, uint64, bool);
    function depositPriceLibrary() external view returns (address);
    function oracleFeeds() external view returns (address feed0, address feed1);
    function pool() external view returns (address);
    function config() external view returns (RangeOperations.RangeConfig memory);
    function protectionConfig() external view returns (RangeOperations.ProtectionConfig memory);
    function effectiveProtections() external view returns (bool, bool, uint16);
    function getOwnerPositions() external view returns (uint256[] memory);
    function strategyEngine() external view returns (address);
}
interface IRotationValidator {
    function dependencyRotation() external view returns(address);
}
interface IRotationRange {
    function applyReviewedDependency(uint8 role, address replacement, bytes calldata routes) external;
}
interface IRotationHedge {
    function replacePoolSwapRouter(address replacement) external;
}
interface IPauseRegistry { function requireDepositFloor(address target) external view; }
interface IMarketBinding { function marketBinding(bytes calldata configuration) external view returns (bytes32); }
interface IPoolMarketRisk {
    function marketRisk() external view returns (IMarketBinding);
    function validateAdditionalCapital(bytes calldata configuration,uint256 incomingUsdE8) external view returns (uint256 headroomUsd8, uint256 price0, uint256 price1); }
interface IPauseHedge {
    function getWethDebt() external view returns (uint256);
    function paused() external view returns (bool);
}

/// @notice Immutable Safe authority; persistent deposit protection, bounded withdrawal pauses and exit-only recovery.
/// @dev No custody, arbitrary calls, governance rotation or guardian rearm bypass.
contract PauseController {
    error E_PAUSED();
    error MarketBindingMismatch();
    uint64 public modelCapacityUsd = 5_000_000;
    uint64 public safeCapacityUsd = 5_000_000;
    uint64 public votedCapacityUsd;
    uint64 public lastCapacityOrder;

    function capacityTierUsd(uint8 tier) public view returns (uint64) {
        require(tier <= 2, "capacity tier");
        uint64 ceiling = modelCapacityUsd;
        if (tier == 2) return ceiling;
        uint64 level = ceiling * (tier + 1) / 5;
        return level < 50_000 ? 50_000 : level;
    }

    function maxPoolTvlUsd() public view returns (uint64) {
        uint64 vote = votedCapacityUsd;
        return vote == 0 || safeCapacityUsd < vote ? safeCapacityUsd : vote;
    }

    /// A Safe ceiling or coincident model tiers can make different choices economically identical.
    function capacityChangeMask() public view returns (uint8 mask) {
        uint64 current = maxPoolTvlUsd();
        // Version bit 6. Bits 0..2 describe actual tier changes. Bits 3..5 mark
        // only the cuts temporarily blocked by the destination floor.
        mask = 0x40;
        uint8 decreases;
        for (uint8 tier; tier < 3; ++tier) {
            uint64 next = capacityTierUsd(tier);
            if (safeCapacityUsd < next) next = safeCapacityUsd;
            if (next != current) mask |= uint8(1 << tier);
            if (next < current) decreases |= uint8(1 << tier);
        }
        if (decreases == 0) return mask;
        if (governanceRegistry.code.length != 0) {
            try IPauseRegistry(governanceRegistry).requireDepositFloor(vault) { return mask; } catch {}
        }
        return mask | (decreases << 3);
    }

    event CapacityWitness(bytes32 indexed pool, uint64 indexed order, uint8 tier, uint64 eta, uint64 revision, uint64 lastOrder, uint8 changeMask);

    /// Called by the bound remote coordinator, which publishes this result in its proof journal.
    function capacityWitness(bytes32 pool, uint64 order, uint8 tier, uint64 eta) external returns (bytes32) {
        require(msg.sender == technicalGovernance && (order == 0 || order == lastCapacityOrder), "capacity witness");
        uint64 revision = ++_capacityWitnessRevision;
        uint8 mask = capacityChangeMask();
        emit CapacityWitness(pool, order, tier, eta, revision, lastCapacityOrder, mask);
        return keccak256(abi.encode(revision, lastCapacityOrder, mask));
    }

    event CapacityTierApplied(uint64 indexed order, uint8 tier, uint64 capUsd);
    function applyCapacityTier(uint8 tier, uint64 order) external {
        require(msg.sender == technicalGovernance && lifecycle == 0 && !exitOnly
            && IPauseGovernanceVault(vault).installationSealed() && order > lastCapacityOrder, "capacity mandate");
        uint64 cap = capacityTierUsd(tier);
        require((cap < safeCapacityUsd ? cap : safeCapacityUsd) != maxPoolTvlUsd(), "unchanged capacity");
        votedCapacityUsd = cap;
        lastCapacityOrder = order;
        emit CapacityTierApplied(order, tier, cap);
        emit PoolTvlCapUpdated(maxPoolTvlUsd());
    }
    event PoolTvlCapUpdated(uint64 capUsd);
    error E_COOLDOWN();
    error E_ACTIVE();
    address public immutable safe;
    address private immutable _installer;
    address public vault;
    address public technicalGovernance;
    address public governanceRegistry;
    address public governanceExposureJournal;
    address public depositorVoting;
    address public feeRebate;
    address public marketRiskGate;
    bytes public marketRiskConfiguration;
    bool public governanceActivated;
    uint8 public lifecycle; // Active, Retiring, Retired. Retirement is not exit-only.
    uint8 public safetyReason;
    bytes32 public safetyEvidence;
    uint64 public immutable depositCooldown;
    uint64 public inflowsPausedUntil;
    uint64 public withdrawalsPausedUntil;
    uint64 public nextWithdrawalPauseAt;
    bool public exitOnly;
    bool public emergencyDepositsBlocked;
    uint64 private _capacityWitnessRevision;
    uint64 public constant MIN_PAUSE = 1 hours;
    uint64 public constant MAX_INFLOWS_PAUSE = 7 days;
    uint64 public constant MAX_WITHDRAW_PAUSE = 48 hours;
    uint64 public constant WITHDRAWAL_RECOVERY_WINDOW = 24 hours;
    uint64 public constant MIN_DEPOSIT_COOLDOWN = 4 hours;
    uint64 public constant MAX_DEPOSIT_COOLDOWN = 7 days;
    event InflowsPaused(uint64 until);
    event InflowsUnpaused();
    event EmergencyDepositBlockChanged(bool blocked, address indexed caller);
    event WithdrawalsPaused(uint64 until);
    event WithdrawalsUnpaused();
    event ExitOnlyActivated(address indexed caller);
    event VaultBound(address indexed vault);
    event GovernanceInstalled(address indexed governance, address registry, address voting, address journal, address rebate);
    event PoolLifecycleChanged(uint8 state, bool safety, bytes32 evidence);
    modifier onlySafe() {
        require(msg.sender == safe, AutonomousCheck(0x486e7412));
        _;
    }

    constructor(address safe_, uint64 cooldown_) {
        require(safe_ != address(0), AutonomousCheck(0xa8e86b08));
        require(cooldown_ >= MIN_DEPOSIT_COOLDOWN && cooldown_ <= MAX_DEPOSIT_COOLDOWN, AutonomousCheck(0x5e0746c8));
        safe = safe_;
        _installer = msg.sender;
        depositCooldown = cooldown_;
    }

    /// @notice Installation-only binding; no recurring authority for the creator.
    function bindVault(address vault_) external {
        require((msg.sender == safe || msg.sender == _installer) && vault == address(0)
            && vault_.code.length > 0, AutonomousCheck(0x9a247fa1));
        (bool ok, bytes memory data) = vault_.staticcall(abi.encodeWithSignature("pauseController()"));
        require(ok && data.length == 32 && abi.decode(data, (address)) == address(this),
            AutonomousCheck(0x2c7e43eb));
        vault = vault_;
        emit VaultBound(vault_);
    }

    function installGovernance(address governance, address registry, address voting, address journal, address rebate)
        external {
        require((msg.sender == safe || msg.sender == _installer) && technicalGovernance == address(0)
            && vault != address(0) && !IPauseGovernanceVault(vault).installationSealed()
            && governance.code.length != 0 && registry.code.length != 0 && voting.code.length != 0
            && journal.code.length != 0 && rebate.code.length != 0, AutonomousCheck(0x9a247fa1));
        technicalGovernance = governance;
        governanceRegistry = registry;
        depositorVoting = voting;
        governanceExposureJournal = journal;
        feeRebate = rebate;
        emit GovernanceInstalled(governance, registry, voting, journal, rebate);
    }

    function installMarketRiskGate(address gate,bytes calldata configuration) external {
        require((msg.sender==safe||msg.sender==_installer)&&marketRiskGate==address(0)
            &&vault!=address(0)&&!IPauseGovernanceVault(vault).installationSealed()
            &&gate.code.length!=0&&configuration.length!=0&&configuration.length<=16384,
            AutonomousCheck(0x9a247fa1));
        if (governanceRegistry == address(0) || IPoolMarketRisk(gate).marketRisk().marketBinding(configuration) != _installedMarket())
            revert MarketBindingMismatch();
        marketRiskGate=gate;
        marketRiskConfiguration=configuration;
    }

    /// Only the module built into this exact market validator can complete a noticed rotation.
    /// No pause flags, pool assets, economic parameters or capacity tiers are writable here.
    function applyReviewedDependency(uint8 role, address replacement, bytes calldata routes, bytes calldata configuration) external {
        address gate = marketRiskGate;
        if (!IPauseGovernanceVault(vault).installationSealed()
            || msg.sender != IRotationValidator(gate).dependencyRotation()) revert MarketBindingMismatch();
        address manager = IPauseGovernanceVault(vault).rangeManager();
        if (role == 2) {
            address hedge = IRangeStrategyEngine(IPauseRange(manager).strategyEngine()).hedgeManager();
            if (hedge != address(0)) IRotationHedge(hedge).replacePoolSwapRouter(replacement);
        }
        IRotationRange(manager).applyReviewedDependency(role, replacement, routes);
        if (IPoolMarketRisk(gate).marketRisk().marketBinding(configuration) != _installedMarket())
            revert MarketBindingMismatch();
        marketRiskConfiguration = configuration;
    }

    function _installedMarket() private view returns (bytes32) {
        IPauseRange manager = IPauseRange(IPauseGovernanceVault(vault).rangeManager());
        RangeOperations.RangeConfig memory c = manager.config();
        RangeOperations.ProtectionConfig memory protection = manager.protectionConfig();
        (address feed0, address feed1) = manager.oracleFeeds();
        LiquidityRoutes memory routes = ILiquidityRange(address(manager)).liquidityRoutes();
        routes.fluidToken0 = address(0); // Derived by the manager from the venue.
        return keccak256(abi.encode(governanceRegistry, manager.pool(), manager.token0(), manager.token1(), c.fee,
            c.token0Decimals, c.token1Decimals, feed0, feed1, protection.maxAge0, protection.maxAge1, keccak256(abi.encode(routes))));
    }

    /// Recheck installation-only configuration after all setup calls and immediately before sealing.
    function verifyMarketInstallation() external view {
        if (technicalGovernance != address(0) && (marketRiskGate == address(0) ||
            IPoolMarketRisk(marketRiskGate).marketRisk().marketBinding(marketRiskConfiguration) != _installedMarket()))
            revert MarketBindingMismatch();
    }

    /// @notice Admission ceiling only: appreciation, queued deposits, exits and maintenance remain unaffected.
    /// @dev Raising this cap is an explicit Safe decision after liquidity qualification, never an automatic TVL reaction.
    function setMaxPoolTvlUsd(uint64 capUsd) external {
        require(msg.sender==safe||(msg.sender==_installer&&(vault==address(0)
            ||!IPauseGovernanceVault(vault).installationSealed())),AutonomousCheck(0x486e7412));
        require(capUsd>=50_000&&capUsd<=1_000_000_000,AutonomousCheck(0x9a247fa1));
        if (technicalGovernance == address(0) && (vault == address(0) || !IPauseGovernanceVault(vault).installationSealed())) {
            modelCapacityUsd = capUsd;
        }
        safeCapacityUsd = capUsd;
        emit PoolTvlCapUpdated(maxPoolTvlUsd());
    }

    /// @notice Admission checks apply to new invested capital only, never exits or HF repair.
    function requireAdditionalCapital(uint256 incomingUsdE8) external view {
        address gate=marketRiskGate;
        if(gate!=address(0)) IPoolMarketRisk(gate).validateAdditionalCapital(marketRiskConfiguration,incomingUsdE8);
    }

    /// @notice The retirement/capacity floor counts this pool only while at least one
    /// minimum-sized deposit fits both its net admission cap and the live market guard.
    /// Anyone may refresh the range manager price cache before requesting a floor check.
    function acceptsMinimumDeposit() external view returns (bool) {
        (uint256 amount, , , , ) = minimumDepositQuote();
        return amount != 0;
    }

    struct MinimumToken {
        uint256 valueUsd8;
        uint256 unitsWad;
        uint256 index;
        address hedge;
    }

    /// @notice One admissible minimum in whole token units normalised to 18 decimals.
    /// Market prices also cover the vault's own admission valuation when it is higher.
    function minimumDepositQuote() public view returns (
        uint256 unitsWad, uint256 tokenIndex, uint256 price0, uint256 price1, uint256 marketHeadroomUsd8
    ) {
        if (_inflowsStopped() || marketRiskGate == address(0)) return (0, 0, 0, 0, 0);
        MinimumToken memory token;
        uint128 p0;
        uint128 p1;
        (token, p0, p1) = _localMinimum();
        if (token.unitsWad == 0) return (0, 0, 0, 0, 0);
        if (token.hedge != address(0) && !IHedgeLiquidityJournal(governanceExposureJournal).minimumHedgeAvailable(marketRiskGate,token.hedge,token.valueUsd8,p0,p1)) return (0, 0, 0, 0, 0);
        (marketHeadroomUsd8, price0, price1) = IPoolMarketRisk(marketRiskGate)
            .validateAdditionalCapital(marketRiskConfiguration, token.valueUsd8);
        if (price0 == 0 || price1 == 0 || marketHeadroomUsd8 < token.valueUsd8) return (0, 0, 0, 0, 0);
        return (token.unitsWad, token.index, price0 > p0 ? price0 : p0, price1 > p1 ? price1 : p1, marketHeadroomUsd8);
    }

    function _localMinimum() private view returns (MinimumToken memory token, uint128 p0, uint128 p1) {
        IPauseGovernanceVault source = IPauseGovernanceVault(vault);
        uint256 minimum = source.minDepositUSD();
        IPauseRange manager = IPauseRange(source.rangeManager());
        IRangeStrategyEngine engine = IRangeStrategyEngine(manager.strategyEngine());
        address hedge = engine.hedgeManager();
        if (minimum == 0 || (hedge != address(0) && IPauseHedge(hedge).paused())) return (token, 0, 0);
        uint64 timestamp;
        bool valid;
        int24 tick;
        (p0, p1,, tick, timestamp, valid) = manager.priceCache();
        if (!valid || timestamp > block.timestamp || block.timestamp - timestamp > source.depositMaxCacheAge())
            return (token, 0, 0);
        if (engine.profile() == IRangeStrategyEngine.StrategyProfile.STABLE && ProtocolAccountingLib.stablePegBreached(p0, p1))
            return (token, 0, 0);
        RangeOperations.RangeConfig memory config = manager.config();
        if (p0 == 0 || p1 == 0 || !_matchesLiveDepositPrices(manager, config, p0, p1, tick)
            || !_floorRangeReady(engine, manager, tick) || !source.depositMaintenanceReady()) return (token, 0, 0);
        token = _minimumToken(minimum, p1, config.token1Decimals, 1);
        if (hedge == address(0)) {
            MinimumToken memory other = _minimumToken(minimum, p0, config.token0Decimals, 0);
            if (other.valueUsd8 < token.valueUsd8) token = other;
        }
        token.hedge = hedge;
        uint256 maximum = hedge == address(0) ? source.maxDepositUsd() : source.dnMaxDepositUsd();
        if ((maximum != 0 && token.valueUsd8 > maximum) || source.getAvailableDepositCapacityUsd8() < token.valueUsd8
            || (hedge != address(0) && (IRiskNativeHedge(hedge).weth() != manager.token0()
                || IRiskNativeHedge(hedge).usdc() != manager.token1()))) token.unitsWad = 0;
    }

    /// The live decision binds the current NFT bounds. Its saved spot and inRange flag can predate this quote.
    function _floorRangeReady(IRangeStrategyEngine engine, IPauseRange manager, int24 tick) private view returns (bool) {
        IRangeStrategyEngine.Decision memory decision = engine.previewDecision();
        if (!decision.dataFresh) return false;
        if (decision.currentTickLower < decision.currentTickUpper) {
            return decision.currentTickLower < tick && tick < decision.currentTickUpper;
        }
        // A previously started but now empty pool can still service a new initial mint.
        return decision.reason == IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED
            && decision.targetTickLower < tick && tick < decision.targetTickUpper
            && manager.getOwnerPositions().length == 0;
    }

    /// Read the same linked library and effective oracle/TWAP policy as the manager's refresh.
    /// The library pricing entry point is stateless. Its contract/struct selector follows Solidity's library ABI.
    function _matchesLiveDepositPrices(IPauseRange manager, RangeOperations.RangeConfig memory config,
        uint128 p0, uint128 p1, int24 tick)
        private view returns (bool)
    {
        RangeOperations.ProtectionConfig memory protections = manager.protectionConfig();
        (bool twap,,uint16 ticks) = manager.effectiveProtections();
        (address feed0, address feed1) = manager.oracleFeeds();
        (bool ok, bytes memory result) = manager.depositPriceLibrary().staticcall(abi.encodeWithSelector(
            ProtocolAccountingLib.updatePriceCache.selector, feed0, feed1, manager.pool(),
            config, twap, ticks, protections.maxOracleDeviationBps, protections.maxAge0, protections.maxAge1));
        if (!ok || result.length != 192) return false;
        RangeOperations.PriceCache memory live = abi.decode(result, (RangeOperations.PriceCache));
        // Both native strategy decisions and DN exposure are evaluated at the cached tick.
        return live.valid && live.price0 == p0 && live.price1 == p1 && live.poolTick == tick;
    }

    // A whole token unit must actually fit, including USD valuation rounding in the vault.
    function _minimumToken(uint256 minimum, uint256 price, uint8 decimals, uint256 index)
        private pure returns (MinimumToken memory) {
        uint256 unit = 10 ** uint256(decimals);
        uint256 amount = (minimum * unit - 1) / price + 1;
        return MinimumToken(amount * price / unit, amount * (1e18 / unit), index, address(0));
    }

    function governanceHooks() external view returns (address journal, address voting, address rebate) {
        return (governanceExposureJournal, depositorVoting, feeRebate);
    }

    /// @notice Immutable native evidence semantics; no permission or mutable policy.
    function objectiveSafetyLayout() external pure returns(uint256 version,uint256 sharesSlot,uint256 positionSlot) {
        return (1,3,16);
    }

    function applyLifecycleFromVault(uint8 action, bytes32 decisionId) external {
        require(msg.sender == vault && technicalGovernance != address(0), AutonomousCheck(0x486e7412));
        if (action == 0) {
            require(!governanceActivated && lifecycle == 0 && !exitOnly, AutonomousCheck(0x486e7412));
            governanceActivated = true;
        } else if (action == 1) {
            require(governanceActivated && lifecycle == 0 && decisionId != bytes32(0), AutonomousCheck(0x486e7412));
            lifecycle = 1;
            emit PoolLifecycleChanged(1, false, decisionId);
        } else {
            IPauseGovernanceVault source = IPauseGovernanceVault(vault);
            require(action == 2 && lifecycle == 1 && source.totalShares() <= 1_000_000
                && source.getPendingDepositsCount() == 0, AutonomousCheck(0x9a247fa1));
            IPauseRange rm = IPauseRange(source.rangeManager());
            require(rm.getOwnerPositions().length == 0, AutonomousCheck(0x9a247fa1));
            address hedge = IRangeStrategyEngine(rm.strategyEngine()).hedgeManager();
            require(hedge == address(0) || IPauseHedge(hedge).getWethDebt() == 0, AutonomousCheck(0x9a247fa1));
            lifecycle = 2;
            emit PoolLifecycleChanged(2, exitOnly, safetyEvidence);
        }
    }

    function closeForSafety(uint8 reason, bytes32 evidence) external onlySafe {
        require(technicalGovernance != address(0) && reason >= 1 && reason <= 3 && evidence != bytes32(0),
            AutonomousCheck(0x2c7e43eb));
        if (exitOnly || lifecycle == 2) return;
        safetyReason = reason;
        safetyEvidence = evidence;
        exitOnly = true;
        lifecycle = 1;
        // A chain-local, bounded notification; never waits for a vote or remote acknowledgement.
        IPauseGovernanceVault(vault).reportSafetyClosure();
        emit ExitOnlyActivated(msg.sender);
        emit PoolLifecycleChanged(1, true, evidence);
    }

    function pauseInflows() external onlySafe {
        // This emergency stop has no expiry and does not change strategy,
        // lifecycle, withdrawal rights or the immutable Safe authority.
        if (emergencyDepositsBlocked) return;
        emergencyDepositsBlocked = true;
        emit EmergencyDepositBlockChanged(true, msg.sender);
    }

    function pauseInflowsFor(uint64 duration) external onlySafe {
        _pauseInflows(duration);
    }

    function _pauseInflows(uint64 duration) private {
        require(!exitOnly && duration >= MIN_PAUSE && duration <= MAX_INFLOWS_PAUSE, AutonomousCheck(0x2e861dfb));
        if (emergencyDepositsBlocked) revert E_ACTIVE();
        if (block.timestamp < inflowsPausedUntil) revert E_ACTIVE();
        inflowsPausedUntil = uint64(block.timestamp) + duration;
        emit InflowsPaused(inflowsPausedUntil);
    }

    function pauseWithdrawals() external onlySafe {
        _pauseWithdrawals(MAX_WITHDRAW_PAUSE);
    }

    function pauseWithdrawalsFor(uint64 duration) external onlySafe {
        _pauseWithdrawals(duration);
    }

    function _pauseWithdrawals(uint64 duration) private {
        require(duration >= MIN_PAUSE && duration <= MAX_WITHDRAW_PAUSE, AutonomousCheck(0x2e861dfb));
        require(block.timestamp >= nextWithdrawalPauseAt, AutonomousCheck(0x0aa99097));
        if (block.timestamp < withdrawalsPausedUntil) revert E_ACTIVE();
        withdrawalsPausedUntil = uint64(block.timestamp) + duration;
        nextWithdrawalPauseAt = withdrawalsPausedUntil + WITHDRAWAL_RECOVERY_WINDOW;
        if (inflowsPausedUntil < withdrawalsPausedUntil) {
            inflowsPausedUntil = withdrawalsPausedUntil;
            emit InflowsPaused(inflowsPausedUntil);
        }
        emit WithdrawalsPaused(withdrawalsPausedUntil);
    }

    function unpauseInflows() external onlySafe {
        require(!exitOnly && block.timestamp >= withdrawalsPausedUntil, AutonomousCheck(0x7caa0aa9));
        if (emergencyDepositsBlocked) {
            emergencyDepositsBlocked = false;
            emit EmergencyDepositBlockChanged(false, msg.sender);
        }
        inflowsPausedUntil = 0;
        emit InflowsUnpaused();
    }

    function unpauseWithdrawals() external onlySafe {
        require(block.timestamp < withdrawalsPausedUntil, AutonomousCheck(0xaecd4fd1));
        withdrawalsPausedUntil = 0;
        nextWithdrawalPauseAt = uint64(block.timestamp) + WITHDRAWAL_RECOVERY_WINDOW;
        emit WithdrawalsUnpaused();
    }

    function activateExitOnly() external onlySafe {
        require(technicalGovernance == address(0), AutonomousCheck(0x486e7412));
        require(!exitOnly, AutonomousCheck(0x18bb4c57));
        exitOnly = true;
        emit ExitOnlyActivated(msg.sender);
    }

    function inflowsPaused() external view returns (bool) {
        return _inflowsStopped();
    }

    function withdrawalsPaused() external view returns (bool) {
        return block.timestamp < withdrawalsPausedUntil;
    }

    function requireInflowsActive() external view {
        if (_inflowsStopped()) revert E_PAUSED();
    }

    function _inflowsStopped() private view returns (bool) {
        return emergencyDepositsBlocked || exitOnly || lifecycle != 0 || block.timestamp < inflowsPausedUntil
            || (technicalGovernance != address(0) && !governanceActivated);
    }

    function requireWithdrawalsActiveAfter(uint256 lastDepositTime) external view {
        if (block.timestamp < withdrawalsPausedUntil) revert E_PAUSED();
        if (!exitOnly && lastDepositTime != 0 && block.timestamp < lastDepositTime + depositCooldown) {
            revert E_COOLDOWN();
        }
    }
}

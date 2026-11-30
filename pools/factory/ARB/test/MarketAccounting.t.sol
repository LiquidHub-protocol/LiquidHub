// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {V3TickMath} from "../src/V3TickMath.sol";

contract MarketTokenFixture is ERC20 {
    constructor() ERC20("Accounting fixture", "FIX") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract AccountingMarketFixture {
    address public token0;
    address public token1;
    uint128 public currentLiquidity = 1e24;
    uint128 public historyLiquidity = 1e24;

    function setDepth(uint128 current, uint128 historic) external {
        currentLiquidity = current;
        historyLiquidity = historic;
    }

    constructor(address a, address b) {
        token0 = a;
        token1 = b;
    }

    function slot0() external pure returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (V3TickMath.getSqrtRatioAtTick(5), 5, 0, 0, 0, 0, true);
    }

    function liquidity() external view returns (uint128) {
        return currentLiquidity;
    }

    function tickSpacing() external pure returns (int24) {
        return 10;
    }

    function observe(uint32[] calldata windows) external view returns (int56[] memory values, uint160[] memory sums) {
        values = new int56[](windows.length);
        sums = new uint160[](windows.length);
        for (uint256 i; i < windows.length; ++i) {
            values[i] = -int56(uint56(windows[i])) * 5;
            sums[i] = type(uint160).max - uint160((uint256(windows[i]) << 128) / historyLiquidity);
        }
    }

    function positions(uint256)
        external
        pure
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128)
    {
        return (0, address(0), address(0), address(0), 500, -10, 10, 1e18, 0, 0, 0, 0);
    }
}

contract AccountingEngineFixture {
    address public rangeManager;
    address public depositorVoting;
    uint8 public profile;

    function initialize(address manager, address voting) external {
        require(rangeManager == address(0));
        rangeManager = manager;
        depositorVoting = voting;
    }
}

contract AccountingManagerFixture {
    address public vault;
    address public pool;
    address public token0;
    address public token1;
    address public strategyEngine;
    address public positionManager;
    bool public hasPosition;

    function initialize(address v, address p, address a, address b, address engine) external {
        require(vault == address(0));
        vault = v;
        pool = p;
        token0 = a;
        token1 = b;
        strategyEngine = engine;
        positionManager = p;
    }

    function setPosition(bool value) external {
        hasPosition = value;
    }

    function getOwnerPositions() external view returns (uint256[] memory ids) {
        ids = new uint256[](hasPosition ? 1 : 0);
        if (hasPosition) ids[0] = 1;
    }
}

/// @dev Valuation and terminal-position assertions are explicit unit fixtures.
/// The real native Pause/Vault finalization is verified by the separate forks.
contract AccountingVaultFixture {
    address public rangeManager;
    address public token0;
    address public token1;
    address public technicalGovernance;
    address public governanceRegistry;
    address public depositorVoting;
    address public governanceExposureJournal;
    bool public installationSealed;
    bool public initialPositionEstablished;
    bool public broken;
    uint8 public lifecycle;
    uint256 public totalShares;
    uint256 public nav;
    uint256 public debt;
    uint256 public pending;
    uint256 public queued0;
    uint256 public queued1;

    function initialize(
        address manager,
        address a,
        address b,
        address registry,
        address voting,
        address journal,
        address governor
    ) external {
        require(rangeManager == address(0));
        rangeManager = manager;
        token0 = a;
        token1 = b;
        governanceRegistry = registry;
        depositorVoting = voting;
        governanceExposureJournal = journal;
        technicalGovernance = governor;
        installationSealed = true;
        initialPositionEstablished = true;
    }

    function configureValue(uint256 shares, uint256 value, uint256 debt_, uint256 pending_) external {
        totalShares = shares;
        nav = value;
        debt = debt_;
        pending = pending_;
    }

    function configurePendingTotals(uint256 amount0, uint256 amount1) external {
        queued0 = amount0;
        queued1 = amount1;
    }

    function pendingDepositTotals() external view returns (uint256 amount0, uint256 amount1) {
        return (queued0, queued1);
    }

    function marketPortfolioValueAtPrices(uint128 price0, uint128) external view returns (uint256) {
        // nav holds the token0 position in 8-decimal units at the original $1 mark.
        return nav * price0 / 1e8;
    }

    function setBroken() external {
        broken = true;
    }

    function getCurrentPortfolioValue() external view returns (uint256) {
        require(!broken, "old oracle unavailable");
        return nav;
    }

    function applyGovernanceLifecycle(uint8 action, bytes32) external {
        require(msg.sender == governanceRegistry);
        if (action == 0) return;
        if (action == 1) {
            require(lifecycle == 0);
            lifecycle = 1;
            return;
        }
        require(
            action == 2 && lifecycle == 1 && totalShares <= 1_000_000 && debt == 0 && pending == 0
                && AccountingManagerFixture(rangeManager).getOwnerPositions().length == 0,
            "claims/LP/debt remain"
        );
        lifecycle = 2;
    }

    function closeForSafety() external {
        lifecycle = 1;
        LiquidHubVaultRegistry(governanceRegistry).notifySafetyClosure();
    }
}

contract MarketAccountingTest is Test {
    mapping(address => bool) public companyInstalled;
    LiquidHubVaultRegistry registry;
    UniswapV3MarketRisk risk;
    AccountingMarketFixture market;
    address voting;
    address journal;
    MarketTokenFixture token0;
    MarketTokenFixture token1;
    address vaultTemplate;
    address managerTemplate;
    address engineTemplate;

    function setUp() public {
        registry = new LiquidHubVaultRegistry(address(this));
        token0 = new MarketTokenFixture();
        token1 = new MarketTokenFixture();
        market = new AccountingMarketFixture(address(token0), address(token1));
        voting = address(new MarketTokenFixture());
        journal = address(new MarketTokenFixture());
        registry.configureProtocol(voting, address(new MarketTokenFixture()), journal);
        risk = new UniswapV3MarketRisk(address(registry));
        token0.mint(address(market), 1_000_000 ether);
        token1.mint(address(market), 1_000_000 ether);
        vaultTemplate = address(new AccountingVaultFixture());
        managerTemplate = address(new AccountingManagerFixture());
        engineTemplate = address(new AccountingEngineFixture());
    }

    function add() private returns (AccountingVaultFixture v, AccountingManagerFixture m) {
        return _add(false, false);
    }

    function _add(bool postBootstrap, bool company) private returns (AccountingVaultFixture v, AccountingManagerFixture m) {
        v = AccountingVaultFixture(Clones.clone(vaultTemplate));
        m = AccountingManagerFixture(Clones.clone(managerTemplate));
        AccountingEngineFixture e = AccountingEngineFixture(Clones.clone(engineTemplate));
        m.initialize(address(v), address(market), address(token0), address(token1), address(e));
        e.initialize(address(m), voting);
        v.initialize(address(m), address(token0), address(token1), address(registry), voting, journal, address(this));
        // Independent registry identities share the same underlying market and its capacity.
        bytes32 protocolId = keccak256(abi.encode("accounting fixture", address(v)));
        if (postBootstrap) {
            companyInstalled[address(v)] = company;
            registry.installApprovedVault(
                address(v), address(e), address(0), bytes32("RECEIVED_FIXTURE"), 0, protocolId, 1);
        } else registry.registerBootstrapVault(
            address(v), address(e), address(0), bytes32("RECEIVED_FIXTURE"), 0, protocolId, 1
        );
        registry.markPoolStarted(address(v));
    }

    function addExternal() external { add(); }

    function addAfterBootstrap(bool company) external { _add(true, company); }

    function testManualMarketReservePersistsAndRetirementReleasesCapacity() public {
        (AccountingVaultFixture first,) = add();
        registry.sealProtocolBootstrap();
        for (uint256 i = 1; i < 60; ++i) _add(true, false);
        bytes memory full = abi.encodeWithSelector(LiquidHubVaultRegistry.MarketAccountingCapacity.selector, address(market));
        vm.expectRevert(full);
        this.addAfterBootstrap(false);
        first.closeForSafety();
        registry.governanceFinalizeRetired(address(first));
        _add(true, false);
        for (uint256 i; i < registry.COMPANY_MARKET_RESERVE(); ++i) _add(true, true);
        assertEq(registry.marketAccountingVaultCount(address(market)), 64);
        vm.expectRevert(full);
        this.addAfterBootstrap(true);
    }

    function testAccountingReadIsBoundedPerMarketAndRetirementFreesCapacity() public {
        AccountingVaultFixture first;
        for (uint256 i; i < registry.MAX_MARKET_ACCOUNTING_VAULTS(); ++i) {
            (AccountingVaultFixture v,) = add();
            if (i == 0) first = v;
        }
        assertEq(registry.marketAccountingVaultCount(address(market)), 64);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.MarketAccountingCapacity.selector, address(market)));
        this.addExternal();
        uint256 beforeGas = gasleft();
        capacity();
        uint256 used = beforeGas - gasleft();
        assertLt(used, 2_500_000, "bounded market risk read");
        first.closeForSafety();
        registry.governanceFinalizeRetired(address(first));
        assertEq(registry.marketAccountingVaultCount(address(market)), 63);
        add();
        assertEq(registry.marketAccountingVaultCount(address(market)), 64);
    }

    function capacity() private view returns (uint256 existing) {
        (,, existing) = risk.capacity(address(market), address(token0), address(token1), 18, 18, 1e8, 1e8);
    }

    function testInactiveVaultAndQueueUseTheSameFreshMarketPrices() public {
        (AccountingVaultFixture inactive,) = add();
        (AccountingVaultFixture current,) = add();
        inactive.configureValue(1 ether, 125e8, 0, 0);
        inactive.setBroken();
        current.configureValue(1 ether, 10e8, 0, 1);
        current.configurePendingTotals(4 ether, 7 ether);
        (,, uint256 repriced) = risk.capacity(address(market), address(token0), address(token1), 18, 18, 2e8, 1e8);
        assertEq(repriced, (125 + 10 + 4) * 2e8 + 7e8);
    }

    function testPendingDepositsReserveSharedCapacityAcrossVaults() public {
        (AccountingVaultFixture first,) = add();
        (AccountingVaultFixture second,) = add();
        first.configureValue(1 ether, 100e8, 0, 1);
        first.configurePendingTotals(50 ether, 25 ether);
        second.configureValue(1 ether, 200e8, 0, 1);
        second.configurePendingTotals(20 ether, 5 ether);
        assertEq(capacity(), 400e8, "both invested and queued capital count");
        first.configurePendingTotals(0, 0);
        assertEq(capacity(), 325e8, "clearing one queue releases only its reservation");
    }

    function testThousandRetiredSourcesAndDeadOracleDoNotAffectCurrentCapacity() public {
        AccountingVaultFixture first;
        for (uint256 i; i < 1000; ++i) {
            (AccountingVaultFixture v,) = add();
            if (i == 0) first = v;
            v.closeForSafety();
            registry.governanceFinalizeRetired(address(v));
            v.setBroken();
        }
        assertEq(registry.marketVaultCount(address(market)), 1000);
        assertEq(registry.marketAccountingVaultCount(address(market)), 0);
        (AccountingVaultFixture live,) = add();
        live.configureValue(1 ether, 25e8, 0, 0);
        (AccountingVaultFixture retiring, AccountingManagerFixture manager) = add();
        retiring.configureValue(1 ether, 10e8, 0, 0);
        manager.setPosition(true);
        retiring.closeForSafety();
        assertEq(registry.marketVaultCount(address(market)), 1002);
        assertEq(registry.marketAccountingVaultCount(address(market)), 2);
        uint256 beforeGas = gasleft();
        assertEq(capacity(), 35e8);
        uint256 used = beforeGas - gasleft();
        assertLt(used, 300000, "capacity must skip retired history");
        emit log_named_uint("capacityAfter1000RetiredSourcesGas", used);
        vm.expectRevert("old oracle unavailable");
        first.getCurrentPortfolioValue();
    }

    function testTemporarySpotLiquidityCannotReplaceHistoricalDepth() public {
        (, uint256 original,) = risk.capacity(address(market), address(token0), address(token1), 18, 18, 1e8, 1e8);
        market.setDepth(100e24, 1e24);
        (, uint256 flashInjected,) = risk.capacity(address(market), address(token0), address(token1), 18, 18, 1e8, 1e8);
        assertLe(flashInjected, original + 2, "one-block LP must not multiply entry capacity");
        market.setDepth(100e24, 100e24);
        (, uint256 persistent,) = risk.capacity(address(market), address(token0), address(token1), 18, 18, 1e8, 1e8);
        assertGt(persistent, original * 99, "received persistent depth can expand capacity");
        market.setDepth(1e24, 100e24);
        (, uint256 removed,) = risk.capacity(address(market), address(token0), address(token1), 18, 18, 1e8, 1e8);
        assertLe(removed, original + 2, "historical depth cannot override a current removal");
    }

    function testRetiringCapitalCannotDisappearBeforeFinalLPDebtAndClaimsProof() public {
        (AccountingVaultFixture v, AccountingManagerFixture manager) = add();
        v.configureValue(1 ether, 20e8, 0, 0);
        manager.setPosition(true);
        v.closeForSafety();
        assertEq(capacity(), 20e8);
        vm.expectRevert("claims/LP/debt remain");
        registry.governanceFinalizeRetired(address(v));
        v.configureValue(0, 0, 0, 0);
        vm.expectRevert("claims/LP/debt remain");
        registry.governanceFinalizeRetired(address(v));
        manager.setPosition(false);
        v.configureValue(0, 0, 1, 0);
        vm.expectRevert("claims/LP/debt remain");
        registry.governanceFinalizeRetired(address(v));
        v.configureValue(0, 0, 0, 1);
        vm.expectRevert("claims/LP/debt remain");
        registry.governanceFinalizeRetired(address(v));
        assertEq(registry.marketAccountingVaultCount(address(market)), 1);
        v.configureValue(0, 0, 0, 0);
        registry.governanceFinalizeRetired(address(v));
        assertEq(registry.marketAccountingVaultCount(address(market)), 0);
        assertEq(registry.marketVaultCount(address(market)), 1);
        v.setBroken();
        assertEq(capacity(), 0);
    }
}

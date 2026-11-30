// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MinimumHedgeLiquidity} from "dn/MinimumHedgeLiquidity.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";

contract MinimumReserveToken {
    uint8 public immutable decimals;
    uint256 public totalSupply;
    uint256 public scaledTotalSupply;
    mapping(address => uint256) public balanceOf;

    constructor(uint8 precision) {
        decimals = precision;
    }

    function setSupply(uint256 total) external {
        totalSupply = total;
        scaledTotalSupply = total;
    }

    function setBalance(address account, uint256 amount) external {
        balanceOf[account] = amount;
    }
}

contract MinimumHedgeLiquidityTest is Test {
    UniswapV3MarketRisk public marketRisk;
    address public approvedAaveProvider;
    address public approvedAavePool;
    address public pool;
    address public weth;
    address public usdc;
    address public aTokenUsdc;
    address public variableDebtWeth;
    address private aTokenWeth;
    address private variableDebtUsdc;
    uint16 public liqThresholdBps = 8500;
    uint16 public operationalHfTargetBps = 20000;
    uint16 public reserveHfTargetBps = 15000;
    uint256 private collateralFlags;
    uint256 private borrowFlags;
    uint256 private accruedTreasury;
    uint256 private virtualBalance = 1e18;
    uint256 private p0 = 2000e8;
    uint256 private p1 = 1e8;
    bool public isBorrowAllowed = true;

    function setUp() public {
        marketRisk = new UniswapV3MarketRisk(address(this));
        approvedAaveProvider = address(this);
        approvedAavePool = address(this);
        pool = address(this);
        weth = address(new MinimumReserveToken(18));
        usdc = address(new MinimumReserveToken(6));
        aTokenUsdc = address(new MinimumReserveToken(6));
        aTokenWeth = address(new MinimumReserveToken(18));
        variableDebtWeth = address(new MinimumReserveToken(18));
        variableDebtUsdc = address(new MinimumReserveToken(6));
        collateralFlags = 8000 | uint256(8500) << 16 | uint256(6) << 48 | uint256(1) << 56 | uint256(1000) << 116;
        borrowFlags = uint256(18) << 48 | uint256(1) << 56 | uint256(1) << 58 | uint256(1) << 63 | uint256(10) << 80;
        MinimumReserveToken(aTokenUsdc).setSupply(100e6);
        MinimumReserveToken(aTokenWeth).setSupply(10e18);
        MinimumReserveToken(weth).setBalance(aTokenWeth, 1e18);
    }

    function ADDRESSES_PROVIDER() external view returns (address) {
        return address(this);
    }

    function getPool() external view returns (address) {
        return pool;
    }

    function getPriceOracleSentinel() external view returns (address) {
        return address(this);
    }

    function getPriceOracle() external view returns (address) {
        return address(this);
    }

    function getAssetPrice(address asset) external view returns (uint256) {
        return asset == weth ? p0 : p1;
    }

    function getVirtualUnderlyingBalance(address asset) external view returns (uint128) {
        require(asset == weth);
        return uint128(virtualBalance);
    }

    function getReserveNormalizedVariableDebt(address) external pure returns (uint256) {
        return 1e27;
    }

    function getReserveNormalizedIncome(address) external pure returns (uint256) {
        return 1e27;
    }

    function getUserAccountData(address) external pure returns (uint256, uint256, uint256, uint256, uint256, uint256) {
        return (0, 0, 0, 0, 0, type(uint256).max);
    }

    function getReserveData(address asset) external view returns (uint256[15] memory words) {
        require(asset == weth || asset == usdc);
        bool collateral = asset == usdc;
        words[0] = collateral ? collateralFlags : borrowFlags;
        words[3] = 1e27;
        words[8] = uint160(collateral ? aTokenUsdc : aTokenWeth);
        words[10] = uint160(collateral ? variableDebtUsdc : variableDebtWeth);
        words[12] = collateral ? accruedTreasury : 0;
    }

    function _available() private view returns (bool) {
        return MinimumHedgeLiquidity.available(address(this), address(this), 10e8, p0, p1);
    }

    function testBothReservesMustBeActiveUnfrozenAndUnpaused() public {
        uint256 oldCollateral = collateralFlags;
        uint256 oldDebt = borrowFlags;
        uint256[3] memory bits = [uint256(56), 57, 60];
        for (uint256 i; i < bits.length; ++i) {
            collateralFlags = oldCollateral ^ (uint256(1) << bits[i]);
            assertFalse(_available());
            collateralFlags = oldCollateral;
            borrowFlags = oldDebt ^ (uint256(1) << bits[i]);
            assertFalse(_available());
            borrowFlags = oldDebt;
        }
        borrowFlags ^= uint256(1) << 58;
        assertFalse(_available());
        borrowFlags = oldDebt;
        // Borrowing may be disabled on the collateral reserve.
        assertTrue(_available());
        collateralFlags = (oldCollateral & ~uint256(65535)) | 4200;
        assertFalse(_available());
        operationalHfTargetBps = 21000;
        assertTrue(_available());
    }

    function testOracleSentinelAndChangedPoolFailClosed() public {
        isBorrowAllowed = false;
        assertFalse(_available());
        isBorrowAllowed = true;
        approvedAavePool = address(0xBEEF);
        assertFalse(_available());
    }

    function testAavePriceAndExistingHedgeDebtCanIndependentlyPreventBorrow() public {
        vm.mockCall(address(this), abi.encodeWithSignature("getAssetPrice(address)", weth), abi.encode(uint256(3000e8)));
        assertFalse(_available());
        vm.clearMockedCalls();
        bytes memory account = abi.encodeWithSignature("getUserAccountData(address)", address(this));
        vm.mockCall(address(this), account, abi.encode(uint256(100e8), uint256(81e8), 0, 8500, 8000, 2e18));
        assertFalse(_available());
        vm.mockCall(address(this), account, abi.encode(uint256(100e8), uint256(40e8), 0, 8500, 8000, 1e18));
        assertFalse(_available());
        vm.clearMockedCalls();
        assertTrue(_available());
    }

    function testInstalledReserveTokenMismatchAndUnreadableReservesCannotQualify() public {
        uint256[15] memory words = this.getReserveData(weth);
        bytes memory reserve = abi.encodeWithSignature("getReserveData(address)", weth);
        words[10] = uint160(variableDebtUsdc);
        vm.mockCall(address(this), reserve, abi.encode(words));
        assertFalse(_available());
        vm.mockCall(address(this), reserve, hex"00");
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        this.readMinimum();
    }

    function readMinimum() external view returns (bool) {
        return _available();
    }

    function testConservativeFivePeerRoomUsesRawUnitsAndBothCashBalances() public {
        uint256 required = 5 * 5e15; // five deposits of USD 10 at USD 2,000 per token
        virtualBalance = required;
        MinimumReserveToken(weth).setBalance(aTokenWeth, required);
        assertTrue(_available());
        virtualBalance -= 1;
        assertFalse(_available());
        virtualBalance = required;
        MinimumReserveToken(weth).setBalance(aTokenWeth, required - 1);
        assertFalse(_available());
        MinimumReserveToken(weth).setBalance(aTokenWeth, required);
        p0 -= 1;
        assertFalse(_available()); // required borrow rounds up separately for every peer
    }

    function testSupplyAndBorrowCapIncludeOutstandingTreasuryAndRounding() public {
        // Five minimums need 50 USDC plus at most one index-rounding unit per peer.
        accruedTreasury = 850e6 - 5;
        assertTrue(_available());
        ++accruedTreasury;
        assertFalse(_available());
        accruedTreasury = 0;
        MinimumReserveToken(variableDebtWeth).setSupply(10e18 - 25e15 - 5);
        assertTrue(_available());
        MinimumReserveToken(variableDebtWeth).setSupply(10e18 - 25e15 - 4);
        assertFalse(_available());
    }

    function _selectArbitrum(uint256 number) private {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "missing Arbitrum fork");
            vm.skip(true);
        }
        vm.createSelectFork(rpc, number);
        vm.setEvmVersion("cancun");
        marketRisk = new UniswapV3MarketRisk(address(this));
        pool = 0x794a61358D6845594F94dc1DB02A252b5b4814aD;
        approvedAavePool = pool;
        approvedAaveProvider = 0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb;
        weth = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
        usdc = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
        _readLiveReserves();
    }

    function _readLiveReserves() private {
        uint256[15] memory collateral = MinimumHedgeLiquidityTest(pool).getReserveData(usdc);
        uint256[15] memory borrow = MinimumHedgeLiquidityTest(pool).getReserveData(weth);
        aTokenUsdc = address(uint160(collateral[8]));
        variableDebtWeth = address(uint160(borrow[10]));
        liqThresholdBps = uint16(collateral[0] >> 16);
        address oracle = MinimumHedgeLiquidityTest(approvedAaveProvider).getPriceOracle();
        p0 = MinimumHedgeLiquidityTest(oracle).getAssetPrice(weth);
        p1 = MinimumHedgeLiquidityTest(oracle).getAssetPrice(usdc);
    }

    function _checkHfQuoteBoundary() private {
        // Keep real Aave reserves, caps and oracle prices. Vary only the vault's
        // relative valuation to exercise a boundary between adjacent HF targets.
        p0 = p0 * 4 / 5;
        operationalHfTargetBps = 20000;
        assertTrue(_available(), "current target admits the minimum");
        operationalHfTargetBps = 18000;
        assertFalse(_available(), "new target loses the minimum");
        operationalHfTargetBps = 20000;
        assertTrue(_available(), "restoring the target restores the quote");
    }

    function testArbitrumHfTargetRechecksMinimumWithRealReserves() public {
        _selectArbitrum(516951710);
        _checkHfQuoteBoundary();
    }

    function testBaseHfTargetRechecksMinimumWithRealReserves() public {
        string memory rpc = vm.envOr("BASE_FORK_RPC_URL",string(""));
        if (bytes(rpc).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS",false), "missing Base fork");
            vm.skip(true); return;
        }
        vm.createSelectFork(rpc,50535622);
        assertEq(block.chainid,8453);
        marketRisk = new UniswapV3MarketRisk(address(this));
        // BGD Labs Aave Address Book, AaveV3Base and AaveV3BaseAssets.
        approvedAaveProvider = 0xe20fCBdBfFC4Dd138cE8b2E6FBb6CB49777ad64D;
        pool = MinimumHedgeLiquidityTest(approvedAaveProvider).getPool();
        approvedAavePool = pool;
        weth = 0x4200000000000000000000000000000000000006;
        usdc = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
        _readLiveReserves();
        _checkHfQuoteBoundary();
    }

    function testActualArbitrumZeroLtvCollateralCannotCount() public {
        _selectArbitrum(527795075);
        uint256[15] memory collateral = MinimumHedgeLiquidityTest(pool).getReserveData(usdc);
        assertEq(uint16(collateral[0]), 0, "native USDC collateral LTV at this block");
        assertFalse(_available(), "active reserves still cannot finance the hedge");
    }

    function testActualArbitrumReservesHaveRoomAndCloseAtOneUnitShort() public {
        _selectArbitrum(516951710);
        assertTrue(_available(), "real Arbitrum reserve room");
        uint256 required = 5 * ((10e8 * uint256(1e18) - 1) / p0 + 1);
        vm.mockCall(
            pool, abi.encodeWithSignature("getVirtualUnderlyingBalance(address)", weth), abi.encode(required - 1)
        );
        assertFalse(_available(), "one less than the five-peer reserve bound");
        vm.clearMockedCalls();
        assertTrue(_available());
    }
}

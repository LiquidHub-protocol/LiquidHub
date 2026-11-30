// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {TreasuryPolicyLib, ITreasuryPolicyContext} from "./TreasuryPolicyLib.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ArbitrumUsdt0ConversionFeed} from "./ArbitrumUsdt0ConversionFeed.sol";
import {AutonomousCheck} from "./AutonomousErrors.sol";

import {IFeeSwapRouter, AutonomousRevenueLib} from "./AutonomousRevenueLib.sol";

interface ISettlementRoutes {
    function routeForSource(address source, address token) external view returns (address, uint24, bytes memory);
    function backups(address token) external view returns (address, address, uint32, address, uint24);
}

/// @notice Linked settlement logic. Approvals, execution and balance checks all occur in the Treasury.
library TreasurySettlementLib {
    using SafeERC20 for IERC20;
    error InsufficientPrimaryGas();
    event BackupRouteUsed(address indexed token, address indexed router, uint24 fee);

    struct Order {
        address token;
        address usdc;
        uint256 amount;
        uint256 minimum;
        uint160 priceLimit;
    }

    // Multihop routes can cross many ticks. Forward the available gas, retaining enough to detect
    // exhaustion. A primary failure close to its gas ceiling never authorizes a switch.
    uint256 private constant MIN_PRIMARY_GAS = 750_000;
    uint256 private constant GAS_RESERVE = 100_000;

    uint256 private constant MIN_SQRT_RATIO = 4295128739;
    uint256 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    /// @dev Both outputs use the same ratio of token base units. Oracle reads and decimal checks occur in bounds().
    function quoteConversionBounds(
        uint256 amountIn, uint256 assetPrice, uint256 settlementPrice, uint8 outScale, uint8 inScale,
        uint16 slippageBps, bool zeroForOne
    ) external pure returns (uint256 minUsdcOut, uint160 sqrtPriceLimitX96) {
        // Settlement base units per input base unit. Cancel equal decimal powers
        // before scaling, so neither an oracle price nor the input value is rounded away.
        uint256 numerator = assetPrice;
        uint256 denominator = settlementPrice;
        if (outScale > inScale) numerator *= 10 ** uint256(outScale - inScale);
        if (inScale > outScale) denominator *= 10 ** uint256(inScale - outScale);
        uint256 theo = Math.mulDiv(amountIn, numerator, denominator);
        minUsdcOut = Math.mulDiv(theo, 10000 - slippageBps, 10000);
        if (!zeroForOne) (numerator, denominator) = (denominator, numerator);
        uint256 oracleSqrtPriceX96 = Math.sqrt(Math.mulDiv(numerator, uint256(1) << 192, denominator));
        require(oracleSqrtPriceX96 > MIN_SQRT_RATIO && oracleSqrtPriceX96 < MAX_SQRT_RATIO, AutonomousCheck(0xc7ac5ffd));
        uint256 factor = zeroForOne ? 20000 - slippageBps : 20000 + slippageBps;
        uint256 limit = (oracleSqrtPriceX96 * factor) / 20000;
        if (limit <= MIN_SQRT_RATIO) limit = MIN_SQRT_RATIO + 1;
        if (limit >= MAX_SQRT_RATIO) limit = MAX_SQRT_RATIO - 1;
        sqrtPriceLimitX96 = uint160(limit);
    }

    function bountyBounds(uint8 kind, uint8 decimals)
        external
        pure
        returns (
            uint256 minAmount,
            uint256 maxAmount,
            uint256 minCap,
            uint256 maxCap,
            uint256 initialAmount,
            uint256 initialCap
        )
    {
        uint256 u = 10 ** uint256(decimals);
        if (kind == 0) return (u / 2, 5 * u, 5 * u, 50 * u, 2 * u, 6 * u);
        if (kind == 1) return (u * 2 / 100, u / 4, u / 2, 5 * u, u / 10, u);
        if (kind == 2) return (u * 5 / 100, u, u, 20 * u, u / 4, 5 * u);
        if (kind == 3) return (u * 5 / 100, u, u, 12 * u, u / 4, 3 * u);
        if (kind == 4) return (u / 10, 2 * u, u / 2, 8 * u, u / 2, 2 * u);
        revert TreasuryPolicyLib.PolicyInvalid();
    }

    function protectedBalance(AutonomousRevenueLib.State storage s, address usdc, uint256 reserveBps) external view returns (uint256) {
        uint256 balance = IERC20(usdc).balanceOf(address(this));
        require(balance >= s.accounted[usdc], AutonomousCheck(0x05435e06));
        uint256 unaccounted = balance - s.accounted[usdc];
        uint256 base = (unaccounted * reserveBps + s.remainder[address(this)]) / 10000;
        uint256 gov;
        if (s.policy.governance != address(0) && block.chainid==42161) {
            gov = (unaccounted * 50 + s.policy.allocationRemainder) / 10000;
            uint256 ceiling = 20 * (10 ** uint256(ITreasuryPolicyContext(address(this)).usdcDecimals()));
            uint256 remaining = ceiling > s.reserve[s.policy.governance] ? ceiling - s.reserve[s.policy.governance] : 0;
            if (gov > remaining) gov = remaining;
            if (gov > unaccounted - base) gov = unaccounted - base;
        }
        return s.totalReserve + base + gov;
    }

    function createStableComposite() external returns (address) {
        return address(new ArbitrumUsdt0ConversionFeed());
    }

    function settle(address implementation, ISettlementRoutes policy, address source, Order memory order)
        external returns (uint24 fee, uint256 received)
    {
        (address router, uint24 selectedFee, bytes memory path) = policy.routeForSource(source, order.token);
        (,,, address backup, uint24 backupFee) = policy.backups(order.token);
        if (backup != address(0) && (router != backup || selectedFee != backupFee || path.length == 66)) {
            bytes memory payload = abi.encodeWithSelector(TreasurySettlementLib.fill.selector, order, router, selectedFee, path);
            uint256 available = gasleft();
            if (available < MIN_PRIMARY_GAS + GAS_RESERVE) revert InsufficientPrimaryGas();
            uint256 offered = available - GAS_RESERVE;
            bool ok;
            assembly ("memory-safe") {
                ok := delegatecall(offered, implementation, add(payload, 32), mload(payload), 0, 32)
                received := mload(0)
                ok := and(ok, eq(returndatasize(), 32))
            }
            if (ok) return (selectedFee, received);
            // Include EIP-150 caps across library, router and pool frames.
            if (available - gasleft() >= offered - offered / 8) revert InsufficientPrimaryGas();
            router = backup;
            selectedFee = backupFee;
            path = bytes("");
        }
        received = _fill(order, router, selectedFee, path);
        if (backup != address(0) && router == backup && selectedFee == backupFee && path.length != 66)
            emit BackupRouteUsed(order.token, router, selectedFee);
        return (selectedFee, received);
    }

    function fill(Order memory order, address router, uint24 fee, bytes memory path) external returns (uint256) {
        return _fill(order, router, fee, path);
    }

    function _fill(Order memory order, address router, uint24 fee, bytes memory path) private returns (uint256 out) {
        IERC20 input = IERC20(order.token);
        IERC20 settlement = IERC20(order.usdc);
        uint256 beforeIn = input.balanceOf(address(this));
        uint256 beforeOut = settlement.balanceOf(address(this));
        require(order.token != order.usdc && order.amount != 0 && order.minimum != 0 && fee != 0
            && beforeIn >= order.amount, AutonomousCheck(0xf58e91a9));
        input.safeApprove(router, 0);
        input.safeApprove(router, order.amount);
        if (path.length == 66) {
            IFeeSwapRouter(router).exactInput(IFeeSwapRouter.ExactInputParams(
                path, address(this), block.timestamp, order.amount, order.minimum
            ));
        } else {
            require(path.length == 0 || path.length == 43, AutonomousCheck(0xd8bea72e));
            IFeeSwapRouter(router).exactInputSingle(IFeeSwapRouter.ExactInputSingleParams(
                order.token, order.usdc, fee, address(this), block.timestamp, order.amount, order.minimum, order.priceLimit
            ));
        }
        require(beforeIn - input.balanceOf(address(this)) == order.amount, AutonomousCheck(0x4d8d39b2));
        out = settlement.balanceOf(address(this)) - beforeOut;
        require(out >= order.minimum, AutonomousCheck(0x5814aad6));
        input.safeApprove(router, 0);
    }
}

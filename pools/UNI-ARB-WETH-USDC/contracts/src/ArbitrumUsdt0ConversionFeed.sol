// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {
    AggregatorV3Interface
} from "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

interface ISettlementPricePolicy {
    function feedFor(address token) external view returns (address);
    function backups(address token) external view returns (address, address, uint32, address, uint24);
}

interface IUnderlyingPrice {
    function underlyingFeed() external view returns (address);
}

interface ICamelotStableFactory {
    function poolByPair(address, address) external view returns (address);
}

interface ICamelotStableMarket {
    function globalState() external view returns (uint160, int24, uint16, uint16, uint16, uint8, uint8, bool);
    function timepoints(uint256) external view returns (bool, uint32, int56, uint160, uint88, int24, uint144);
    function getTimepoints(uint32[] calldata)
        external
        view
        returns (int56[] memory, uint160[] memory, uint112[] memory, uint256[] memory);
    function liquidity() external view returns (uint128);
    function token0() external view returns (address);
    function token1() external view returns (address);
}

interface ICurveStableFactory {
    function pool_list(uint256) external view returns (address);
}

interface ICurveStableMarket {
    function coins(uint256) external view returns (address);
    function balances(uint256) external view returns (uint256);
    function ma_exp_time() external view returns (uint256);
    function ma_last_time() external view returns (uint256);
    function price_oracle(uint256) external view returns (uint256);
}

/// @notice Read-only USD₮0 conversion price for Arbitrum. Two independent markets,
/// a USD anchor, real observation timestamps, and an upper bound on the size of each sale.
contract ArbitrumUsdt0ConversionFeed {
    error Unavailable();
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant USDT0 = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;
    address private constant CAMELOT = 0xa17aFCAb059F3C6751F5B64347b5a503C3291868;
    address private constant CAMELOT_FACTORY = 0x1a3c9B1d2F0529D97f2afC5136Cc23e58f1FD35B;
    address private constant CURVE = 0x49b720F1Aab26260BEAec93A7BeB5BF2925b2A8F;
    address private constant CURVE_FACTORY = 0x9AF14D26075f142eb3F292D5065EB3faa646167b;
    address private constant ANCHOR = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    ISettlementPricePolicy private immutable policy = ISettlementPricePolicy(msg.sender);
    uint8 public constant decimals = 8;

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        if (block.chainid != 42161) revert Unavailable();
        (uint256 a, uint256 first) = _camelot();
        (uint256 b, uint256 second) = _curve();
        if (a < 995e15 || b < 995e15 || a > 1005e15 || b > 1005e15 || Math.max(a, b) - Math.min(a, b) > 15e14) revert Unavailable();
        // The immutable Treasury policy selects the sealed USDC primary or its Safe-approved backup.
        address anchor = policy.feedFor(USDC);
        (address backup,,,,) = policy.backups(USDC);
        if (anchor != backup && IUnderlyingPrice(anchor).underlyingFeed() != ANCHOR) revert Unavailable();
        (uint80 round, int256 usd,, uint256 updated, uint80 answered) = AggregatorV3Interface(anchor).latestRoundData();
        uint256 oldest = Math.min(Math.min(first, second), updated);
        if (
            usd <= 0 || answered < round || updated > block.timestamp || oldest == 0 || oldest > block.timestamp
                || block.timestamp - oldest > 1 hours
        ) revert Unavailable();
        // The market ratio has 18 decimals. Always report USD with 8 decimals,
        // including when the Safe-approved USDC anchor uses a different precision.
        uint8 precision = AggregatorV3Interface(anchor).decimals();
        if (precision > 18) revert Unavailable();
        uint256 price = Math.mulDiv(Math.max(a, b), uint256(usd), 10 ** (uint256(precision) + 18 - decimals));
        if (price == 0 || price > uint256(type(int256).max)) revert Unavailable();
        return (round, int256(price), oldest, oldest, answered);
    }

    function _camelot() private view returns (uint256 price, uint256 updated) {
        ICamelotStableMarket m = ICamelotStableMarket(CAMELOT);
        if (
            ICamelotStableFactory(CAMELOT_FACTORY).poolByPair(USDC, USDT0) != CAMELOT || m.token0() != USDC
                || m.token1() != USDT0 || IERC20(USDC).balanceOf(CAMELOT) < 5000e6
                || IERC20(USDT0).balanceOf(CAMELOT) < 5000e6 || m.liquidity() < 1e12
        ) revert Unavailable();
        (, int24 spot,,, uint16 index,,, bool unlocked) = m.globalState();
        (bool initialized, uint32 written,,,,,) = m.timepoints(index);
        if (!unlocked || !initialized || written > block.timestamp) revert Unavailable();
        uint32[] memory windows = new uint32[](2);
        windows[0] = 3600;
        (int56[] memory ticks, uint160[] memory cumulatives,,) = m.getTimepoints(windows);
        int56 delta = ticks[1] - ticks[0];
        int56 mean = delta / 3600;
        if (delta < 0 && delta % 3600 != 0) --mean;
        uint160 liquidityDelta;
        unchecked {
            liquidityDelta = cumulatives[1] - cumulatives[0];
        }
        if (
            liquidityDelta == 0 || (uint256(3600) << 128) / (uint256(liquidityDelta) + 1) < 1e12 || mean < -50
                || mean > 50 || int256(spot) - mean < -15 || int256(spot) - mean > 15
        ) revert Unavailable();
        // Both tokens have six decimals. Invert the bounded V3 tick price to quote token1 in token0.
        price = 1e18;
        uint256 base = 10001e14;
        uint256 exponent = uint256(mean < 0 ? -int256(mean) : int256(mean));
        while (exponent != 0) {
            if ((exponent & 1) != 0) price = price * base / 1e18;
            base = base * base / 1e18;
            exponent >>= 1;
        }
        if (mean > 0) price = 1e36 / price;
        return (price, written);
    }

    function _curve() private view returns (uint256 price, uint256 updated) {
        ICurveStableMarket m = ICurveStableMarket(CURVE);
        if (
            ICurveStableFactory(CURVE_FACTORY).pool_list(155) != CURVE || m.coins(0) != USDC || m.coins(1) != USDT0
                || m.balances(0) < 5000e6 || m.balances(1) < 5000e6 || m.ma_exp_time() < 600 || m.ma_exp_time() > 3600
        ) revert Unavailable();
        updated = uint128(m.ma_last_time());
        if (updated > block.timestamp) revert Unavailable();
        price = m.price_oracle(0);
    }
}

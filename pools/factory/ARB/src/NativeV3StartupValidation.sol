// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.38;

import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {SealedConversionPolicy, IInstalledTreasuryAssets} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {RangeOperations} from "standard/RangeOperations.sol";
import {ProtocolAccountingLib} from "standard/ProtocolAccountingLib.sol";
import {RemoteNetworkTypes as N} from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {FactoryTypes as F, IPoolSuiteValidator} from "./FactoryTypes.sol";
import {NativeV3Dossier} from "./NativeV3Dossier.sol";
import {V3TickMath} from "./V3TickMath.sol";

interface IProtectionValidator {
    function dependencyRegistry() external view returns (address);
    function recordProtectionMarket(bytes32 configurationHash, G.Profile profile) external;
}
interface IProtectionDependencies {
    function dependencyRootCurrent(N.Config calldata config, bytes32 blockHash) external view returns (bool);
}
interface IProtectionBook {
    function instanceDependencyReview(bytes32 instance) external view returns (bytes32);
    function dependencyProofBlock(bytes32 review) external view returns (bytes32);
    function dependencyProofClear(bytes32 review) external view returns (bool);
    function suspendedDependencies(bytes32 key) external view returns (bool);
    function installationValidation() external view returns (IProtectionDependencies);
}
interface IProtectionPoolRegistry {
    function finalizedInstallation(bytes32 instance) external view returns (bool);
    function isModelQuarantined(bytes32 model) external view returns (bool);
    function authorization(bytes32 instance) external view returns (G.InstanceAuthorization memory);
    function model(bytes32 modelId) external view returns (G.ModelPublication memory, bool, uint64);
    function installationBook() external view returns (IProtectionBook);
    function configuration() external view returns (N.Config memory);
}

interface IStartupFactory {
    function feeAmountTickSpacing(uint24 fee) external view returns (int24);
    function getPool(address,address,uint24) external view returns (address);
}
interface IStartupMarket {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
    function tickSpacing() external view returns (int24);
    function slot0() external view returns (uint160,int24,uint16,uint16,uint16,uint8,bool);
    function observe(uint32[] calldata windows) external view returns (int56[] memory,uint160[] memory);
}
interface IStartupFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80,int256,uint256,uint256,uint80);
}

/// @notice Destination reads for native dossiers, repeated before an installation can activate.
/// Created by the received market-risk contract. Has no owner or stored configuration.
contract NativeV3StartupValidation {
    error StartupMarketUnavailable();
    uint256 private constant Q96 = 1 << 96;
    uint256 private constant BPS = 10_000;
    struct Asset { uint256 price; uint256 unit; }
    struct Market {
        Asset token0; Asset token1;
        uint160 spot; uint160 nearLower; uint160 nearUpper; uint160 farLower; uint160 farUpper;
        uint256 minRatio0; uint256 maxRatio0;
    }

    /// @notice Validate the installed family and exact dependency review without reusing its original install deadline.
    function observeProtectionMarket(address validator, bytes calldata raw, G.Profile profile, N.DependencyReview calldata review) external {
        F.PoolConfig memory config = abi.decode(raw, (F.PoolConfig));
        IProtectionPoolRegistry registry = IProtectionPoolRegistry(IProtectionValidator(validator).dependencyRegistry());
        (G.ModelPublication memory model, bool admitted,) = registry.model(config.modelId);
        if (!admitted || model.validator != validator || model.profile != profile || model.validatorCodeHash != validator.codehash
            || model.factory.codehash != model.factoryCodeHash || !registry.finalizedInstallation(config.instanceId)
            || registry.isModelQuarantined(config.modelId)
            || registry.authorization(config.instanceId).request.configurationHash != keccak256(raw)) revert StartupMarketUnavailable();
        IProtectionBook book = registry.installationBook();
        bytes32 reviewHash = keccak256(abi.encode(review));
        if (book.instanceDependencyReview(config.instanceId) != reviewHash || !book.dependencyProofClear(reviewHash)
            || !book.installationValidation().dependencyRootCurrent(registry.configuration(), book.dependencyProofBlock(reviewHash)))
            revert StartupMarketUnavailable();
        for (uint256 i; i < review.keys.length; ++i) {
            if (book.suspendedDependencies(review.keys[i])) revert StartupMarketUnavailable();
        }
        IPoolSuiteValidator(validator).validateConfiguration(raw, profile);
        IProtectionValidator(validator).recordProtectionMarket(keccak256(raw), profile);
    }

    function dossierReady(bytes calldata raw,G.Profile profile,address settlement,address factory,address treasury)
        external view returns (bool)
    {
        F.PoolConfig memory c = abi.decode(raw,(F.PoolConfig));
        if (!NativeV3Dossier.operatorValid(raw,c))
            return false;
        IStartupMarket pool = IStartupMarket(c.dexPool);
        if (c.dexPool.code.length == 0 || c.token0.code.length == 0 || c.token1.code.length == 0
            || c.decimals0 > 18 || c.decimals1 > 18
            || IStartupFactory(factory).getPool(c.token0,c.token1,c.fee) != c.dexPool
            || pool.token0() != c.token0 || pool.token1() != c.token1 || pool.fee() != c.fee
            || IERC20Metadata(c.token0).decimals() != c.decimals0 || IERC20Metadata(c.token1).decimals() != c.decimals1
            || !NativeV3Dossier.conversionTerms(c,settlement,10 ** uint256(IERC20Metadata(settlement).decimals()))
            || !NativeV3Dossier.strategyTerms(c,profile,settlement)) return false;
        int24 spacing = IStartupFactory(factory).feeAmountTickSpacing(c.fee);
        if (pool.tickSpacing() != spacing || !NativeV3Dossier.widthsFit(c.strategyConfig,spacing)) return false;
        for (uint256 i; i < 2; ++i) {
            bool first = i == 0;
            address token = first ? c.token0 : c.token1;
            // Settlement USDC has no pool-specific conversion. The LP wrapper is independently
            // qualified; Treasury pricing is checked at both trade sizes using its own effective feed.
            if (token == settlement) continue;
            if (!SealedConversionPolicy.matches(IInstalledTreasuryAssets(treasury),token,
                settlement,first ? c.feed0 : c.feed1,first ? c.maxAge0 : c.maxAge1,
                first ? c.token0Route : c.token1Route,c.conversionSlippageBps[i])) return false;
        }
        NativeV3Dossier.Strategy memory s = abi.decode(c.strategyConfig,(NativeV3Dossier.Strategy));
        if (!_checkpointAvailable(pool,s)) revert StartupMarketUnavailable();
        Market memory m;
        m.token0 = Asset(_price(c.feed0,c.maxAge0),10 ** uint256(c.decimals0));
        m.token1 = Asset(_price(c.feed1,c.maxAge1),10 ** uint256(c.decimals1));
        if (m.token0.price == 0 || m.token1.price == 0 || !_initialRanges(pool,s,spacing,m,profile == G.Profile.DN))
            revert StartupMarketUnavailable();
        RangeOperations.PriceCache memory prices = RangeOperations.PriceCache(
            uint128(m.token0.price),uint128(m.token1.price),m.spot,0,0,true
        );
        if (ProtocolAccountingLib._deviationExceeds(prices,NativeV3Dossier.INITIAL_ORACLE_DEVIATION_BPS,c.decimals0,c.decimals1))
            revert StartupMarketUnavailable();
        if (profile == G.Profile.STABLE) {
            uint256 higher = Math.max(m.token0.price,m.token1.price);
            if (Math.mulDiv(higher - Math.min(m.token0.price,m.token1.price),BPS,higher) > 200) revert StartupMarketUnavailable();
        }
        uint256 ceiling = Math.min(c.maxDepositUsdE8,uint256(c.maxPoolTvlUsd) * 1e8);
        if (ceiling < c.minDepositUsdE8 || ceiling == 0) return false;
        uint256 amount1 = _maxAmount(ceiling,m.token1);
        // The native DN vault accepts only token1 and must supply collateral and borrow token0.
        uint256 ltv = profile == G.Profile.DN ? NativeV3Dossier.initialBorrowLtv(c) : 0;
        if (_investable(m,0,amount1,c.minDepositUsdE8,ltv)) return true;
        if (profile == G.Profile.DN) revert StartupMarketUnavailable();
        uint256 amount0 = _maxAmount(ceiling,m.token0);
        if (_investable(m,amount0,0,c.minDepositUsdE8,0)) return true;
        // When a single-token amount cannot land inside a narrow interval, try two-sided deposits.
        amount0 = _maxAmount(ceiling / 2,m.token0);
        amount1 = _maxAmount(ceiling - _value(amount0,m.token0),m.token1);
        if (_investable(m,amount0,amount1,c.minDepositUsdE8,0)) return true;
        amount1 = _maxAmount(ceiling / 2,m.token1);
        amount0 = _maxAmount(ceiling - _value(amount1,m.token1),m.token0);
        if (!_investable(m,amount0,amount1,c.minDepositUsdE8,0)) revert StartupMarketUnavailable();
        return true;
    }

    function _price(address feed,uint32 maxAge) private view returns (uint256) {
        if (feed.code.length == 0 || IStartupFeed(feed).decimals() != 8) return 0;
        (uint80 round,int256 answer,,uint256 updated,uint80 answered) = IStartupFeed(feed).latestRoundData();
        if (answer <= 0 || uint256(answer) > type(uint128).max || updated == 0 || updated > block.timestamp
            || block.timestamp - updated > maxAge || answered < round) return 0;
        return uint256(answer);
    }

    function _checkpointAvailable(IStartupMarket pool,NativeV3Dossier.Strategy memory s) private view returns (bool) {
        // Match ProtocolAccountingLib.canonicalTwaps for the current epoch, including its boundary offset.
        uint32 endAgo = uint32(block.timestamp % s.epoch);
        uint32[] memory windows = new uint32[](3);
        windows[0] = endAgo + s.strategic;
        windows[1] = endAgo + s.tactical;
        windows[2] = endAgo;
        try pool.observe(windows) returns (int56[] memory ticks,uint160[] memory secondsPerLiquidity) {
            return ticks.length == 3 && secondsPerLiquidity.length == 3
                && _validCumulative(ticks[2],ticks[0],s.strategic)
                && _validCumulative(ticks[2],ticks[1],s.tactical);
        } catch { return false; }
    }

    function _validCumulative(int56 end,int56 start,uint32 horizon) private pure returns (bool) {
        int256 delta = int256(end) - start;
        int256 duration = int256(uint256(horizon));
        return delta >= int256(V3TickMath.MIN_TICK) * duration && delta <= int256(V3TickMath.MAX_TICK) * duration;
    }

    function _initialRanges(IStartupMarket pool,NativeV3Dossier.Strategy memory s,int24 spacing,Market memory m,bool dn)
        private view returns (bool)
    {
        (uint160 spot,int24 tick,,,,,bool unlocked) = pool.slot0();
        // RangeStrategyEngine limits the center shift to halfWidth * skew / BPS plus one tick spacing.
        int24 near = int24(uint24(s.minWidth - uint256(s.minWidth) * s.skew / BPS)) - spacing;
        int24 far = int24(uint24(s.maxWidth + uint256(s.maxWidth) * s.skew / BPS)) + spacing;
        if (!unlocked || near <= 0 || tick - near <= V3TickMath.MIN_TICK || tick + near >= V3TickMath.MAX_TICK) return false;
        int24 farLower = tick - far < V3TickMath.MIN_TICK ? V3TickMath.MIN_TICK : tick - far;
        int24 farUpper = tick + far > V3TickMath.MAX_TICK ? V3TickMath.MAX_TICK : tick + far;
        m.spot = spot;
        m.nearLower = V3TickMath.getSqrtRatioAtTick(tick - near);
        m.nearUpper = V3TickMath.getSqrtRatioAtTick(tick + near);
        if (spot <= m.nearLower || spot >= m.nearUpper) return false;
        m.farLower = V3TickMath.getSqrtRatioAtTick(farLower);
        m.farUpper = V3TickMath.getSqrtRatioAtTick(farUpper);
        // Each native range manager checks its live tick against the five-minute TWAP when
        // refreshing deposit prices. DN also sizes its initial borrow and swap at this TWAP.
        int24 twapTick = _fiveMinuteTick(pool);
        if (int256(tick) - twapTick > 50 || int256(twapTick) - tick > 50) return false;
        int24 ratioTick = dn ? twapTick : tick;
        uint160 ratioSqrt = dn ? V3TickMath.getSqrtRatioAtTick(ratioTick) : spot;
        m.minRatio0 = RangeOperations.calculateOptimalRatio(farLower,tick + near,ratioTick,ratioSqrt);
        m.maxRatio0 = RangeOperations.calculateOptimalRatio(tick - near,farUpper,ratioTick,ratioSqrt);
        return m.minRatio0 > 0 && m.maxRatio0 < BPS;
    }

    function _fiveMinuteTick(IStartupMarket pool) private view returns (int24 result) {
        uint32[] memory windows = new uint32[](2);
        windows[0] = 300;
        (int56[] memory ticks,uint160[] memory liquiditySeconds) = pool.observe(windows);
        if (ticks.length != 2 || liquiditySeconds.length != 2 || !_validCumulative(ticks[1],ticks[0],300))
            revert StartupMarketUnavailable();
        int56 delta = ticks[1] - ticks[0];
        result = int24(delta / 300);
        if (delta < 0 && delta % 300 != 0) --result;
    }

    function _maxAmount(uint256 ceiling,Asset memory token) private pure returns (uint256) {
        // Largest amount whose floored USD E8 valuation does not exceed the inclusive ceiling.
        return Math.mulDiv(ceiling + 1,token.unit,token.price,Math.Rounding.Up) - 1;
    }

    function _value(uint256 amount,Asset memory token) private pure returns (uint256) {
        return Math.mulDiv(amount,token.price,token.unit);
    }

    function _investable(Market memory m,uint256 amount0,uint256 amount1,uint256 minimum,uint256 ltv)
        private pure returns (bool)
    {
        uint256 value = _value(amount0,m.token0) + _value(amount1,m.token1);
        if (value < minimum || value == 0) return false;
        (uint256 low0,) = _positionBalances(m,amount0,amount1,m.minRatio0,ltv);
        (,uint256 low1) = _positionBalances(m,amount0,amount1,m.maxRatio0,ltv);
        // V3 periphery's in-range liquidity and rounded-down recoverable principal. Widening the
        // range minimizes liquidity; narrowing it minimizes what that liquidity returns on each side.
        uint256 liquidity = Math.min(
            Math.mulDiv(low0,Math.mulDiv(m.spot,m.farUpper,Q96),m.farUpper - m.spot),
            Math.mulDiv(low1,Q96,m.spot - m.farLower)
        );
        if (liquidity == 0 || liquidity > type(uint128).max) return false;
        uint256 principal0 = RangeOperations.getAmount0ForLiquidity(m.spot,m.nearUpper,uint128(liquidity));
        uint256 principal1 = RangeOperations.getAmount1ForLiquidity(m.nearLower,m.spot,uint128(liquidity));
        // Positive credited USD E8 covers the native vault's 1e6 dead shares at 1e10 shares per E8.
        return principal0 != 0 && principal1 != 0 && _value(principal0,m.token0) + _value(principal1,m.token1) > 0;
    }

    function _positionBalances(Market memory m,uint256 a0,uint256 a1,uint256 ratio,uint256 ltv)
        private pure returns (uint256,uint256)
    {
        if (ltv != 0) {
            // Native initial DN hedge, before any incumbent debt or LP exists, with hedge target 100%.
            uint256 collateralUsd = Math.mulDiv(_value(a1,m.token1) * ratio / BPS,BPS,ltv + ratio * (BPS - ltv) / BPS);
            uint256 collateral = Math.mulDiv(collateralUsd,m.token1.unit,m.token1.price);
            uint256 borrow = Math.mulDiv(collateralUsd * ltv / BPS,m.token0.unit,m.token0.price);
            if (collateral == 0 || collateral >= a1 || borrow == 0) return (0,0);
            a0 = borrow;
            a1 -= collateral;
        }
        uint256 v0 = _value(a0,m.token0);
        uint256 target0 = (v0 + _value(a1,m.token1)) * ratio / BPS;
        bool sell0 = v0 > target0;
        Asset memory sold = sell0 ? m.token0 : m.token1;
        Asset memory bought = sell0 ? m.token1 : m.token0;
        uint256 input = Math.mulDiv(sell0 ? v0 - target0 : target0 - v0,sold.unit,sold.price);
        // Use the native deposit's oracle floor after its 100 bps slippage allowance.
        uint256 output = Math.mulDiv(input,sold.price * bought.unit,bought.price * sold.unit) * 9900 / BPS;
        return sell0 ? (a0 - input,a1 + output) : (a0 + output,a1 - input);
    }
}

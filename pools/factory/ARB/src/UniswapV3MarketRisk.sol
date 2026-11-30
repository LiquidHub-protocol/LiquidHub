// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.38;
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {V3TickMath as TickMath} from "./V3TickMath.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {FactoryTypes as F} from "./FactoryTypes.sol";
import {NativeV3Dossier} from "./NativeV3Dossier.sol";
import {NativeV3StartupValidation} from "./NativeV3StartupValidation.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
interface IRiskAaveProvider { function getPool() external view returns(address); }
interface IRiskAavePool {
    function ADDRESSES_PROVIDER() external view returns(address);
    function getReserveNormalizedIncome(address asset) external view returns(uint256);
}
interface IRiskScaledDebt { function scaledTotalSupply() external view returns (uint256); }
interface IRiskFloorGate {
    function approvedAaveProvider() external view returns (address);
    function approvedAavePool() external view returns (address);
}
interface IRiskConversionTreasury {
    function assetSealed(address token) external view returns (bool);
    function conversionRouters(address token) external view returns (address);
    function swapRouter() external view returns (address);
    function swapFeeds(address token) external view returns (address);
    function swapFeedMaxAges(address token) external view returns (uint32);
    function effectiveConversionFeed(address token) external view returns (address);
    function conversionFallback() external view returns (address);
    function conversionPath(address token) external view returns (bytes memory);
    function swapPoolFees(address token) external view returns (uint24);
    function swapFeedSlippageBps(address token) external view returns (uint16);
}
interface IRiskApprovedBackup {
    function backups(address token) external view returns(address,address,uint32,address,uint24);
}
interface IRiskConversionFactory {
    function getPool(address,address,uint24) external view returns (address);
    function factory() external view returns (address);
}
interface IRiskConversionFeed {
    function latestRoundData() external view returns (uint80,int256,uint256,uint256,uint80);
    function decimals() external view returns (uint8);
}

interface IV3RiskPool {
    function token0() external view returns(address);
    function token1() external view returns(address);
    function fee() external view returns(uint24);
    function ticks(int24) external view returns (uint128,int128,uint256,uint256,int56,uint160,uint32,bool);
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function liquidity() external view returns (uint128);
    function tickSpacing() external view returns (int24);
    function observe(uint32[] calldata secondsAgos) external view returns (int56[] memory, uint160[] memory);
}

interface IRiskRegistry {
    function marketAccountingVaultCount(address market) external view returns (uint256);
    function marketAccountingVaultAt(address market, uint256 index) external view returns (address);
}

interface IRiskVault {
    function rangeManager() external view returns (address);
    function marketPortfolioValueAtPrices(uint128 price0, uint128 price1) external view returns (uint256);
    function pendingDepositTotals() external view returns (uint256 amount0, uint256 amount1);
}

interface IRiskRange {
    function pool() external view returns (address);
    function positionManager() external view returns (address);
    function getOwnerPositions() external view returns (uint256[] memory);
}

interface IRiskPositions {
    function positions(uint256 tokenId)
        external
        view
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128);
}

/// @notice A conservative executable capacity bound inside the CURRENT tick
/// interval, capped again to a 0.3% price move. Never extrapolates gross TVL into
/// depth. All Liquid Hub in-range LP liquidity is subtracted before the bound.
contract UniswapV3MarketRisk {
    uint256 private constant Q96 = 2 ** 96;
    uint256 public constant MIN_TVL_USD_E8 = 50_000e8;
    uint256 public constant MAX_ADDITIONAL_PRICE_IMPACT_BPS = 30;
    address public immutable registry;
    NativeV3StartupValidation public immutable startupValidation;

    constructor(address registry_) {
        require(registry_.code.length != 0);
        registry = registry_;
        startupValidation = new NativeV3StartupValidation();
    }

    function capacity(
        address pool,
        address token0,
        address token1,
        uint8 decimals0,
        uint8 decimals1,
        uint256 price0,
        uint256 price1
    ) external view returns (uint256 tvlUsdE8, uint256 exitCapacityUsdE8, uint256 existingCapitalUsdE8) {
        require(price0 != 0 && price1 != 0 && price0 <= type(uint128).max && price1 <= type(uint128).max, "price range");
        IV3RiskPool market = IV3RiskPool(pool);
        (uint160 sqrtPrice, int24 tick,,,,, bool unlocked) = market.slot0();
        require(unlocked && sqrtPrice > 0, "pool locked");
        tvlUsdE8 = Math.mulDiv(IERC20(token0).balanceOf(pool), price0, 10 ** decimals0)
            + Math.mulDiv(IERC20(token1).balanceOf(pool), price1, 10 ** decimals1);
        require(tvlUsdE8 >= MIN_TVL_USD_E8, "TVL below filter");
        uint256 liquidity = _historicalLiquidity(market, tick, market.liquidity());
        uint256 ownLiquidity;
        uint256 count = IRiskRegistry(registry).marketAccountingVaultCount(pool);
        for (uint256 i; i < count; ++i) {
            address vault = IRiskRegistry(registry).marketAccountingVaultAt(pool, i);
            address manager = IRiskVault(vault).rangeManager();
            if (IRiskRange(manager).pool() != pool) continue;
            existingCapitalUsdE8 += IRiskVault(vault).marketPortfolioValueAtPrices(uint128(price0), uint128(price1));
            // Deposits awaiting the next mint reserve the same market depth as
            // invested capital. Otherwise several vaults could each admit a
            // pending deposit against one shared envelope.
            (uint256 pending0, uint256 pending1) = IRiskVault(vault).pendingDepositTotals();
            existingCapitalUsdE8 += Math.mulDiv(pending0, price0, 10 ** decimals0)
                + Math.mulDiv(pending1, price1, 10 ** decimals1);
            uint256[] memory ids = IRiskRange(manager).getOwnerPositions();
            address npm = IRiskRange(manager).positionManager();
            for (uint256 j; j < ids.length; ++j) {
                (,,,,, int24 tickLower, int24 tickUpper, uint128 amount,,,,) = IRiskPositions(npm).positions(ids[j]);
                if (tick >= tickLower && tick < tickUpper) ownLiquidity += amount;
            }
        }
        require(liquidity > ownLiquidity, "no external active liquidity");
        liquidity -= ownLiquidity;
        int24 spacing = market.tickSpacing();
        require(spacing > 0, "spacing");
        int24 lowerTick = (tick / spacing) * spacing;
        if (tick < 0 && tick % spacing != 0) lowerTick -= spacing;
        int24 upperTick = lowerTick + spacing;
        require(lowerTick >= TickMath.MIN_TICK && upperTick <= TickMath.MAX_TICK, "tick edge");
        uint256 lower = TickMath.getSqrtRatioAtTick(lowerTick);
        uint256 upper = TickMath.getSqrtRatioAtTick(upperTick);
        // sqrt boundaries of +/-0.3% would allow about half that relative sqrt
        // move. Using 0.1% here is deliberately tighter and rounds toward safety.
        uint256 impactLower = Math.mulDiv(sqrtPrice, 9990, 10000);
        uint256 impactUpper = Math.mulDiv(sqrtPrice, 10010, 10000);
        if (lower < impactLower) lower = impactLower;
        if (upper > impactUpper) upper = impactUpper;
        uint256 amount0 = Math.mulDiv(Math.mulDiv(liquidity, Q96, lower), uint256(sqrtPrice) - lower, sqrtPrice);
        uint256 amount1 = Math.mulDiv(liquidity, upper - uint256(sqrtPrice), Q96);
        uint256 capacity0 = Math.mulDiv(amount0, price0, 10 ** decimals0);
        uint256 capacity1 = Math.mulDiv(amount1, price1, 10 ** decimals1);
        exitCapacityUsdE8 = capacity0 < capacity1 ? capacity0 : capacity1;
        require(exitCapacityUsdE8 != 0, "zero measured capacity");
    }

    /// @dev Price and depth use the same native V3 observations. Adding LP for
    /// just one transaction cannot replace five/fifteen/sixty-minute depth with
    /// the temporarily inflated spot liquidity. Current LH liquidity is then
    /// subtracted from this smaller bound; a changing LP mix may delay entry.
    function _historicalLiquidity(IV3RiskPool market, int24 tick, uint256 current)
        private
        view
        returns (uint256 bounded)
    {
        bounded = current;
        uint32[] memory windows = new uint32[](4);
        windows[0] = 3600;
        windows[1] = 900;
        windows[2] = 300;
        windows[3] = 0;
        (int56[] memory cumulative, uint160[] memory secondsPerLiquidity) = market.observe(windows);
        require(cumulative.length == 4 && secondsPerLiquidity.length == 4, "TWAP unavailable");
        for (uint256 i; i < 3; ++i) {
            int56 delta = cumulative[3] - cumulative[i];
            int56 duration = int56(uint56(windows[i]));
            int56 mean = delta / duration;
            if (delta < 0 && delta % duration != 0) --mean;
            int256 deviation = int256(tick) - int256(mean);
            if (deviation < 0) deviation = -deviation;
            require(deviation <= 50, "TWAP spot deviation");
            uint160 deltaLiquidity;
            unchecked {
                deltaLiquidity = secondsPerLiquidity[3] - secondsPerLiquidity[i];
            }
            require(deltaLiquidity != 0, "liquidity TWAP unavailable");
            // Adding one unit to the fixed-point cumulative delta rounds the
            // capacity toward safety rather than upward on division dust.
            uint256 meanLiquidity = Math.mulDiv(uint256(windows[i]), uint256(1) << 128, uint256(deltaLiquidity) + 1);
            if (meanLiquidity < bounded) bounded = meanLiquidity;
        }
    }
    /// @notice Check source-level economics and every hop of a newly shared conversion policy.
    function dossierConfigurationValid(bytes calldata raw, G.Profile profile, address stable,address factory,address treasuryAddress,
        address aaveProvider, address approvedAavePool)
        external view returns (bool)
    {
        if (!startupValidation.dossierReady(raw,profile,stable,factory,treasuryAddress)) return false;
        F.PoolConfig memory c = abi.decode(raw, (F.PoolConfig));
        if (profile == G.Profile.DN && (c.token1 != stable || !_validateAave(c,aaveProvider,approvedAavePool,
            _freshPrice(c.feed0,c.maxAge0),_freshPrice(c.feed1,c.maxAge1)))) return false;
        // A remote dossier receipt attests the same qualified route as a local proposal.
        // A temporarily unavailable price or market reverts; it cannot establish permanent ineligibility.
        _validateConversionRoutes(c,factory,treasuryAddress,stable);
        return true;
    }

    function validateConversionRoutes(bytes calldata raw, address factory, address treasury, address stable) external view {
        _validateConversionRoutes(abi.decode(raw,(F.PoolConfig)),factory,treasury,stable);
    }

    /// @notice Reuse the factory route qualification for the chain Treasury before its first pool exists.
    function validateNativeConversion(address treasury,address token,address stable,address nativeFeed,
        address stableFeed,uint24 fee,uint128 maxInput) external view {
        F.PoolConfig memory c;
        c.token0 = token; c.token1 = stable; c.feed0 = nativeFeed; c.feed1 = stableFeed;
        c.maxAge0 = 2 days; c.maxAge1 = 2 days;
        c.decimals0 = IERC20Metadata(token).decimals(); c.decimals1 = IERC20Metadata(stable).decimals();
        c.token0Route = abi.encodePacked(token,fee,stable);
        c.conversionMaxInput[0] = maxInput; c.conversionMinUsdc[0] = 10 ** c.decimals1;
        c.conversionCooldown[0] = 1 hours; c.conversionSlippageBps[0] = 100;
        address router = IRiskConversionTreasury(treasury).swapRouter();
        _validateConversionRoutes(c,IRiskConversionFactory(router).factory(),treasury,stable);
    }

    struct ConversionMarket {
        address token;
        address stable;
        uint256 tokenUnit;
        uint256 unit;
        uint256 usd;
        uint256 stableUsd;
        uint256 maxInput;
        uint16 slippage;
    }

    function _validateConversionRoutes(F.PoolConfig memory c,address factory,address treasury,address stable) private view {
        IRiskConversionTreasury policy = IRiskConversionTreasury(treasury);
        uint256 unit = 10 ** IERC20Metadata(stable).decimals();
        if (!NativeV3Dossier.conversionTerms(c,stable,unit)) revert InvalidConfiguration();
        for (uint8 i; i < 2; ++i) {
            address token = i == 0 ? c.token0 : c.token1;
            bytes memory path = i == 0 ? c.token0Route : c.token1Route;
            if (token == stable) continue;
            bool installed = policy.assetSealed(token);
            uint256 usd = installed ? _installedPrice(policy,token)
                : _freshPrice(i == 0 ? c.feed0 : c.feed1, i == 0 ? c.maxAge0 : c.maxAge1);
            uint256 settlementUsd = policy.assetSealed(stable) ? _installedPrice(policy,stable)
                : c.token0 == stable ? _freshPrice(c.feed0,c.maxAge0)
                : c.token1 == stable ? _freshPrice(c.feed1,c.maxAge1)
                : _freshPrice(policy.swapFeeds(stable), policy.swapFeedMaxAges(stable));
            ConversionMarket memory market = ConversionMarket(token,stable,10 ** (i == 0 ? c.decimals0 : c.decimals1),
                unit,usd,settlementUsd,c.conversionMaxInput[i],c.conversionSlippageBps[i]);
            if (!installed) {
                if (path.length == 0) revert InvalidConfiguration();
                _qualifyConversion(path,factory,market);
                continue;
            }
            market.slippage = policy.swapFeedSlippageBps(token);
            bytes memory sealedPath = policy.conversionPath(token);
            if (sealedPath.length == 0) sealedPath = abi.encodePacked(token,policy.swapPoolFees(token),stable);
            if (path.length != 0 && (keccak256(path) != keccak256(sealedPath) || c.conversionSlippageBps[i] != market.slippage
                || policy.swapFeeds(token) != (i == 0 ? c.feed0 : c.feed1) || policy.swapFeedMaxAges(token) != (i == 0 ? c.maxAge0 : c.maxAge1)))
                revert InvalidConfiguration();
            address router = policy.conversionRouters(token);
            if (router == address(0)) router = policy.swapRouter();
            try this.qualifyRouter(router,sealedPath,market) { continue; } catch {}
            (,,,address backup,uint24 fee) = IRiskApprovedBackup(policy.conversionFallback()).backups(token);
            if (backup == address(0) || fee == 0) revert InvalidConfiguration();
            this.qualifyRouter(backup,abi.encodePacked(token,fee,stable),market);
        }
    }

    /// @dev The external view boundary isolates unavailable primary factory, market and history reads.
    function qualifyRouter(address router,bytes calldata path,ConversionMarket calldata market) external view {
        _qualifyConversion(path,IRiskConversionFactory(router).factory(),market);
    }

    function _qualifyConversion(bytes memory path,address factory,ConversionMarket memory m) private view {
        uint256 oracleRatio = m.usd * m.unit;
        uint256 inverseRatio = m.stableUsd * m.tokenUnit;
        bool down = m.token < m.stable;
        uint256 limit = Math.sqrt(Math.mulDiv(down ? oracleRatio : inverseRatio, Q96*Q96,
            down ? inverseRatio : oracleRatio)) * (down ? 20000-m.slippage : 20000+m.slippage) / 20000;
        uint256 smallInput = Math.mulDiv(2*m.unit,inverseRatio,oracleRatio,Math.Rounding.Up);
        for (uint8 sample; sample < 2; ++sample) {
            uint256 input = sample == 0 ? smallInput : m.maxInput;
            uint256 expected = Math.mulDiv(Math.mulDiv(input,m.usd,m.tokenUnit),m.unit,m.stableUsd);
            uint256 floor = Math.mulDiv(expected,10000-m.slippage,10000);
            (uint256 output,uint256 terminal) = _routeQuote(path,m.token,m.stable,factory,input);
            if (floor < (sample == 0 ? m.unit : 25*m.unit) || output < floor
                || (path.length == 43 && (down ? terminal <= limit : terminal >= limit))) revert InvalidConfiguration();
        }
    }

    function _installedPrice(IRiskConversionTreasury policy,address token) private view returns(uint256) {
        address feed = policy.effectiveConversionFeed(token);
        uint256 price = _readPrice(feed,policy.swapFeedMaxAges(token));
        uint8 decimals = IRiskConversionFeed(feed).decimals();
        if (decimals > 18) revert InvalidConfiguration();
        uint256 usd = Math.mulDiv(price,1e8,10**uint256(decimals));
        if (usd == 0) revert InvalidConfiguration();
        return usd;
    }

    function _freshPrice(address feed, uint32 age) private view returns (uint256) {
        if (IRiskConversionFeed(feed).decimals()!=8) revert InvalidConfiguration();
        return _readPrice(feed,age);
    }

    function _readPrice(address feed,uint32 age) private view returns(uint256) {
        (uint80 round,int256 answer,,uint256 updated,uint80 answered) = IRiskConversionFeed(feed).latestRoundData();
        if (answer <= 0 || updated == 0 || updated > block.timestamp || block.timestamp - updated > age
            || answered < round) revert InvalidConfiguration();
        return uint256(answer);
    }

    function _routeQuote(bytes memory route, address first, address stable, address factory, uint256 amount)
        private view returns (uint256 output, uint256 terminal)
    {
        if (route.length != 43 && route.length != 66) revert InvalidConfiguration();
        address start;
        assembly ("memory-safe") { start := shr(96,mload(add(route,32))) }
        if (start != first) revert InvalidConfiguration();
        for (uint256 off; off + 43 <= route.length; off += 23) {
            uint24 fee; address next;
            assembly ("memory-safe") {
                fee := shr(232,mload(add(add(route,52),off)))
                next := shr(96,mload(add(add(route,55),off)))
            }
            address pool = IRiskConversionFactory(factory).getPool(start,next,fee);
            if (start == next || fee == 0 || fee >= 1_000_000 || pool.code.length == 0) revert InvalidConfiguration();
            if (amount != 0) (amount, terminal) = _quoteHop(IV3RiskPool(pool), start, next, fee, amount);
            start = next;
        }
        if (start != stable) revert InvalidConfiguration();
        return (amount,terminal);
    }

    /// @dev Lower bound at persistent liquidity through the current and at most one adjacent tick interval.
    /// Subtract the fee and round received tokens down. Never assume liquidity beyond the measured ticks.
    function _quoteHop(IV3RiskPool pool, address from, address to, uint24 fee, uint256 amount)
        private view returns (uint256 output, uint256 terminal)
    {
        bool down = from == pool.token0();
        if (down ? to != pool.token1() : from != pool.token1() || to != pool.token0()) revert InvalidConfiguration();
        (uint160 spot,int24 tick,,,,,bool unlocked) = pool.slot0();
        uint256 current = pool.liquidity();
        int24 spacing = pool.tickSpacing();
        if (!unlocked || spot == 0 || current == 0 || spacing <= 0) revert InvalidConfiguration();
        uint256 depth = _historicalLiquidity(pool,tick,current);
        uint256 net = Math.mulDiv(amount, 1_000_000 - fee, 1_000_000);
        int24 lower = tick / spacing * spacing;
        if (tick < 0 && tick % spacing != 0) lower -= spacing;
        int24 boundary = down ? lower : lower + spacing;
        uint256 next = _quoteSqrt(spot,depth,net,down);
        uint256 limit = TickMath.getSqrtRatioAtTick(boundary);
        terminal = next;
        if (down ? next < limit : next > limit) {
            (,int128 change,,,,,,) = pool.ticks(boundary);
            int256 adjacent = int256(current) + (down ? -int256(change) : int256(change));
            if (adjacent <= 0) revert InvalidConfiguration();
            if (uint256(adjacent) < depth) depth = uint256(adjacent);
            // The actual router charges/rounds per step. One input and one output unit
            // conservatively cover additional rounding at the single allowed crossing.
            if (net <= 2) revert InvalidConfiguration();
            next = _quoteSqrt(spot,depth,net-2,down);
            limit = TickMath.getSqrtRatioAtTick(down ? boundary-spacing : boundary+spacing);
            // Use the full input to check that even its rounding margin cannot enter a third interval.
            uint256 furthest = _quoteSqrt(spot,depth,net,down);
            terminal = furthest;
            if (down ? furthest < limit : furthest > limit) revert InvalidConfiguration();
        }
        output = down ? Math.mulDiv(depth, uint256(spot)-next, Q96)
            : Math.mulDiv(Math.mulDiv(depth,Q96,next), next-uint256(spot), spot);
        if (output <= 1) revert InvalidConfiguration();
        return (output - 1,terminal);
    }

    function _quoteSqrt(uint256 spot, uint256 depth, uint256 amount, bool down) private pure returns (uint256) {
        if (depth == 0) revert InvalidConfiguration();
        uint256 numerator = depth << 96;
        return down ? Math.mulDiv(numerator,spot,numerator + amount * spot,Math.Rounding.Up)
            : spot + Math.mulDiv(amount,Q96,depth);
    }

    // Native Aave admission remains under the fixed risk policy. The validator
    // supplies freshly checked USD prices; no candidate risk module is called.
    error InvalidConfiguration();
    function _aaveIdentity(address installed,address provider,address pool) private view returns(bool) {
        return installed==pool && pool.code.length!=0 && provider.code.length!=0 &&
            IRiskAavePool(pool).ADDRESSES_PROVIDER()==provider && IRiskAaveProvider(provider).getPool()==pool;
    }

    /// @notice Market identity authenticated by this gate, independently of the installer.
    function marketBinding(bytes calldata raw) external view returns (bytes32) {
        F.PoolConfig memory c = abi.decode(raw, (F.PoolConfig));
        return keccak256(abi.encode(registry, c.dexPool, c.token0, c.token1, c.fee,
            c.decimals0, c.decimals1, c.feed0, c.feed1, c.maxAge0, c.maxAge1, _routeBinding(c.liquidityRoutes)));
    }

    function _routeBinding(bytes memory routes) private pure returns (bytes32) {
        if (routes.length == 0) routes = new bytes(512);
        if (routes.length != 512) revert InvalidConfiguration();
        // Field 6 is derived from Fluid on installation. Only caller-specified fields bind the configuration.
        assembly ("memory-safe") { mstore(add(routes, 224), 0) }
        return keccak256(routes);
    }

    /// @dev Read the live reserve bindings and the same native admission flags as the dossier.
    function minimumHedgeReserves(address gate, address pool, address stable, address volatileToken,
        address expectedCollateralToken, address expectedDebtToken, uint256 threshold, uint256 ltv)
        external view returns (uint256 collateral, uint256 debt, address borrowAToken)
    {
        IRiskFloorGate binding = IRiskFloorGate(gate);
        if (!_aaveIdentity(pool,binding.approvedAaveProvider(),binding.approvedAavePool())) return (0,0,address(0));
        address aToken;
        address variableDebt;
        (collateral,aToken,) = _reserve(pool,stable);
        (debt,borrowAToken,variableDebt) = _reserve(pool,volatileToken);
        if (aToken != expectedCollateralToken || variableDebt != expectedDebtToken
            || !_usableReserves(collateral,debt,threshold,ltv)) return (0,0,address(0));
    }

    function minimumSupplyFits(address pool, address stable, address aToken, uint256 supplyCeiling, uint256 required)
        external view returns (bool) {
        (bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSignature("getReserveData(address)", stable));
        if (!ok || data.length < 13 * 32) return false;
        uint256 priorDebtIndex;
        address collateralDebtToken;
        uint256 accruedScaled;
        assembly ("memory-safe") {
            priorDebtIndex := mload(add(data, 128))
            collateralDebtToken := mload(add(data, 352))
            accruedScaled := mload(add(data, 416))
        }
        uint256 income = IRiskAavePool(pool).getReserveNormalizedIncome(stable);
        uint256 used =
            IERC20Metadata(aToken).totalSupply()
                + Math.mulDiv(accruedScaled, income, 1e27, Math.Rounding.Up);
        // The next reserve update also accrues a Treasury share of debt interest
        // since its last update. Bounding all that interest avoids assuming a fee rate.
        uint256 previousDebt =
            Math.mulDiv(IRiskScaledDebt(collateralDebtToken).scaledTotalSupply(), priorDebtIndex, 1e27);
        uint256 currentDebt = IERC20Metadata(collateralDebtToken).totalSupply();
        if (currentDebt > previousDebt) used += currentDebt - previousDebt;
        return used + required + 5 * Math.ceilDiv(income, 1e27) <= supplyCeiling;
    }

    function _usableReserves(uint256 collateral, uint256 debt, uint256 threshold, uint256 ltv) private pure returns (bool) {
        uint256 active = uint256(1) << 56;
        uint256 closed = (uint256(1) << 57) | (uint256(1) << 60);
        uint256 requiredDebt = active | (uint256(1) << 58) | (uint256(1) << 63);
        return (collateral & 65535) >= ltv && ((collateral >> 16) & 65535) == threshold
            && (collateral & (active | closed)) == active && (debt & (requiredDebt | closed)) == requiredDebt;
    }
    function validateAave(bytes calldata raw,address approvedAaveProvider,address approvedAavePool,uint256 price0,uint256 price1) external view {
        if (!_validateAave(abi.decode(raw,(F.PoolConfig)),approvedAaveProvider,approvedAavePool,price0,price1))
            revert InvalidConfiguration();
    }

    function _validateAave(F.PoolConfig memory c,address approvedAaveProvider,address approvedAavePool,uint256 price0,uint256 price1)
        private view returns (bool)
    {
        if (
            !_aaveIdentity(c.aavePool,approvedAaveProvider,approvedAavePool) || c.aTokenCollateral.code.length==0
                || c.variableDebtVolatile.code.length==0 || c.hedgeParameters[2] != 15000
                || c.hedgeParameters[0] <= NativeV3Dossier.DN_POST_DEPOSIT_MAX_DRIFT_BPS
                || c.hedgeParameters[0] > 2000 || c.hedgeParameters[1] < 10
                || c.hedgeCriticalBps < 250 || c.hedgeCriticalBps > 3000
                || c.hedgeCriticalBps < uint256(c.hedgeParameters[0]) + 250 || c.hedgeAdjustCooldown > 86400
                || c.hedgeParameters[1] > 500 || c.hedgeParameters[3] < 5000 || c.hedgeParameters[3] > 9500
        ) return false;
        (uint256 collateral, address aToken,) = _reserve(c.aavePool, c.token1);
        (uint256 debt,address borrowAToken, address variableDebt) = _reserve(c.aavePool, c.token0);
        if (aToken != c.aTokenCollateral || variableDebt != c.variableDebtVolatile) return false;
        // An active reserve can still disallow the initial native hedge when its collateral LTV
        // is below the debt fraction the manager will actually request from Aave.
        if (!_usableReserves(collateral,debt,c.hedgeParameters[3],NativeV3Dossier.initialBorrowLtv(c))) revert InvalidConfiguration();
        uint256 supplyCap = (collateral >> 116) & ((uint256(1) << 36) - 1);
        uint256 borrowCap = (debt >> 80) & ((uint256(1) << 36) - 1);
        uint256 maxStable =
            Math.mulDiv(c.maxDepositUsdE8, 10 ** c.decimals1, price1, Math.Rounding.Up);
        uint256 maxVolatile =
            Math.mulDiv(c.maxDepositUsdE8, 10 ** c.decimals0, price0, Math.Rounding.Up);
        if (
            (supplyCap != 0 && IERC20Metadata(aToken).totalSupply() + maxStable > supplyCap * 10 ** c.decimals1)
                || (borrowCap != 0
                    && IERC20Metadata(variableDebt).totalSupply() + maxVolatile > borrowCap * 10 ** c.decimals0)
                || IERC20Metadata(c.token0).balanceOf(borrowAToken) < maxVolatile
        ) revert InvalidConfiguration();
        return true;
    }

    function _reserve(address pool, address token)
        private
        view
        returns (uint256 config, address aToken, address variableDebt)
    {
        (bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSignature("getReserveData(address)", token));
        if (!ok || data.length < 352) revert InvalidConfiguration();
        assembly ("memory-safe") {
            config := mload(add(data, 32))
            aToken := mload(add(data, 288))
            variableDebt := mload(add(data, 352))
        }
    }
}

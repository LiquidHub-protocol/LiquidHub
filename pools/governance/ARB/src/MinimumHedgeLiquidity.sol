// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";

interface IMinimumAavePool {
    function getReserveNormalizedIncome(address asset) external view returns (uint256);
    function getVirtualUnderlyingBalance(address asset) external view returns (uint128);
    function getReserveNormalizedVariableDebt(address asset) external view returns (uint256);
    function getUserAccountData(address account)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256);
}

interface IMinimumAaveProvider {
    function getPriceOracleSentinel() external view returns (address);
    function getPriceOracle() external view returns (address);
}

interface IMinimumAaveSentinel {
    function isBorrowAllowed() external view returns (bool);
}

interface IMinimumAavePrice {
    function getAssetPrice(address asset) external view returns (uint256);
}

interface IRiskNativeHedge {
    function pool() external view returns (address);
    function weth() external view returns (address);
    function usdc() external view returns (address);
    function aTokenUsdc() external view returns (address);
    function variableDebtWeth() external view returns (address);
    function liqThresholdBps() external view returns (uint16);
    function operationalHfTargetBps() external view returns (uint16);
    function reserveHfTargetBps() external view returns (uint16);
}

interface IMinimumRiskReserves {
    function minimumSupplyFits(address pool, address stable, address aToken, uint256 capacity, uint256 required)
        external
        view
        returns (bool);
    function minimumHedgeReserves(
        address gate,
        address pool,
        address stable,
        address volatileToken,
        address expectedCollateralToken,
        address expectedDebtToken,
        uint256 threshold,
        uint256 ltv
    ) external view returns (uint256 collateral, uint256 debt, address borrowAToken);
}

interface IMinimumRiskGate {
    function marketRisk() external view returns (IMinimumRiskReserves);
    function approvedAaveProvider() external view returns (address);
}

/// @dev Compiled into the chain-local exposure journal.
library MinimumHedgeLiquidity {
    uint256 private constant FLOOR_PEERS = 5;

    struct QueueRoom {
        uint256 supply;
        uint256 borrow;
        uint256 supplies;
        uint256 borrows;
    }

    function available(address gate, address installedHedge, uint256 valueUsd8, uint256 price0, uint256 price1, QueueRoom memory queue)
        internal
        view
        returns (bool)
    {
        IRiskNativeHedge hedge = IRiskNativeHedge(installedHedge);
        AaveMinimum memory m;
        m.hedge = installedHedge;
        m.pool = hedge.pool();
        m.stable = hedge.usdc();
        m.volatileToken = hedge.weth();
        m.collateralAToken = hedge.aTokenUsdc();
        m.variableDebt = hedge.variableDebtWeth();
        m.provider = IMinimumRiskGate(gate).approvedAaveProvider();
        uint256 threshold = hedge.liqThresholdBps();
        uint256 target = hedge.operationalHfTargetBps();
        if (threshold == 0 || target <= threshold) return false;
        m.requestedLtv = threshold * 10_000 / target;
        m.hfFloorBps = hedge.reserveHfTargetBps();
        m.risk = IMinimumRiskGate(gate).marketRisk();
        (uint256 collateral, uint256 debt, address borrowAToken) = m.risk
            .minimumHedgeReserves(
                gate, m.pool, m.stable, m.volatileToken, m.collateralAToken, m.variableDebt, threshold, m.requestedLtv
            );
        // This hedge has no isolation collateral authorization. Reject altered reserve precisions.
        uint8 dec0 = IERC20Metadata(m.volatileToken).decimals();
        uint8 dec1 = IERC20Metadata(m.stable).decimals();
        if (
            borrowAToken == address(0) || (collateral >> 212 & 0xffffffffff) != 0 || (collateral >> 48 & 255) != dec1
                || (debt >> 48 & 255) != dec0
        ) return false;
        m.borrowAToken = borrowAToken;
        m.price0 = price0;
        m.price1 = price1;
        // Additional debt must meet both Aave's LTV and the hedge's post-supply health factor.
        m.allowedLtv = Math.min(collateral & 65535, threshold * 10_000 / m.hfFloorBps);
        m.supplyCap = (collateral >> 116 & 0xfffffffff) * 10 ** uint256(dec1);
        m.borrowCap = (debt >> 80 & 0xfffffffff) * 10 ** uint256(dec0);
        // Up to five DEX witnesses can share Aave reserves. Reserve a whole deposit on each leg
        // for every witness, even when its hedge needs less, to avoid double-counting that room.
        m.supply = FLOOR_PEERS * Math.ceilDiv(valueUsd8 * 10 ** uint256(dec1), price1);
        m.borrow = FLOOR_PEERS * Math.ceilDiv(valueUsd8 * 10 ** uint256(dec0), price0);
        m.borrow += queue.borrow;
        m.supply += queue.supply;
        return _capacity(m, queue);
    }

    struct AaveMinimum {
        IMinimumRiskReserves risk;
        address pool;
        address provider;
        address stable;
        address volatileToken;
        address collateralAToken;
        address borrowAToken;
        address variableDebt;
        address hedge;
        uint256 supplyCap;
        uint256 borrowCap;
        uint256 supply;
        uint256 borrow;
        uint256 price0;
        uint256 price1;
        uint256 requestedLtv;
        uint256 allowedLtv;
        uint256 hfFloorBps;
    }

    function _capacity(AaveMinimum memory m, QueueRoom memory queue) private view returns (bool) {
        IMinimumAavePool pool = IMinimumAavePool(m.pool);
        IMinimumAaveProvider provider = IMinimumAaveProvider(m.provider);
        address sentinel = provider.getPriceOracleSentinel();
        if (sentinel != address(0) && !IMinimumAaveSentinel(sentinel).isBorrowAllowed()) return false;
        IMinimumAavePrice oracle = IMinimumAavePrice(provider.getPriceOracle());
        uint256 p0 = oracle.getAssetPrice(m.volatileToken);
        uint256 p1 = oracle.getAssetPrice(m.stable);
        // Aave prices may diverge from the vault's deposit prices. Validate the
        // incremental debt fraction in Aave's own base currency as well.
        if (p0 == 0 || p1 == 0 || m.requestedLtv * m.price1 * p0 > m.allowedLtv * m.price0 * p1) return false;
        (uint256 collateral, uint256 debt,,, uint256 accountLtv, uint256 hf) = pool.getUserAccountData(m.hedge);
        if (debt != 0 && (hf < m.hfFloorBps * 1e14 || debt * 10_000 > collateral * accountLtv)) {
            return false;
        }
        if (
            pool.getVirtualUnderlyingBalance(m.volatileToken) < m.borrow
                || IERC20Metadata(m.volatileToken).balanceOf(m.borrowAToken) < m.borrow
                || IERC20Metadata(m.borrowAToken).totalSupply() < m.borrow
        ) return false;
        if (m.borrowCap != 0) {
            // The variable debt mint rounds to scaled units at the current index.
            uint256 rounding = Math.ceilDiv(pool.getReserveNormalizedVariableDebt(m.volatileToken), 1e27);
            if (IERC20Metadata(m.variableDebt).totalSupply() + m.borrow + (FLOOR_PEERS + queue.borrows) * rounding > m.borrowCap) {
                return false;
            }
        }
        if (m.supplyCap == 0) return true;
        if (queue.supplies != 0) {
            uint256 income = pool.getReserveNormalizedIncome(m.stable);
            m.supply += queue.supplies * Math.ceilDiv(income, 1e27);
        }
        return m.risk.minimumSupplyFits(m.pool, m.stable, m.collateralAToken, m.supplyCap, m.supply);
    }
}

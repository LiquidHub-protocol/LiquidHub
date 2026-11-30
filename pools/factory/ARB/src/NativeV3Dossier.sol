// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {LiquidityRoutes} from "standard/interfaces/ILiquidityRoutes.sol";
import {FactoryTypes as F} from "./FactoryTypes.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";

/// @dev Checks immutable constructor and ballot settings where a dossier is evaluated.
/// Live market, oracle, Aave and route checks still run on the installation chain.
import {PoolAuthorTerms} from "liquidhub-governance/PoolAuthorTerms.sol";

library NativeV3Dossier {
    // A member cannot nominate a privileged company signer. The Safe can
    // commission its own fallback with the normal two-step signer rotation.
    function operatorValid(bytes memory raw, F.PoolConfig memory c) internal pure returns (bool) {
        return (PoolAuthorTerms.read(raw).keeper == address(0)) == (c.botOperator != address(0));
    }

    uint16 internal constant DN_POST_DEPOSIT_MAX_DRIFT_BPS = 300;
    uint16 internal constant INITIAL_ORACLE_DEVIATION_BPS = 50;

    /// @dev DnDepositLib sizes the initial debt using the hedge manager's 5,000 bps operational HF buffer.
    function initialBorrowLtv(F.PoolConfig memory c) internal pure returns (uint256) {
        return uint256(c.hedgeParameters[3]) * 10_000 / (uint256(c.hedgeParameters[2]) + 5000);
    }

    /// @dev Durable proof slot on the source validator for this exact dossier and profile.
    function receiptSlot(bytes32 configurationHash,G.Profile profile) internal pure returns(bytes32) {
        return keccak256(abi.encode(keccak256("LIQUIDHUB_NATIVE_V3_DOSSIER_V2"),configurationHash,profile));
    }

    struct Strategy {
        uint32 epoch; uint32 tactical; uint32 strategic; uint32 validity;
        uint32 cooldown; uint32 outOfRange;
        uint16 up; uint16 down; uint16 minWidth; uint16 maxWidth;
        uint16 skew; uint16 edge; uint16 tail; uint16 learning; uint16 maxLearning;
        uint16 centerMove; uint16 widthChange; uint16 cost; uint16 stressHf;
    }

    function poolTerms(F.PoolConfig memory c,G.Profile profile) internal pure returns (bool) {
        if (c.instanceId == 0 || c.modelId == 0 || c.token0 == address(0) || c.token0 >= c.token1
            || c.dexPool == address(0) || c.feed0 == address(0) || c.feed1 == address(0)
            || c.decimals0 > 18 || c.decimals1 > 18 || c.fee == 0 || c.fee > (profile == G.Profile.EXPOSED ? 3000 : 1000)
            || !G.validPoolCommission(c.commissionBps) || c.depositCooldown < 4 hours || c.depositCooldown > 7 days
            || c.refundDelay < 1 hours || c.refundDelay > 7 days || c.depositMaxCacheAge < 60 || c.depositMaxCacheAge > 1 days
            || c.dailyBotLimit == 0 || c.dailyBotLimit > 1000 || c.minDepositUsdE8 == 0 || c.maxDepositUsdE8 <= c.minDepositUsdE8
            || c.initMultiSwapTvl == 0 || c.initMultiSwapTvl > 1_000_000 || c.maxDepositUsdE8 > c.initMultiSwapTvl * 10e8
            || c.calibrationDigest == 0 || c.operationalEvidenceDigest == 0
            || c.maxPoolTvlUsd < 50_000 || c.maxPoolTvlUsd > 1_000_000_000
            || c.minDepositUsdE8 > uint256(c.maxPoolTvlUsd) * 1e8
            || c.maxAge0 < 1 hours || c.maxAge0 > 2 days || c.maxAge1 < 1 hours || c.maxAge1 > 2 days
            || (c.liquidityRoutes.length != 0 && c.liquidityRoutes.length != 16 * 32)) return false;
        return true;
    }

    function strategyTerms(F.PoolConfig memory c,G.Profile profile,address settlement) internal pure returns(bool) {
        bool dn = profile == G.Profile.DN;
        if (dn) {
            if (c.token1 != settlement || c.aavePool == address(0) || c.aTokenCollateral == address(0)
                || c.variableDebtVolatile == address(0) || c.hedgeParameters[0] <= DN_POST_DEPOSIT_MAX_DRIFT_BPS
                || c.hedgeParameters[0] > 2000
                || c.hedgeParameters[1] < 10 || c.hedgeParameters[1] > 500 || c.hedgeParameters[2] != 15_000
                || c.hedgeParameters[3] < 5000 || c.hedgeParameters[3] > 9500
                || c.hedgeCriticalBps < c.hedgeParameters[0] + 250 || c.hedgeCriticalBps > 3000
                || c.hedgeAdjustCooldown > 1 days) return false;
        } else if (c.aavePool != address(0) || c.aTokenCollateral != address(0) || c.variableDebtVolatile != address(0)
            || c.hedgeCriticalBps != 0 || c.hedgeAdjustCooldown != 0) return false;
        if (c.strategyConfig.length != uint256(dn ? 21 : 19) * 32) return false;
        Strategy memory s = abi.decode(c.strategyConfig, (Strategy));
        if (dn) {
            (,uint16 hedgeEdge,uint16 delta) = abi.decode(c.strategyConfig,(Strategy,uint16,uint16));
            if (s.stressHf < 11_000 || s.stressHf > 30_000 || hedgeEdge == 0 || hedgeEdge > 5000 || delta == 0 || delta > 2000) return false;
        } else if (s.stressHf != 0) return false;
        if (s.epoch < 300 || s.epoch > 1 days || s.tactical < 300 || s.tactical >= s.strategic || s.strategic > 7 days
            || s.validity != s.epoch || s.cooldown > 1 days || s.outOfRange < s.epoch || s.outOfRange > 7 days
            || s.minWidth < 5 || s.maxWidth <= s.minWidth || s.maxWidth > 5000 || s.up < s.minWidth || s.up > s.maxWidth
            || s.down < s.minWidth || s.down > s.maxWidth || s.skew > 5000 || s.edge == 0 || s.edge > 2000
            || s.tail < 100 || s.tail > 5000 || s.learning == 0 || s.learning > s.maxLearning || s.maxLearning > 5000
            || s.centerMove > 10_000 || s.widthChange > 10_000 || s.cost > 1000) return false;
        uint32[12] memory bounds = c.stableVotingBounds;
        if (profile == G.Profile.EXPOSED) bounds = [uint32(200),500,50,7200,28800,7200,1000,2500,500,2000,4000,500];
        if (dn) bounds = [uint32(200),500,50,14400,43200,7200,1000,2500,500,1500,2500,500];
        uint32[4] memory values = [uint32(s.edge),s.cooldown,uint32(s.learning),uint32(s.skew)];
        uint32[4] memory ceilings = [uint32(2000),86400,uint32(s.maxLearning),5000];
        for (uint256 i; i < values.length; ++i) {
            uint32 low = bounds[3*i]; uint32 high = bounds[3*i+1]; uint32 step = bounds[3*i+2];
            if (low == 0 || step == 0 || high <= low || high > ceilings[i] || (high-low)%step != 0
                || values[i] < low || values[i] > high || (values[i]-low)%step != 0) return false;
        }
        return true;
    }

    function conversionTerms(F.PoolConfig memory c,address settlement,uint256 unit) internal pure returns(bool) {
        for (uint256 i; i < 2; ++i) {
            bytes memory path = i == 0 ? c.token0Route : c.token1Route;
            address token = i == 0 ? c.token0 : c.token1;
            if (token == settlement) {
                if (path.length != 0 || c.conversionMaxInput[i] != 0 || c.conversionMinUsdc[i] != 0
                    || c.conversionCooldown[i] != 0 || c.conversionSlippageBps[i] != 0) return false;
                continue;
            }
            if (c.conversionMaxInput[i] == 0
                || c.conversionMinUsdc[i] == 0 || (unit != 0 && c.conversionMinUsdc[i] != unit)
                || c.conversionCooldown[i] != 1 hours) return false;
            // Market qualification and installation verify that this Treasury already sealed the token.
            if (path.length == 0 && c.conversionSlippageBps[i] == 0) continue;
            if ((path.length != 43 && path.length != 66)
                || c.conversionSlippageBps[i] < 10 || c.conversionSlippageBps[i] > 100) return false;
            address current;
            assembly ("memory-safe") { current := shr(96,mload(add(path,32))) }
            if (current != token) return false;
            for (uint256 off; off + 43 <= path.length; off += 23) {
                address next; uint24 fee;
                assembly ("memory-safe") { next := shr(96,mload(add(add(path,55),off))) fee := shr(232,mload(add(add(path,52),off))) }
                if (next == address(0) || next == current || fee == 0 || fee >= 1_000_000) return false;
                current = next;
            }
            if (current != settlement) return false;
        }
        return true;
    }

    function nativeFee(uint24 fee) private pure returns(bool) {
        return fee == 100 || fee == 500 || fee == 3000 || fee == 10000;
    }

    function venueTerms(F.PoolConfig memory c) internal pure returns(bool) {
        if (c.liquidityRoutes.length == 0) return true;
        if (c.liquidityRoutes.length != 16 * 32) return false;
        LiquidityRoutes memory r = abi.decode(c.liquidityRoutes,(LiquidityRoutes));
        if ((r.augustus == address(0)) != (r.executor == address(0))
            || (r.augustus == address(0) && (r.executor2 != address(0) || r.executor3 != address(0) || r.executor4 != address(0)))
            || (r.alternativeFee != 0 && (!nativeFee(r.alternativeFee) || r.alternativeFee == c.fee))
            || (r.hedgeAlternativeFee != 0 && !nativeFee(r.hedgeAlternativeFee))
            || ((r.augustus != address(0) || r.maxExternalSwapUsd != 0) && r.minVeloraTvlUsd < 10000)
            || r.maxExternalSwapUsd > 10_000_000 || r.maxExternalTvlBps > 5000
            || ((r.maxExternalSwapUsd == 0) != (r.maxExternalTvlBps == 0))) return false;
        if (r.hedgeBridgeToken == address(0)) return r.hedgeBridgeFee0 == 0 && r.hedgeBridgeFee1 == 0;
        return r.hedgeBridgeToken != c.token0 && r.hedgeBridgeToken != c.token1
            && nativeFee(r.hedgeBridgeFee0) && nativeFee(r.hedgeBridgeFee1);
    }

    function widthsFit(bytes memory rawStrategy, int24 tickSpacing) internal pure returns (bool) {
        if (tickSpacing <= 0) return false;
        Strategy memory s = abi.decode(rawStrategy, (Strategy));
        uint256 spacing = uint24(tickSpacing);
        return s.minWidth >= 5 * spacing && (uint256(s.minWidth) + spacing - 1) / spacing <= s.maxWidth / spacing;
    }
}

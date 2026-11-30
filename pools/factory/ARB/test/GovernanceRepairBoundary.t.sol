// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {ProtocolSafetyLib} from "dn/ProtocolSafetyLib.sol";

contract BoundaryBalanceFixture {
    uint256 private immutable value;

    constructor(uint256 amount) {
        value = amount;
    }

    function balanceOf(address) external view returns (uint256) {
        return value;
    }
}

contract BoundaryAaveFixture {
    uint256 public hf;

    function setHf(uint256 value) external {
        hf = value;
    }

    function FLASHLOAN_PREMIUM_TOTAL() external pure returns (uint128) {
        return 5;
    }

    function getUserAccountData(address) external view returns (uint256, uint256, uint256, uint256, uint256, uint256) {
        // 700USD collateral *78% /390USD debt is exactly1.40. The HF
        // perturbation is a labelled unit fixture, not a real Aave oracle.
        return (700e8, 390e8, 0, 7800, 7500, hf);
    }
}

contract BoundaryRiskContext {
    address public immutable pool;
    address public immutable variableDebtWeth;
    address public immutable weth;
    uint16 public operationalHfTargetBps;
    uint16 public constant hfRepairTriggerBps = 14000;
    uint16 public constant swapSlippageBps = 100;

    constructor(address market) {
        pool = market;
        variableDebtWeth = address(new BoundaryBalanceFixture(1e18));
        weth = address(new BoundaryBalanceFixture(0));
    }

    function setTarget(uint16 value) external {
        operationalHfTargetBps = value;
    }

    function amounts() external view returns (uint256 direct, uint256 flash) {
        return ProtocolSafetyLib.aaveHfRepairAmounts();
    }

    function reserveFlash() external view returns (uint256) {
        return ProtocolSafetyLib.reserveHfRepairFlash(15000);
    }
}

contract GovernanceRepairBoundaryTest is Test {
    function testActualProtocolSafetyUsesStrict14BoundaryForEveryVotableTarget() public {
        BoundaryAaveFixture market = new BoundaryAaveFixture();
        BoundaryRiskContext context = new BoundaryRiskContext(address(market));
        market.setHf(1.4e18 - 1);
        uint256 reserveFlash = context.reserveFlash();
        assertGt(reserveFlash, 0);
        for (uint16 target = 18000; target <= 24000; target += 1000) {
            context.setTarget(target);
            market.setHf(1.4e18 + 1);
            (uint256 direct, uint256 flash) = context.amounts();
            assertEq(direct + flash, 0);
            market.setHf(1.4e18);
            (direct, flash) = context.amounts();
            assertEq(direct + flash, 0);
            market.setHf(1.4e18 - 1);
            (direct, flash) = context.amounts();
            assertEq(direct, 0);
            assertGt(flash, 0);
            assertLt(reserveFlash, flash);
            assertEq(context.reserveFlash(), reserveFlash);
            assertEq(context.hfRepairTriggerBps(), 14000);
        }
    }
}

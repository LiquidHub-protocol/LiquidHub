// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./AaveHedgeIdleSettlement.t.sol";
import "openzeppelin-contracts/contracts/utils/math/Math.sol";

/// @dev Single-collateral Aave model with live debt, USDC base conversion and HF recomputation.
/// Unlike the older fixed-HF mock, proportional rounding changes the returned HF here.
contract ProportionalAavePool {
    IdleToken public immutable stable;
    IdleToken public immutable volatileToken;
    IdleToken public immutable debt;
    uint256 public collateral;
    uint256 public price0 = 2000e8;
    uint256 public extraCollateralBurn;
    uint256 public flashCalls;
    uint256 public availableFlash = type(uint256).max;
    uint256 public postRepayCollateralBaseDiscount;
    bool public repaid;

    constructor(IdleToken s, IdleToken v, IdleToken d) {
        stable = s;
        volatileToken = v;
        debt = d;
    }

    function setPrice(uint256 p) external {
        price0 = p;
    }

    function setAvailableFlash(uint256 amount) external {
        availableFlash = amount;
    }

    function setExtraCollateralBurn(uint256 amount) external {
        extraCollateralBurn = amount;
    }

    function setPostRepayCollateralBaseDiscount(uint256 amount) external {
        postRepayCollateralBaseDiscount = amount;
    }

    function seed(address account, uint256 c, uint256 d) external {
        collateral = c;
        debt.mint(account, d);
        stable.mint(address(this), c);
    }

    function balanceOf(address) external view returns (uint256) {
        return collateral;
    }

    function supply(address asset, uint256 amount, address, uint16) external {
        require(asset == address(stable), "stable");
        stable.transferFrom(msg.sender, address(this), amount);
        collateral += amount;
    }

    function borrow(address asset, uint256 amount, uint256, uint16, address account) external {
        require(asset == address(volatileToken), "volatile");
        debt.mint(account, amount);
        volatileToken.mint(account, amount);
    }

    function repay(address, uint256 amount, uint256, address account) external returns (uint256 paid) {
        require(amount > 0, "zero repay");
        paid = amount > debt.balanceOf(account) ? debt.balanceOf(account) : amount;
        volatileToken.transferFrom(msg.sender, address(this), paid);
        debt.burn(account, paid);
        repaid = true;
    }

    function withdraw(address, uint256 amount, address recipient) external returns (uint256 paid) {
        paid = amount == type(uint256).max ? collateral : amount;
        collateral -= paid + extraCollateralBurn;
        stable.transfer(recipient, paid);
        (,,,,, uint256 hf) = this.getUserAccountData(msg.sender);
        require(hf >= 1e18, "Aave HF");
    }

    function getUserAccountData(address account)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256)
    {
        uint256 c = collateral * 100;
        if (repaid && postRepayCollateralBaseDiscount > 0) c -= postRepayCollateralBaseDiscount;
        uint256 d = debt.balanceOf(account) * price0 / 1e18;
        // Aave percentMul and wadDiv round half up; token-to-base conversion rounds down.
        uint256 weightedCollateral = (c * 7800 + 5000) / 10000;
        uint256 hf = d == 0 ? type(uint256).max : (weightedCollateral * 1e18 + d / 2) / d;
        uint256 capacity = c * 7500 / 10000;
        return (c, d, capacity > d ? capacity - d : 0, 7800, 7500, hf);
    }

    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata params, uint16) external {
        require(amount <= availableFlash, "reserve liquidity");
        flashCalls++;
        require(asset == address(volatileToken), "flash asset");
        uint256 premium = (amount * 5 + 5000) / 10000;
        volatileToken.mint(receiver, amount);
        require(IFlashReceiver(receiver).executeOperation(asset, amount, premium, receiver, params), "callback");
        volatileToken.transferFrom(receiver, address(this), amount + premium);
    }

    function FLASHLOAN_PREMIUM_TOTAL() external pure returns (uint128) {
        return 5;
    }
}

contract AaveHedgeProportionalHfTest is Test {
    uint256 private bountyRequests;

    function payHedgeBounty(address) external {
        require(msg.sender == address(manager));
        ++bountyRequests;
    }
    IdleToken stable;
    IdleToken volatileToken;
    IdleToken debt;
    ProportionalAavePool aave;
    AaveHedgeManager manager;
    IdleSwapRouter router;
    address constant RECIPIENT = address(0xBEEF);

    function setUp() public {
        stable = new IdleToken("Stable", "S", 6);
        volatileToken = new IdleToken("Volatile", "V", 18);
        debt = new IdleToken("Debt", "D", 18);
        aave = new ProportionalAavePool(stable, volatileToken, debt);
        router = new IdleSwapRouter();
        manager = new AaveHedgeManager(
            address(this),
            address(this),
            address(aave),
            address(stable),
            address(volatileToken),
            address(aave),
            address(debt),
            address(router),
            500
        );
        manager.setCriticalHedgeBps(2475);
        manager.setAdjustHedgeConfig(
            [address(this), address(0), address(this), address(this)], [uint16(2000), 100, 15000, 7800]
        );
        manager.setOperationalHfBufferBps(5000);
        manager.setHfRepairConfig(14000, 25e8);
        manager.setDonationDustToken0(1e15);
    }

    function pauseController() external view returns(address) { return address(this); }
    function exitOnly() external pure returns(bool) { return false; }
    function withdrawalsPaused() external pure returns(bool) { return true; }
    function refreshPriceCache() external {}

    function priceCache() external view returns (uint128, uint128, uint160, int24, uint64, bool) {
        return (uint128(2000e8), uint128(1e8), uint160(1 << 96), 0, uint64(block.timestamp), true);
    }

    function _hf() private view returns (uint256 hf) {
        (,,,,, hf) = aave.getUserAccountData(address(manager));
    }

    function _seed145() private {
        aave.seed(address(manager), 5800e6, 1.56e18);
    }

    function testPartialWithdrawalPreservesHf145WhileRepairRemainsIneligible() public {
        _seed145();
        assertEq(_hf(), 1.45e18);
        vm.expectRevert(abi.encodeWithSelector(AaveHedgeManager.HedgeCheck.selector, uint8(44)));
        manager.repairHealthFactor();
        volatileToken.mint(address(manager), 0.156e18);
        manager.settleProportional(0.156e18, 0.1e18, false, RECIPIENT);
        assertEq(_hf(), 1.45e18);
        assertEq(stable.balanceOf(RECIPIENT), 580e6);
        assertEq(debt.balanceOf(address(manager)), 1.404e18);
        assertEq(manager.reserveHfTargetBps(), 15000);
        assertEq(manager.hfRepairTriggerBps(), 14000);
        assertEq(manager.operationalHfTargetBps(), 20000);
    }

    function testHfFlashRepairUsesSafeBudgetBelowOracleMaximum() public {
        // The exact-output router spends less than its oracle ceiling. Aave
        // safely releases only part of that ceiling after reducing the debt.
        aave.seed(address(manager), 5800e6, 1.68e18);
        aave.setPostRepayCollateralBaseDiscount(5e8);
        router.setSpendBps(5000);
        uint256 debtBefore = debt.balanceOf(address(manager));
        manager.repairHealthFactor();
        assertLt(debt.balanceOf(address(manager)), debtBefore);
        assertGt(router.lastAmountInMaximum(), 0);
        (uint256 oracleCeiling,) = DnDepositLib.aaveOracleMaxToken1ForToken0(
            router.lastAmountOut(), address(this), 18, 6, manager.swapSlippageBps(),
            address(stable) < address(volatileToken)
        );
        assertLt(router.lastAmountInMaximum(), oracleCeiling, "HF-safe cap must be below the oracle ceiling");
        assertGe(_hf(), uint256(manager.reserveHfTargetBps()) * 1e14);
    }

    function testLimitedFlashRestoresFixedReserveWithMaximumOperatingTarget() public {
        manager.setOperationalHfBufferBps(9000);
        aave.seed(address(manager), 5800e6, 1.68e18);
        aave.setAvailableFlash(0.40 ether);
        manager.repairHealthFactor();
        assertEq(aave.flashCalls(), 1);
        assertGe(_hf(), 1.5e18);
        assertLt(_hf(), 2.4e18);
        assertLt(debt.balanceOf(address(manager)), 1.68 ether);
        assertEq(manager.operationalHfTargetBps(), 24000);
    }

    function testLimitedFlashMakesPartialProgressWithoutPayingForAnUnfinishedEmergency() public {
        manager.setAdjustHedgeConfig(
            [address(this), address(this), address(this), address(this)], [uint16(2000), 100, 15000, 7800]
        );
        manager.setOperationalHfBufferBps(9000);
        aave.seed(address(manager), 5800e6, 1.68e18);
        uint256 hfBefore = _hf();
        aave.setAvailableFlash(0.10 ether);
        vm.recordLogs();
        manager.repairHealthFactor();
        uint256 hfAfter = _hf();
        assertGt(hfAfter, hfBefore);
        assertLt(hfAfter, 1.4e18);
        uint256 repaid = 1.68 ether - debt.balanceOf(address(manager));
        assertGt(repaid, 0);
        assertLe(repaid, 0.10 ether);
        assertEq(aave.flashCalls(), 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 repaired = keccak256("HealthFactorRepaired(uint256,uint256,uint256,bool,address)");
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == repaired) {
                (,, uint256 baseRepaid, bool eligible) = abi.decode(logs[i].data,(uint256,uint256,uint256,bool));
                assertGe(baseRepaid, 25e8);
                assertFalse(eligible);
                seen = true;
            }
        }
        assertTrue(seen);
        assertEq(bountyRequests, 0);
        aave.setAvailableFlash(type(uint256).max);
        manager.repairHealthFactor();
        assertGe(_hf(), 1.5e18);
        assertEq(bountyRequests, 1);
    }

    function testUnavailableFlashPreservesDebtAndCollateral() public {
        aave.seed(address(manager), 5800e6, 1.68e18);
        aave.setAvailableFlash(0);
        vm.expectRevert(abi.encodeWithSelector(AaveHedgeManager.HedgeCheck.selector, uint8(44)));
        manager.repairHealthFactor();
        assertEq(aave.flashCalls(), 0);
        assertEq(debt.balanceOf(address(manager)), 1.68 ether);
        assertEq(aave.collateral(), 5800e6);
    }

    function testShallowSwapRouteCanSettleOnlyASmallerGuardedFlash() public {
        manager.setOperationalHfBufferBps(9000);
        aave.seed(address(manager), 5800e6, 1.68e18);
        uint256 beforeHf = _hf();
        router.setMaxExactOutput(0.10 ether);
        manager.repairHealthFactor();
        assertLt(debt.balanceOf(address(manager)), 1.68 ether);
        assertGt(_hf(), beforeHf);
        assertLe(router.lastAmountOut(), 0.10 ether);
        assertEq(aave.flashCalls(), 1);
    }

    function testPartialFlashWithdrawalPreservesHfAndOtherUsersIdle() public {
        _seed145();
        volatileToken.mint(address(manager), 0.1e18 + 0.05e18);
        stable.mint(address(manager), 200e6);
        manager.settleProportional(0.05e18, 0.1e18, false, RECIPIENT);
        assertEq(aave.flashCalls(), 1);
        assertEq(_hf(), 1.45e18);
        assertEq(volatileToken.balanceOf(address(manager)), 0.09e18);
        assertEq(stable.balanceOf(address(manager)), 180e6);
        assertGt(stable.balanceOf(RECIPIENT), 0);
        assertLt(stable.balanceOf(RECIPIENT), 600e6, "withdrawer pays flash repayment and premium");
    }

    function testPartialWithdrawalRejectsMaterialHfDeteriorationAtomically() public {
        _seed145();
        volatileToken.mint(address(manager), 0.156e18);
        aave.setExtraCollateralBurn(1e6);
        vm.expectRevert(AaveHedgeManager.BadHealthFactor.selector);
        manager.settleProportional(0.156e18, 0.1e18, false, RECIPIENT);
        assertEq(_hf(), 1.45e18);
        assertEq(aave.collateral(), 5800e6);
        assertEq(debt.balanceOf(address(manager)), 1.56e18);
        assertEq(stable.balanceOf(RECIPIENT), 0);
    }

    function testSingleNativeCollateralUnitRoundingDoesNotBlockExit() public {
        _seed145();
        volatileToken.mint(address(manager), 0.156e18);
        // Model the one-unit difference possible when an aToken burn crosses the scaled-balance boundary.
        aave.setExtraCollateralBurn(1);
        manager.settleProportional(0.156e18, 0.1e18, false, RECIPIENT);
        assertLt(_hf(), 1.45e18);
        assertEq(aave.collateral(), 5220e6 - 1);
        assertEq(stable.balanceOf(RECIPIENT), 580e6);
    }

    function testRejectsCollateralLossBeyondNativeUnitRounding() public {
        _seed145();
        volatileToken.mint(address(manager), 0.156e18);
        aave.setExtraCollateralBurn(2);
        vm.expectRevert(AaveHedgeManager.BadHealthFactor.selector);
        manager.settleProportional(0.156e18, 0.1e18, false, RECIPIENT);
    }

    function testUsdBaseRoundingCounterexampleRemainsWithdrawable() public {
        uint256 collateral = 99_900_000_008;
        uint256 proportion = 1_004_444_461_157;
        uint256 debtBase = Math.mulDiv(collateral * 100, 7800, 14500);
        uint256 debtAmount = Math.mulDiv(debtBase, 1e18, 2000e8) + proportion % 5_000_000;
        aave.seed(address(manager), collateral, debtAmount);
        uint256 hfBefore = _hf();
        uint256 repayment = Math.mulDiv(debtAmount, proportion, 1e18);
        volatileToken.mint(address(manager), repayment);
        manager.settleProportional(repayment, proportion, false, RECIPIENT);
        assertLt(_hf(), hfBefore, "integer base conversion can lower the reported HF despite a proportional exit");
        assertEq(aave.collateral(), collateral - Math.mulDiv(collateral, proportion, 1e18));
        assertEq(debt.balanceOf(address(manager)), debtAmount - repayment);
    }

    function testHealthyPartialWithdrawalStillCannotCrossTarget() public {
        aave.seed(address(manager), 6000e6, 1.56e18);
        assertEq(_hf(), 1.5e18);
        volatileToken.mint(address(manager), 0.156e18);
        aave.setExtraCollateralBurn(1e6);
        vm.expectRevert(AaveHedgeManager.BadHealthFactor.selector);
        manager.settleProportional(0.156e18, 0.1e18, false, RECIPIENT);
    }

    function testOpeningStillRequiresOriginalTargetHf() public {
        _seed145();
        stable.mint(address(manager), 1e6);
        vm.expectRevert(AaveHedgeManager.BadHealthFactor.selector);
        manager.supplyAndBorrow(1e6, 1e12);
        assertEq(_hf(), 1.45e18);
    }

    function testEmergencyPartialUsesSameNonDegradationRuleWhilePaused() public {
        _seed145();
        manager.setPaused(true);
        volatileToken.mint(address(manager), 0.156e18);
        manager.emergencySettleForVault(0.156e18, 0.1e18, false, RECIPIENT);
        assertEq(_hf(), 1.45e18);
        assertEq(stable.balanceOf(RECIPIENT), 580e6);
    }

    function testFullSettlementAtLowHfClearsAllDebtAndCollateral() public {
        _seed145();
        volatileToken.mint(address(manager), 1.56e18);
        manager.settleProportional(1.56e18, 1e18, true, RECIPIENT);
        assertEq(debt.balanceOf(address(manager)), 0);
        assertEq(aave.collateral(), 0);
        assertEq(stable.balanceOf(RECIPIENT), 5800e6);
    }

    function testFuzzProportionalRoundingDoesNotBlockAnExit(uint96 rawCollateral, uint64 rawProportion) public {
        uint256 collateral = bound(rawCollateral, 100e6, 100_000e6);
        uint256 proportion = bound(rawProportion, 1e12, 0.99e18);
        uint256 debtBase = Math.mulDiv(collateral * 100, 7800, 14500);
        uint256 debtAmount = Math.mulDiv(debtBase, 1e18, 2000e8) + rawProportion % 5_000_000;
        aave.seed(address(manager), collateral, debtAmount);
        uint256 hfBefore = _hf();
        uint256 repayment = Math.mulDiv(debtAmount, proportion, 1e18);
        volatileToken.mint(address(manager), repayment);
        manager.settleProportional(repayment, proportion, false, RECIPIENT);
        assertEq(debt.balanceOf(address(manager)), debtAmount - repayment);
        assertEq(stable.balanceOf(RECIPIENT), Math.mulDiv(collateral, proportion, 1e18));
        assertEq(aave.collateral(), collateral - Math.mulDiv(collateral, proportion, 1e18));
        if (_hf() < hfBefore) assertLt(hfBefore - _hf(), 1e14, "only sub-bp base conversion rounding");
    }
}

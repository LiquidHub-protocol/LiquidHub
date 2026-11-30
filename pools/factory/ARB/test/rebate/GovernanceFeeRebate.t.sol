// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {GovernanceFeeRebate} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {RebateToken, MembershipHistoryFixture, PooledVaultFixture, RevenueTreasuryFixture} from "./Fixtures.sol";

abstract contract RebateIntegrationBase is Test {
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant CAROL = address(0xCA401);
    address internal constant COMPANY = address(0xC0);
    address internal constant KEEPER = address(0xCEE);
    MembershipHistoryFixture internal governance;
    RebateToken internal weth;
    RebateToken internal usdc;
    PooledVaultFixture internal vault;
    GovernanceFeeRebate internal rebate;
    RevenueTreasuryFixture internal treasury;

    function dnMode() internal pure virtual returns (bool);

    function setUp() public {
        vm.roll(100);
        governance = new MembershipHistoryFixture();
        governance.setMemberForTest(ALICE, true);
        weth = new RebateToken("WETH-test", 18);
        usdc = new RebateToken("USDC-test", 6);
        vm.roll(101);
        vault = new PooledVaultFixture(dnMode(), governance, weth, usdc, COMPANY, 1000);
        rebate = vault.rebate();
        treasury = vault.treasury();
        _deposit(ALICE, 500e6);
        _deposit(BOB, 500e6);
    }

    function _deposit(address account, uint256 amount) internal {
        usdc.mint(account, amount);
        vm.startPrank(account);
        usdc.approve(address(vault), amount);
        vault.deposit(0, amount);
        vm.stopPrank();
    }

    function _fees(uint256 a, uint256 b) internal returns (uint256 id) {
        vm.roll(vm.getBlockNumber() + 1);
        vault.positionManager().accrueFeesForTest(a, b);
        vm.prank(KEEPER);
        vault.collect();
        id = rebate.lotCount();
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _settle() internal {
        vm.startPrank(KEEPER);
        rebate.settle(ALICE, 32);
        rebate.settle(BOB, 32);
        vm.stopPrank();
    }

    function _withdrawAll(address account) internal {
        uint256 amount = vault.shares(account);
        vm.prank(account);
        vault.withdraw(amount);
    }

    function _emptyPositions() internal {
        _withdrawAll(ALICE);
        _withdrawAll(BOB);
    }

    function testPooledOneHundredFeesMixedMembersPayNineFinalCommission() public {
        _fees(0, 100e6);
        assertEq(usdc.balanceOf(address(vault)), 1090e6, "principal plus common 90% net");
        assertEq(usdc.balanceOf(address(rebate)), 2e6);
        assertEq(usdc.balanceOf(address(treasury)), 8e6);
        _settle();
        assertEq(rebate.claimable1(ALICE), 1e6, "member receives own 2 percentage points");
        assertEq(rebate.claimable1(BOB), 0);
        assertEq(usdc.balanceOf(address(treasury)), 9e6);
        assertEq(treasury.bountyReserve(), 450_000);
        assertEq(rebate.totalShares(), vault.totalShares());
        assertEq(vault.accFeePerShare1(), 90e6 * 1e36 / 1000e18, "unchanged common net index");
    }

    function testCompanyWithdrawalCannotSpendRebatePrincipalOrBounties() public {
        _fees(0, 100e6);
        uint256 navBefore = vault.nav();
        vm.startPrank(COMPANY);
        treasury.withdrawCompany(usdc, treasury.available(usdc));
        vm.expectRevert("bounty reserve protected");
        treasury.withdrawCompany(usdc, 1);
        vm.stopPrank();
        _settle();
        vm.prank(KEEPER);
        rebate.claimFor(ALICE);
        assertEq(usdc.balanceOf(ALICE), 1e6);
        assertEq(vault.nav(), navBefore, "rebate never enters or leaves pooled NAV");
        assertEq(usdc.balanceOf(address(treasury)), 400_000 + 1e6);
        assertEq(treasury.bountyReserve(), 450_000, "rebate never uses bounty reserve");
    }

    function testUnauthorizedUserCannotTakeCompanyRevenueOrForgeFees() public {
        _fees(0, 100e6);
        vm.prank(ALICE);
        vm.expectRevert("company only");
        treasury.withdrawCompany(usdc, 1);
        vm.prank(COMPANY);
        vm.expectRevert(GovernanceFeeRebate.PoolOnly.selector);
        rebate.recordFees(0, 100e6, 0, 10e6);
        vm.prank(COMPANY);
        vm.expectRevert(GovernanceFeeRebate.PoolOnly.selector);
        rebate.setShares(COMPANY, 1000e18);
        vm.prank(address(vault));
        vm.expectRevert(GovernanceFeeRebate.InvalidFunding.selector);
        rebate.recordFees(0, 100e6, 0, 10e6);
    }

    function testPublicClaimCannotRedirectOrPayTwice() public {
        _fees(100e18, 100e6);
        _settle();
        vm.prank(KEEPER);
        rebate.claimFor(ALICE);
        assertEq(weth.balanceOf(ALICE), 1e18);
        assertEq(usdc.balanceOf(ALICE), 1e6);
        assertEq(weth.balanceOf(KEEPER), 0);
        vm.prank(COMPANY);
        rebate.claimFor(ALICE);
        _settle();
        rebate.claimFor(ALICE);
        assertEq(weth.balanceOf(ALICE), 1e18);
        assertEq(usdc.balanceOf(ALICE), 1e6);
        assertEq(rebate.reserved0(), 0);
        assertEq(rebate.reserved1(), 0);
    }

    function testThirdCumulativeMissAutomaticallyRestoresNormalFee() public {
        _fees(0, 100e6);
        governance.finalizedParticipationForTest(ALICE, false);
        governance.finalizedParticipationForTest(ALICE, true); // no reset
        governance.finalizedParticipationForTest(ALICE, false);
        assertTrue(governance.active(ALICE));
        governance.finalizedParticipationForTest(ALICE, false);
        assertFalse(governance.active(ALICE));
        assertEq(governance.MISSED_VOTES_LIMIT(), 3);
        _fees(0, 100e6);
        (bool known, uint256 rate) = rebate.effectiveRate(ALICE, 2);
        assertTrue(known);
        assertEq(rate, 1000, "no pool admin transaction necessary after exclusion");
        _settle();
        assertEq(rebate.claimable1(ALICE), 1e6, "old collected rights survive exclusion");
        rebate.claimFor(ALICE);
        assertEq(usdc.balanceOf(ALICE), 1e6);
    }

    function testAdmissionDoesNotDiscountFeesAccruedBeforeAdmission() public {
        vm.roll(102);
        vault.positionManager().accrueFeesForTest(0, 100e6);
        governance.setMemberForTest(BOB, true);
        vm.roll(103);
        vault.collect();
        vm.roll(104);
        rebate.settle(BOB, 32);
        assertEq(rebate.claimable1(BOB), 0, "mixed-status interval stays at normal rate");
        _fees(0, 100e6);
        rebate.settle(BOB, 32);
        assertEq(rebate.claimable1(BOB), 1e6, "next full eligible interval receives rebate");
    }

    function testReadmissionAndWalletRotationHaveProspectiveEffectsOnly() public {
        _fees(0, 100e6);
        governance.setMemberForTest(ALICE, false);
        governance.setMemberForTest(BOB, true);
        _fees(0, 100e6); // rotation interrupted this interval
        _fees(0, 100e6); // Bob now active throughout
        _settle();
        assertEq(rebate.claimable1(ALICE), 1e6);
        assertEq(rebate.claimable1(BOB), 1e6);
        governance.setMemberForTest(ALICE, true);
        vm.roll(vm.getBlockNumber() + 1);
        vault.collect(); // public checkpoint closes transition, even with zero fees
        _fees(0, 100e6);
        _settle();
        assertEq(rebate.claimable1(ALICE), 2e6);
        assertEq(rebate.claimable1(BOB), 2e6);
    }

    function testNoSameBlockClaimOrHistoryRewrite() public {
        vm.roll(102);
        vault.positionManager().accrueFeesForTest(0, 100e6);
        vault.collect();
        assertEq(rebate.settle(ALICE, 32), 0, "block history must finish first");
        governance.setMemberForTest(ALICE, false);
        governance.setMemberForTest(ALICE, true);
        vm.roll(103);
        rebate.settle(ALICE, 32);
        assertEq(rebate.claimable1(ALICE), 0, "same-block gap cannot be hidden");
    }

    function testHistoryFailuresDoNotForfeitRightsOrStopPoolOperations() public {
        _fees(0, 100e6);
        for (uint8 mode = 1; mode <= 5; ++mode) {
            governance.setFailureModeForTest(mode);
            uint256 beforeGas = gasleft();
            assertEq(rebate.settle(ALICE, 32), 0);
            // A hostile history call may consume the full 250k stipend;
            // accounting/return decoding must still have a finite envelope.
            assertLt(beforeGas - gasleft(), 360_000, "bounded governance read");
            assertEq(rebate.nextLot(ALICE), 1);
            assertEq(rebate.reserved1(), 2e6);
        }
        // Governance still returns malicious data: fee/share operations work.
        _deposit(CAROL, 10e6);
        _fees(0, 20e6);
        _withdrawAll(CAROL);
        governance.setFailureModeForTest(0);
        assertGt(rebate.settle(ALICE, 32), 0);
        assertGe(rebate.claimable1(ALICE), 1e6, "history recovered, no loss of earlier rights");
    }

    function testFullWithdrawalEmergencyAccountingAndRedepositPreserveHistory() public {
        _fees(0, 100e6);
        uint256 oldShares = vault.shares(ALICE);
        vm.prank(ALICE);
        vault.exitAfterCheckpointForTest(oldShares);
        assertEq(vault.shares(ALICE), 0);
        _fees(0, 100e6);
        _deposit(ALICE, 100e6);
        assertEq(rebate.sharesAt(ALICE, 1), oldShares);
        assertEq(rebate.sharesAt(ALICE, 2), 0);
        rebate.settle(ALICE, 32);
        assertEq(rebate.claimable1(ALICE), 1e6, "durable ledger independent of reset vault stats");
        rebate.claimFor(ALICE);
        assertEq(rebate.totalClaimable1(), 0);
        _fees(0, 100e6);
        rebate.settle(ALICE, 32);
        assertGt(rebate.claimable1(ALICE), 0, "redeposit earns only new period share");
    }

    function testPartialWithdrawalUsesOldWeightForOldFees() public {
        _fees(0, 100e6);
        uint256 half = vault.shares(ALICE) / 2;
        vm.prank(ALICE);
        vault.withdraw(half);
        _fees(0, 100e6);
        rebate.settle(ALICE, 32);
        assertEq(rebate.claimable1(ALICE), 1e6 + uint256(2e6) / 3);
        assertEq(rebate.sharesAt(ALICE, 1), 500e18);
        assertEq(rebate.sharesAt(ALICE, 2), 250e18);
    }

    function testLateDepositCannotDiluteOldRebateAndDoesNotSeePastFees() public {
        _fees(0, 100e6);
        governance.setMemberForTest(CAROL, true);
        _deposit(CAROL, 1000e6);
        _settle();
        rebate.settle(CAROL, 32);
        assertEq(rebate.claimable1(ALICE), 1e6);
        assertEq(rebate.claimable1(CAROL), 0);
        assertEq(rebate.sharesAt(CAROL, 1), 0);
        assertEq(rebate.nextLot(CAROL), 2);
    }

    function testAllNonmembersReleaseWholeCommissionWithoutConfiscatingBounties() public {
        governance.setMemberForTest(ALICE, false);
        _fees(0, 100e6);
        _settle();
        assertEq(rebate.reserved1(), 0);
        assertEq(usdc.balanceOf(address(treasury)), 10e6);
        assertEq(treasury.bountyReserve(), 500_000);
        assertEq(usdc.balanceOf(address(vault)), 1090e6);
    }

    function testAllEligibleMembersPayEightAndNoPositionIsSplit() public {
        governance.setMemberForTest(BOB, true);
        vm.roll(vm.getBlockNumber() + 1);
        vault.collect();
        _fees(0, 100e6);
        _settle();
        assertEq(rebate.claimable1(ALICE), 1e6);
        assertEq(rebate.claimable1(BOB), 1e6);
        assertEq(usdc.balanceOf(address(treasury)), 8e6);
        assertEq(usdc.balanceOf(address(vault)), 1090e6);
        assertEq(vault.totalShares(), 1000e18);
    }

    function testTenPercentEligibleFeesReduceTotalCommissionByTwoPercent() public {
        _emptyPositions();
        _deposit(ALICE, 100e6);
        _deposit(BOB, 900e6);
        _fees(0, 100e6);
        _settle();
        assertEq(rebate.claimable1(ALICE), 200_000);
        assertEq(usdc.balanceOf(address(treasury)), 9_800_000);
        assertEq(usdc.balanceOf(address(vault)), 1090e6);
    }

    function testDustCollectionsCannotCreateZeroValueSettlementBacklog() public {
        for (uint256 i; i < 40; ++i) {
            _fees(0, 1);
        }
        assertEq(rebate.lotCount(), 0);
        assertEq(rebate.reserved1(), 0);
        assertEq(usdc.balanceOf(address(vault)), 1000e6 + 40);
        assertEq(rebate.settle(ALICE, 32), 0);
    }

    function testDustReleasedOnlyAfterEveryHistoricalShareResolved() public {
        _fees(0, 11); // standard commission 1, member commission 0: maximum rebate 1
        rebate.settle(ALICE, 32);
        assertEq(rebate.reserved1(), 1, "cannot sweep an unresolved lot");
        rebate.settle(BOB, 32);
        assertEq(rebate.reserved1(), 0, "two half-unit entitlements round down");
        assertEq(usdc.balanceOf(address(treasury)), 1);
    }

    function testZeroSharesFeesDoNotCreateAnUnpayableReserve() public {
        _emptyPositions();
        _fees(0, 100e6);
        assertEq(rebate.lotCount(), 0);
        assertEq(rebate.reserved1(), 0);
        assertEq(usdc.balanceOf(address(treasury)), 10e6);
    }

    function testClaimReentrancyCannotDoublePay() public {
        _fees(100e18, 0);
        _settle();
        weth.setCallbackForTest(address(rebate), ALICE);
        rebate.claimFor(ALICE);
        assertTrue(weth.callbackBlocked());
        assertEq(weth.balanceOf(ALICE), 1e18);
        assertEq(rebate.reserved0(), 0);
    }

    function testRejectedTokenTransferKeepsClaimAndDoesNotBlockOtherUsers() public {
        _fees(0, 100e6);
        _settle();
        usdc.rejectRecipientForTest(ALICE);
        vm.expectRevert("recipient rejects token");
        rebate.claimFor(ALICE);
        assertEq(rebate.claimable1(ALICE), 1e6);
        assertEq(rebate.reserved1(), 1e6);
        _withdrawAll(BOB);
        _fees(0, 10e6);
        usdc.rejectRecipientForTest(address(0));
        rebate.claimFor(ALICE);
        assertEq(rebate.claimable1(ALICE), 0);
    }

    function testBatchesAreBoundedAndDoNotSkipHistory() public {
        for (uint256 i; i < 35; ++i) {
            _fees(0, 100e6);
        }
        vm.expectRevert(GovernanceFeeRebate.InvalidBatch.selector);
        rebate.settle(ALICE, 33);
        vm.expectRevert(GovernanceFeeRebate.InvalidBatch.selector);
        rebate.settle(ALICE, 0);
        assertEq(rebate.settle(ALICE, 32), 32);
        assertEq(rebate.nextLot(ALICE), 33);
        assertEq(rebate.settle(ALICE, 32), 3);
        assertEq(rebate.claimable1(ALICE), 35e6);
        assertEq(rebate.settle(ALICE, 32), 0);
    }

    function testMissingSettlementDelaysOnlyRevenueReserveNotPoolExit() public {
        _fees(0, 100e6);
        _withdrawAll(ALICE);
        _withdrawAll(BOB);
        assertEq(vault.totalShares(), 0);
        assertEq(rebate.reserved1(), 2e6, "bounded potential rebate awaits optional public settlement");
        assertEq(usdc.balanceOf(ALICE), 545e6);
        assertEq(usdc.balanceOf(BOB), 545e6);
        _settle();
        rebate.claimFor(ALICE);
        assertEq(usdc.balanceOf(ALICE), 546e6);
        assertEq(rebate.reserved1(), 0);
    }

    function testCurrentStatusCannotErasePastClaimOrGrantPastDiscount() public {
        _fees(0, 100e6);
        governance.setMemberForTest(ALICE, false);
        governance.setMemberForTest(BOB, true);
        rebate.settle(ALICE, 32);
        rebate.settle(BOB, 32);
        assertEq(rebate.claimable1(ALICE), 1e6);
        assertEq(rebate.claimable1(BOB), 0);
    }

    function testUnrelatedMemberGrowthDoesNotMakePoolCollectionLoop() public {
        for (uint160 i = 1; i <= 256; ++i) {
            governance.setMemberForTest(address(0x100000 + i), true);
        }
        _fees(0, 100e6);
        _settle();
        assertEq(rebate.claimable1(ALICE), 1e6);
    }

    function testFuzzMixedAllocationConservesAllCommission(uint96 a, uint96 b, uint96 f0, uint64 f1) public {
        _emptyPositions();
        a = uint96(bound(a, 1, 1e12));
        b = uint96(bound(b, 1, 1e12));
        f0 = uint96(bound(f0, 0, 1e26));
        f1 = uint64(bound(f1, 10, 1e15));
        _deposit(ALICE, a);
        _deposit(BOB, b);
        _fees(f0, f1);
        _settle();
        uint256 weight = uint256(a);
        uint256 total = uint256(a) + uint256(b);
        uint256 c0 = uint256(f0) / 10;
        uint256 c1 = uint256(f1) / 10;
        uint256 r0 = Math.mulDiv(c0 - uint256(f0) * 8 / 100, weight, total);
        uint256 r1 = Math.mulDiv(c1 - uint256(f1) * 8 / 100, weight, total);
        assertEq(rebate.claimable0(ALICE), r0);
        assertEq(rebate.claimable1(ALICE), r1);
        rebate.claimFor(ALICE);
        assertEq(usdc.balanceOf(address(treasury)) + r1, c1);
        assertEq(weth.balanceOf(address(treasury)) + r0, c0);
        assertEq(usdc.balanceOf(address(vault)), total + f1 - c1);
        assertEq(weth.balanceOf(address(vault)), uint256(f0) - c0);
        assertEq(rebate.reserved0(), 0);
        assertEq(rebate.reserved1(), 0);
    }

    function testFuzzSingleEligibleHolderPaysExactlyRoundedEightPercent(uint96 fee0, uint64 fee1) public {
        _emptyPositions();
        _deposit(ALICE, 500e6);
        _fees(fee0, fee1);
        _settle();
        rebate.claimFor(ALICE);
        assertEq(weth.balanceOf(address(treasury)), uint256(fee0) * 8 / 100);
        assertEq(usdc.balanceOf(address(treasury)), uint256(fee1) * 8 / 100);
    }

    function testFuzzMemberFractionOnlyReducesProportionalRevenue(uint32 eligible, uint64 fee) public {
        _emptyPositions();
        uint256 memberDeposit = bound(eligible, 1, 999) * 1e6;
        _deposit(ALICE, memberDeposit);
        _deposit(BOB, 1000e6 - memberDeposit);
        fee = uint64(bound(fee, 100e6, 1e15));
        _fees(0, fee);
        _settle();
        uint256 actualRebate = rebate.claimable1(ALICE);
        assertEq(actualRebate, Math.mulDiv(uint256(fee) / 10 - uint256(fee) * 8 / 100, memberDeposit, 1000e6));
        assertEq(usdc.balanceOf(address(treasury)), uint256(fee) / 10 - actualRebate);
    }
}

contract StandardRebateIntegrationTest is RebateIntegrationBase {
    function dnMode() internal pure override returns (bool) {
        return false;
    }
}

contract DnRebateIntegrationTest is RebateIntegrationBase {
    function dnMode() internal pure override returns (bool) {
        return true;
    }
}

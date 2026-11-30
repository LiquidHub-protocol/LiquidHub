// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {GovernanceFeeRebate} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {RebateToken, MembershipHistoryFixture, PooledVaultFixture, RevenueTreasuryFixture} from "./Fixtures.sol";

/// @dev Deliberately mutable test double to prove rate drift is rejected.
contract MutablePoolRateFixture {
    uint256 public commissionRate;

    constructor(uint256 rate) {
        commissionRate = rate;
    }

    function setRateForTest(uint256 rate) external {
        commissionRate = rate;
    }
}

abstract contract PoolRatesBase is Test {
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);
    address private constant COMPANY = address(0xC0);
    MembershipHistoryFixture private governance;

    struct Pool {
        RebateToken token0;
        RebateToken token1;
        PooledVaultFixture vault;
        GovernanceFeeRebate rebate;
        RevenueTreasuryFixture treasury;
    }

    function dnMode() internal pure virtual returns (bool);

    function setUp() public {
        vm.roll(100);
        governance = new MembershipHistoryFixture();
        governance.setMemberForTest(ALICE, true);
        vm.roll(101);
    }

    function _pool(uint256 rate) private returns (Pool memory p) {
        return _poolWithMode(rate, dnMode());
    }

    function _poolWithMode(uint256 rate, bool dn) private returns (Pool memory p) {
        p.token0 = new RebateToken("rate-token-18", 18);
        p.token1 = new RebateToken("rate-token-6", 6);
        p.vault = new PooledVaultFixture(dn, governance, p.token0, p.token1, COMPANY, rate);
        p.rebate = p.vault.rebate();
        p.treasury = p.vault.treasury();
    }

    function _deposit(Pool memory p, address user, uint256 amount) private {
        p.token1.mint(user, amount);
        vm.startPrank(user);
        p.token1.approve(address(p.vault), amount);
        p.vault.deposit(0, amount);
        vm.stopPrank();
    }

    function _fees(Pool memory p, uint256 a, uint256 b) private {
        vm.roll(vm.getBlockNumber() + 1);
        p.vault.positionManager().accrueFeesForTest(a, b);
        p.vault.collect();
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _settle(Pool memory p) private {
        p.rebate.settle(ALICE, 32);
        p.rebate.settle(BOB, 32);
        p.rebate.claimFor(ALICE);
        p.rebate.claimFor(BOB);
    }

    // Ordinary integer arithmetic independent from the component's mulDiv.
    // Callers bound gross to uint128 so these products cannot overflow.
    function _reference(uint256 gross, uint256 rate) private pure returns (uint256 normal, uint256 discount) {
        uint256 member = rate < 200 ? 0 : rate - 200;
        normal = gross * rate / 10_000;
        discount = normal - gross * member / 10_000;
    }

    function _single(uint256 rate, uint256 a, uint256 b) private {
        Pool memory p = _pool(rate);
        _deposit(p, ALICE, 500e6);
        _fees(p, a, b);
        (uint256 c0, uint256 r0) = _reference(a, rate);
        (uint256 c1, uint256 r1) = _reference(b, rate);
        _settle(p);
        assertEq(p.vault.commissionRate(), rate);
        assertEq(p.rebate.NORMAL_BPS(), rate);
        assertEq(p.rebate.MEMBER_BPS(), rate > 200 ? rate - 200 : 0);
        assertEq(p.token0.balanceOf(ALICE), r0);
        assertEq(p.token1.balanceOf(ALICE), r1);
        assertEq(p.token0.balanceOf(address(p.treasury)), c0 - r0);
        assertEq(p.token1.balanceOf(address(p.treasury)), c1 - r1);
        assertEq(p.token0.balanceOf(address(p.vault)), a - c0);
        assertEq(p.token1.balanceOf(address(p.vault)), 500e6 + b - c1);
        assertEq(p.rebate.reserved0(), 0);
        assertEq(p.rebate.reserved1(), 0);
        assertEq(p.vault.totalShares(), 500e18, "pooled shares unchanged by discount");
    }

    function testBoundaryMatrixUsesPoolReferenceAndNeverPaysMoreThanItsCommission() public {
        uint256[5] memory rates = [uint256(1000), 1100, 1200, 1500, 2000];
        for (uint256 i; i < rates.length; ++i) {
            _single(rates[i], 100e18, 100e6);
        }
    }

    function testAuthorPointAndPersonalRebateUseDifferentBasesForBothTokens() public {
        _checkAuthorSplit(1000);
        _checkAuthorSplit(2000);
    }

    function _checkAuthorSplit(uint256 rate) private {
        // Alice holds a quarter of the shares. The author has no shares and
        // gives up membership before collection, with its keeper still covered.
        address author = address(0xA017);
        governance.setMemberForTest(author, true);
        vm.roll(vm.getBlockNumber() + 1);
        RebateToken first = new RebateToken("T18", 18);
        RebateToken second = new RebateToken("T6", 6);
        MutablePoolRateFixture source = new MutablePoolRateFixture(rate);
        RevenueTreasuryFixture sink = new RevenueTreasuryFixture(COMPANY, second);
        GovernanceFeeRebate escrow = new GovernanceFeeRebate(
            address(source), address(this), address(governance), address(sink), first, second, rate, author, address(0xB017)
        );
        sink.installSourceForTest(address(escrow));
        escrow.startAuthorCoverage();
        vm.startPrank(address(source));
        escrow.setShares(ALICE, 1);
        escrow.setShares(BOB, 3);
        vm.stopPrank();
        governance.setMemberForTest(author, false);
        first.mint(address(this), rate * 1e18);
        second.mint(address(this), rate * 1e6);
        first.approve(address(escrow), rate * 1e18);
        second.approve(address(escrow), rate * 1e6);
        escrow.recordRevenue(address(first), rate * 1e18);
        escrow.recordRevenue(address(second), rate * 1e6);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(address(source));
        escrow.recordFees(10_000e18, 10_000e6, rate * 1e18, rate * 1e6);
        vm.roll(vm.getBlockNumber() + 1);
        escrow.settle(ALICE, 1);
        escrow.settle(BOB, 1);
        escrow.claimFor(ALICE);
        assertEq(first.balanceOf(ALICE), 50e18);
        assertEq(second.balanceOf(ALICE), 50e6);
        assertEq(first.balanceOf(address(sink)), (rate - 150) * 1e18);
        assertEq(second.balanceOf(address(sink)), (rate - 150) * 1e6);
        assertEq(escrow.authorCredit0(), 100e18);
        assertEq(escrow.authorCredit1(), 100e6);

        first.rejectRecipientForTest(author);
        vm.expectRevert();
        escrow.claimAuthor(address(first));
        escrow.claimAuthor(address(second));
        assertEq(escrow.authorCredit0(), 100e18);
        assertEq(escrow.authorPaid0(), 0);
        assertEq(second.balanceOf(author), 100e6);
        first.rejectRecipientForTest(address(0));
        escrow.claimAuthor(address(first));
        escrow.claimAuthor(address(first));
        assertEq(first.balanceOf(author), 100e18);
        assertEq(escrow.authorPaid0(), 100e18);
        assertEq(escrow.authorCredit0(), 0);
        assertEq(escrow.authorCredit1(), 0);
    }

    function testDustMatrixUsesDifferenceOfRoundedCommissions() public {
        uint256[5] memory rates = [uint256(1000), 1100, 1200, 1500, 2000];
        for (uint256 i; i < rates.length; ++i) {
            _single(rates[i], 11, 20);
        }
        assertEq(10 * uint256(1000) / 10_000 - 10 * uint256(800) / 10_000, 1);
        assertEq(10 * uint256(200) / 10_000, 0, "rounding discount separately would underfund reserve");
    }

    function testBelowTenPercentIsRejected() public {
        uint256[8] memory rates = [uint256(0), 1, 199, 200, 500, 799, 800, 999];
        Pool memory p = _pool(1000);
        for (uint256 i; i < rates.length; ++i) {
            vm.expectRevert(GovernanceFeeRebate.InvalidConfiguration.selector);
            new GovernanceFeeRebate(
                address(p.vault), address(p.vault), address(governance), address(p.treasury),
                p.token0, p.token1, rates[i], address(0), address(0)
            );
        }
    }

    function testExistingPoolAndRebateRateMismatchIsRejectedAtConstruction() public {
        Pool memory p = _pool(1000);
        vm.expectRevert(GovernanceFeeRebate.InvalidConfiguration.selector);
        new GovernanceFeeRebate(
            address(p.vault), address(p.vault), address(governance), address(p.treasury), p.token0, p.token1, 1500, address(0), address(0)
        );
    }

    function testUnsupportedNormalRateRejectedWithoutChangingAnyExistingPool() public {
        Pool memory p = _pool(1000);
        vm.expectRevert(GovernanceFeeRebate.InvalidConfiguration.selector);
        new GovernanceFeeRebate(
            address(p.vault), address(p.vault), address(governance), address(p.treasury), p.token0, p.token1, 2001, address(0), address(0)
        );
        assertEq(p.rebate.NORMAL_BPS(), 1000);
    }

    function testRuntimeRateDriftFailsClosedButPreservesOldClaims() public {
        Pool memory p = _pool(1000);
        MutablePoolRateFixture source = new MutablePoolRateFixture(1000);
        RevenueTreasuryFixture sink = new RevenueTreasuryFixture(COMPANY, p.token1);
        GovernanceFeeRebate linked = new GovernanceFeeRebate(
            address(source), address(this), address(governance), address(sink), p.token0, p.token1, 1000, address(0), address(0)
        );
        sink.installSourceForTest(address(linked));
        vm.prank(address(source));
        linked.setShares(ALICE, 1);
        p.token1.mint(address(this), 10e6);
        p.token1.approve(address(linked), 10e6);
        linked.recordRevenue(address(p.token1), 10e6);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(address(source));
        linked.recordFees(0, 100e6, 0, 10e6);
        source.setRateForTest(1500);
        vm.prank(address(source));
        vm.expectRevert(GovernanceFeeRebate.InvalidConfiguration.selector);
        linked.recordFees(0, 0, 0, 0);
        assertEq(linked.NORMAL_BPS(), 1000);
        assertEq(linked.lotCount(), 1);
        assertEq(linked.pendingCommission1(), 0);
        vm.roll(vm.getBlockNumber() + 1);
        linked.settle(ALICE, 32);
        linked.claimFor(ALICE);
        assertEq(p.token1.balanceOf(ALICE), 2e6, "old interval keeps pinned 1000/800 rates");
        assertEq(p.token1.balanceOf(address(sink)), 8e6);
    }

    function testWrongFixedTwelvePercentFundingCannotPassTenPercentPoolHook() public {
        Pool memory p = _pool(1000);
        vm.prank(address(p.vault));
        vm.expectRevert(GovernanceFeeRebate.InvalidFunding.selector);
        p.rebate.recordFees(0, 100e6, 0, 12e6);
        assertEq(p.rebate.lotCount(), 0);
    }

    function testNoPublicRateSetterExists() public {
        Pool memory p = _pool(1000);
        (bool ok,) = address(p.rebate).call(abi.encodeWithSignature("setRates(uint256,uint256)", 1200, 1000));
        assertFalse(ok);
        assertEq(p.rebate.NORMAL_BPS(), 1000);
        assertEq(p.rebate.MEMBER_BPS(), 800);
    }

    function testDifferentRateKeepsPastRightsAfterExclusionWithdrawalAndRedeposit() public {
        Pool memory p = _pool(1500);
        _deposit(p, ALICE, 500e6);
        _fees(p, 0, 100e6);
        governance.setMemberForTest(ALICE, false);
        vm.roll(vm.getBlockNumber() + 1);
        _fees(p, 0, 100e6);
        uint256 shares = p.vault.shares(ALICE);
        vm.prank(ALICE);
        p.vault.withdraw(shares);
        _deposit(p, ALICE, 500e6);
        uint256 before = p.token1.balanceOf(ALICE);
        p.rebate.settle(ALICE, 32);
        assertEq(p.rebate.claimable1(ALICE), 2e6, "only first completed eligible period");
        p.rebate.claimFor(ALICE);
        assertEq(p.token1.balanceOf(ALICE) - before, 2e6);
        assertEq(p.token1.balanceOf(address(p.treasury)), 28e6);
        assertEq(p.rebate.reserved1(), 0);
        (bool known, uint256 rate) = p.rebate.effectiveRate(ALICE, 2);
        assertTrue(known);
        assertEq(rate, 1500, "excluded member reverts to its own pool rate");
    }

    function testNoSharesForwardWholeCommissionForAnySupportedRate() public {
        uint256[4] memory rates = [uint256(1000), 1200, 1500, 2000];
        for (uint256 i; i < rates.length; ++i) {
            Pool memory p = _pool(rates[i]);
            _fees(p, 0, 100e6);
            assertEq(p.token1.balanceOf(address(p.treasury)), 100e6 * rates[i] / 10_000);
            assertEq(p.rebate.reserved1(), 0);
            assertEq(p.rebate.lotCount(), 0);
        }
    }

    function testLargestLpCollectionAmountsKeepExactSingleMemberRate() public {
        _single(2000, type(uint128).max, type(uint128).max);
    }

    function testFuzzAllPoolRatesAndWeightsConserveCommissions(
        uint16 rawRate,
        uint96 raw0,
        uint64 raw1,
        uint32 rawAlice,
        uint32 rawBob
    ) public {
        uint256 rate = bound(rawRate, 1000, 2000);
        uint256 a = bound(raw0, 0, 1e26);
        uint256 b = uint256(raw1);
        uint256 alice = bound(rawAlice, 1, 1e12);
        uint256 bob = bound(rawBob, 1, 1e12);
        Pool memory p = _pool(rate);
        _deposit(p, ALICE, alice);
        _deposit(p, BOB, bob);
        _fees(p, a, b);
        (uint256 c0, uint256 max0) = _reference(a, rate);
        (uint256 c1, uint256 max1) = _reference(b, rate);
        uint256 expected0 = Math.mulDiv(max0, alice, alice + bob);
        uint256 expected1 = Math.mulDiv(max1, alice, alice + bob);
        _settle(p);
        assertEq(p.token0.balanceOf(ALICE), expected0);
        assertEq(p.token1.balanceOf(ALICE), expected1);
        assertEq(p.token0.balanceOf(address(p.treasury)) + expected0, c0);
        assertEq(p.token1.balanceOf(address(p.treasury)) + expected1, c1);
        assertEq(p.token0.balanceOf(address(p.vault)), a - c0);
        assertEq(p.token1.balanceOf(address(p.vault)), alice + bob + b - c1);
        assertEq(p.rebate.reserved0(), 0);
        assertEq(p.rebate.reserved1(), 0);
        assertEq(p.rebate.totalShares(), p.vault.totalShares());
    }

    function testFuzzSingleMemberExactFeeForAllRates(uint16 rawRate, uint96 a, uint64 b) public {
        _single(bound(rawRate, 1000, 2000), a, b);
    }

    function testFuzzRejectAllUnsupportedRates(uint256 rate) public {
        rate = bound(rate, 2001, type(uint256).max);
        Pool memory p = _pool(1000);
        vm.expectRevert(GovernanceFeeRebate.InvalidConfiguration.selector);
        new GovernanceFeeRebate(
            address(p.vault), address(p.vault), address(governance), address(p.treasury), p.token0, p.token1, rate, address(0), address(0)
        );
    }
}

contract StandardPoolRatesTest is PoolRatesBase {
    function dnMode() internal pure override returns (bool) {
        return false;
    }
}

contract DnPoolRatesTest is PoolRatesBase {
    function dnMode() internal pure override returns (bool) {
        return true;
    }
}

/// @dev Only this suite mutates the process-wide reference env variable.
contract RebateEnvironmentReferenceTest is Test {
    function readRateForTest(string calldata key) external view returns (uint256) {
        return vm.envUint(key);
    }

    function testEnvironmentReferenceDiffersPerPoolAndCannotMutateExistingInstances() public {
        string memory previous = vm.envOr("TAUX_PRELEV_BPS", string(""));
        vm.roll(100);
        MembershipHistoryFixture governance = new MembershipHistoryFixture();
        RebateToken a = new RebateToken("env-18", 18);
        RebateToken b = new RebateToken("env-6", 6);
        vm.setEnv("TAUX_PRELEV_BPS", "1000");
        PooledVaultFixture standard =
            new PooledVaultFixture(false, governance, a, b, address(0xC0), vm.envUint("TAUX_PRELEV_BPS"));
        vm.setEnv("TAUX_PRELEV_BPS", "1500");
        PooledVaultFixture dn =
            new PooledVaultFixture(true, governance, a, b, address(0xC0), vm.envUint("TAUX_PRELEV_BPS"));
        vm.setEnv("TAUX_PRELEV_BPS", "2000");
        assertEq(standard.rebate().NORMAL_BPS(), 1000);
        assertEq(standard.rebate().MEMBER_BPS(), 800);
        assertEq(dn.rebate().NORMAL_BPS(), 1500);
        assertEq(dn.rebate().MEMBER_BPS(), 1300);
        vm.setEnv("TAUX_PRELEV_BPS", previous);
    }

    function testMissingOrInvalidEnvironmentDoesNotDefaultToTenPercent() public {
        vm.setEnv("REBATE_INVALID_TAUX_PRELEV_BPS", "");
        vm.expectRevert();
        this.readRateForTest("REBATE_INVALID_TAUX_PRELEV_BPS");
        vm.setEnv("REBATE_INVALID_TAUX_PRELEV_BPS", "eight-percent");
        vm.expectRevert();
        this.readRateForTest("REBATE_INVALID_TAUX_PRELEV_BPS");
    }
}

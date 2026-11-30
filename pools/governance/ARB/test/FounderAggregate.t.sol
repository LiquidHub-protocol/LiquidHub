// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";
import {GovernanceExposureJournal} from "../src/GovernanceExposureJournal.sol";
import {IGovernanceExposureJournal} from "../src/interfaces/IGovernanceIntegration.sol";
import {PositionSourceMock} from "./Governance.t.sol";

/// @dev Regression coverage independent of bootstrap admissions and pool funding.
contract FounderAggregateTest is Test {
    address internal constant FOUNDER = address(0xF001);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    GovernanceExposureJournal internal journal;
    GovernanceMembership internal members;
    PositionSourceMock internal first;
    PositionSourceMock internal second;

    function setUp() public {
        vm.warp(100 days);
        journal = new GovernanceExposureJournal(address(this));
        members = new GovernanceMembership(FOUNDER, address(0xF002), address(this), IGovernanceExposureJournal(address(journal)));
        first = _source();
        second = _source();
    }

    function _source() private returns (PositionSourceMock source) {
        source = new PositionSourceMock(journal);
        journal.addSource(address(source), bytes32(0));
    }

    function _advance(uint256 seconds_) private {
        vm.warp(block.timestamp + seconds_);
        vm.roll(block.number + 1);
    }

    function _value(address wallet) private returns (uint256 value) {
        journal.refresh(wallet);
        bool valid;
        (value, valid,,) = journal.snapshot(wallet);
        assertTrue(valid);
    }

    function testFounderCreatedWithoutApplicationQualificationOrGovernanceConfigured() public {
        // No registry, governance, nominee, invested position or prior observation.
        assertEq(members.governance(), address(0));
        assertEq(members.applicationCount(), 0);
        assertEq(journal.walletSourceCount(FOUNDER), 0);
        assertEq(members.account(FOUNDER).stage, 0);
        assertFalse(members.qualified(FOUNDER));
        assertEq(members.memberSeat(FOUNDER), 1);
        assertEq(members.seatCount(), 1);
        assertEq(members.activeMemberCount(), 1);
        assertTrue(members.isEligibleMember(FOUNDER));
        assertTrue(members.financialExempt(1));
        assertEq(members.toleranceUsed(FOUNDER), 0);
        _advance(3650 days);
        assertFalse(members.observe(FOUNDER));
        assertTrue(members.isEligibleMember(FOUNDER));
        assertEq(members.toleranceUsed(FOUNDER), 0);
        vm.prank(FOUNDER);
        vm.expectRevert(GovernanceMembership.InvalidSeat.selector);
        members.resign();
    }

    function testTwoSubthresholdPoolsQualifyAtExactAggregate500() public {
        first.invest(ALICE, 250e8);
        second.invest(ALICE, 250e8);
        // Another investor's capital must not inflate Alice's position.
        first.invest(BOB, 1000e8);
        second.invest(BOB, 1000e8);
        assertEq(_value(ALICE), 500e8);
        assertEq(_value(BOB), 2000e8);
        assertEq(journal.walletSourceCount(ALICE), 2);
        members.observe(ALICE);
        assertEq(members.account(ALICE).stage, 1);
        _advance(7 days);
        members.observe(ALICE);
        assertEq(members.account(ALICE).stage, 2);
        _advance(7 days);
        members.observe(ALICE);
        assertEq(members.account(ALICE).stage, 3);
        assertTrue(members.qualified(ALICE));
        assertEq(members.memberSeat(ALICE), 0, "Qualification alone cannot admit an external member");
    }

    function testWithdrawalResetUsesRemainingAggregateRatherThanEachPool() public {
        first.invest(ALICE, 350e8);
        second.invest(ALICE, 250e8);
        members.observe(ALICE);
        _advance(7 days);
        members.observe(ALICE);
        _advance(7 days);
        members.observe(ALICE);
        (,, uint64 generation,) = journal.snapshot(ALICE);
        first.withdraw(ALICE, 100e8);
        assertEq(_value(ALICE), 500e8);
        (,, uint64 unchanged,) = journal.snapshot(ALICE);
        assertEq(unchanged, generation);
        assertTrue(members.qualified(ALICE));

        second.withdraw(ALICE, 1e8);
        assertEq(_value(ALICE), 499e8);
        (,, uint64 reset,) = journal.snapshot(ALICE);
        assertEq(reset, generation + 1);
        assertFalse(members.qualified(ALICE));
        _advance(901);
        members.observe(ALICE);
        assertEq(members.account(ALICE).stage, 0);
        second.invest(ALICE, 1e8);
        _advance(901);
        members.observe(ALICE);
        assertEq(members.account(ALICE).stage, 1, "Redeposit cannot restore previous milestones");
    }

    function testRefreshAndRepeatedDepositsNeverDoubleCountSources() public {
        first.invest(ALICE, 200e8);
        second.invest(ALICE, 200e8);
        assertEq(_value(ALICE), 400e8);
        assertEq(_value(ALICE), 400e8);
        first.invest(ALICE, 100e8);
        assertEq(_value(ALICE), 500e8);
        assertEq(journal.walletSourceCount(ALICE), 2);
        assertEq(_value(ALICE), 500e8);
        first.withdraw(ALICE, 300e8);
        assertEq(_value(ALICE), 200e8);
        assertEq(journal.walletSourceCount(ALICE), 2, "An empty historical source contributes zero");
    }

    function testQualificationUsesCurrentNetValueRatherThanOriginalDeposits() public {
        first.invest(ALICE, 250e8);
        second.invest(ALICE, 250e8);
        first.setNav(249e8);
        assertEq(_value(ALICE), 499e8);
        members.observe(ALICE);
        assertEq(members.account(ALICE).stage, 0);
        first.setNav(250e8);
        _advance(901);
        members.observe(ALICE);
        assertEq(members.account(ALICE).stage, 1);
    }

    function testMoreThanSixteenPoolsRequireACompleteAggregate() public {
        first.invest(ALICE, 30e8);
        second.invest(ALICE, 30e8);
        for (uint256 i; i < 15; ++i) {
            _source().invest(ALICE, 30e8);
        }
        assertEq(journal.walletSourceCount(ALICE), 17);
        journal.refresh(ALICE);
        (, bool valid,,) = journal.snapshot(ALICE);
        assertFalse(valid, "First page cannot certify an incomplete aggregate");
        assertFalse(members.qualified(ALICE));
        assertEq(_value(ALICE), 510e8);
    }
}

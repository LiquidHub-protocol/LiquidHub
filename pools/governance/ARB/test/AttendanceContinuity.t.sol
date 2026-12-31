// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceFixture, BudgetDollarMock} from "./Governance.t.sol";
import {GovernanceFeeRebate, IERC20} from "../src/GovernanceFeeRebate.sol";
import {BenefitsTreasuryFixture} from "./FactoryMemberBenefits.t.sol";
import {IWrappedGas} from "./PoolAuthorRevenue.t.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";

contract AttendanceContinuityTest is GovernanceFixture {
    uint256 public constant commissionRate = 1000;

    // Same five-absence path on both forks. Fund controlled collection
    // periods with the chain's actual wrapped gas token, without a DEX trade.
    function _feeAsset() private returns (IERC20) {
        if (block.chainid == 42161 || block.chainid == 8453) {
            IWrappedGas wrapped = IWrappedGas(block.chainid == 42161
                ? 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1 : 0x4200000000000000000000000000000000000006);
            assertGt(address(wrapped).code.length, 0);
            vm.deal(address(this), 1 ether);
            wrapped.deposit{value: 1 ether}();
            return wrapped;
        }
        BudgetDollarMock token = new BudgetDollarMock();
        token.mint(address(this), 1 ether);
        return token;
    }

    function _collect(GovernanceFeeRebate escrow, uint256 expected) private {
        _advance(1);
        escrow.recordRevenue(address(escrow.token0()), 0.1 ether);
        escrow.recordFees(1 ether, 0, 0.1 ether, 0);
        _advance(1);
        (bool known, uint256 rate) = escrow.effectiveRate(alice, escrow.lotCount());
        assertTrue(known);
        assertEq(rate, expected);
    }

    function testFifthAbsenceStopsRebateUntilValidReadmissionAndPreservesFounder() public {
        IERC20 asset = _feeAsset();
        GovernanceFeeRebate escrow = new GovernanceFeeRebate(
            address(this), address(this), address(gov), address(new BenefitsTreasuryFixture()),
            asset, new BudgetDollarMock(), commissionRate, address(0), address(0)
        );
        asset.approve(address(escrow), 1 ether);
        escrow.setShares(alice, 1);
        _collect(escrow, 800);
        uint256 seat = members.memberSeat(alice);
        uint256 id = _fifthAwaitingSettlement();
        assertTrue(members.isEligibleMember(alice));
        _finish(id);
        _checkWindow(seat, 5, gov.fifthMissedAt(seat));
        assertFalse(members.isEligibleMember(alice));
        _collect(escrow, 1000); // Overlaps exclusion, even before keeper maintenance.
        members.observe(alice);
        (,,,,uint64 exited,,uint8 reason,bool active) = members.seats(seat);
        assertFalse(active);
        assertEq(reason, 2);
        _collect(escrow, 1000);
        escrow.settle(alice, 32);
        assertEq(escrow.claimable0(alice), 0.02 ether);
        escrow.claimFor(alice);
        assertEq(asset.balanceOf(alice), 0.02 ether);
        uint256 application = _applyAgain();
        vm.expectRevert(GovernanceMembership.NotQualified.selector);
        members.queueAdmission(application);
        vm.warp(uint256(exited) + 30 days);
        members.observe(alice);
        members.queueAdmission(application);
        members.processAdmissions(32);
        assertEq(members.memberSeat(alice), seat);
        assertEq(members.membershipEpoch(seat), 2);
        _checkWindow(seat, 0, 0);
        _collect(escrow, 1000); // Straddles readmission.
        _collect(escrow, 800);
        escrow.settle(alice, 32);
        escrow.claimFor(alice);
        assertEq(asset.balanceOf(alice), 0.04 ether);
        assertEq(members.companySafe(), founder);
        assertEq(members.memberSeat(founder), 0);
        assertEq(members.memberSeat(founderVoter), 1);
        assertTrue(members.isEligibleMember(founderVoter));
        assertEq(gov.missedVotesForSeat(1), 0);
    }

    function _votedRetirement(uint256 nonce) private returns (uint256 id) {
        id = _retirementBallot(nonce);
        vm.prank(bob);
        gov.castVote(id, 1);
        for (uint256 i; i < gov.proposal(id).quorum - 1; ++i) {
            vm.prank(_fixtureWallet(i));
            gov.castVote(id, 1);
        }
    }

    function _execute(uint256 id) private {
        vm.warp(gov.proposal(id).end);
        gov.finalize(id);
        vm.warp(gov.proposal(id).eta);
        gov.execute(id);
    }

    // Independent author and market so the per-author cooldown cannot mask
    // a missing per-seat rule. Alice is eligible but does not participate.
    function _otherRetirement(uint256 nonce) private returns (uint256 id) {
        address vault = address(uint160(0xB0000 + nonce));
        registry.setProtectionModel(vault, bytes32("fixture-model"));
        registry.setCount(11);
        bytes memory payload = abi.encode(vault, uint8(1), keccak256(abi.encode("incident", nonce)));
        vm.prank(bob);
        id = gov.propose(T.Action.RetirePool, payload, keccak256(payload));
        vm.prank(founderVoter);
        gov.support(id);
        assertEq(_openReady(), id);
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        for (uint256 i; i < gov.proposal(id).quorum - 1; ++i) {
            vm.prank(_fixtureWallet(i));
            gov.castVote(id, 1);
        }
    }

    function _checkWindow(uint256 seat, uint256 expected, uint64 last) private view {
        (uint256 missed, uint64 recorded, uint64 earliest) =
            gov.electorateSnapshots().capitalSnapshots().attendanceStatus(seat, members.membershipEpoch(seat));
        assertEq(missed, gov.missedVotesForSeat(seat));
        assertEq(missed, expected);
        assertEq(recorded, last);
        assertEq(earliest, expected == 0 || expected >= 5 ? 0 : last + 30 days);
    }

    function testOnlyEffectiveSettlementStartsWindowAndExactThirtyDaysCounts() public {
        uint256 seat = gov.memberSeat(alice);
        uint256 a = _votedRetirement(9400);
        _execute(a);
        _checkWindow(seat, 0, 0);
        _advance(3 days);
        _finish(a);
        uint64 counted = uint64(vm.getBlockTimestamp());
        _checkWindow(seat, 1, counted);
        vm.warp(counted + 23 days - 1);
        uint256 b = _otherRetirement(9401);
        _advance(1);
        uint256 c = _votedRetirement(9402);
        assertEq(gov.proposal(b).end, counted + 30 days - 1);
        assertEq(gov.proposal(c).end, counted + 30 days);
        vm.warp(gov.proposal(c).end);
        gov.finalize(b);
        gov.finalize(c);
        vm.warp(gov.proposal(c).eta);
        gov.execute(b);
        _finish(b);
        _checkWindow(seat, 1, counted);
        gov.execute(c);
        _checkWindow(seat, 1, counted);
        _finish(c);
        _checkWindow(seat, 2, uint64(vm.getBlockTimestamp()));
        _checkWindow(1, 0, 0);
    }

    function testBacklogCannotSkipThirdAndFourthWarnings() public {
        uint256 seat = gov.memberSeat(alice);
        for (uint256 i; i < 2; ++i) {
            uint256 id = _votedRetirement(9450 + i);
            _execute(id);
            _finish(id);
            _advance(23 days);
        }
        _confirmFixtureActivity();
        uint256 third = _votedRetirement(9452);
        _execute(third);
        assertGt(gov.attendanceCursor(third), 0);
        uint256 stale = _votedRetirement(9453);
        assertGe(gov.proposal(stale).end, gov.proposal(third).end + 30 days);
        _execute(stale);
        assertEq(gov.missedVotesForSeat(seat), 2);
        _finish(third);
        uint64 recorded = uint64(vm.getBlockTimestamp());
        _checkWindow(seat, 3, recorded);
        _finish(stale);
        _checkWindow(seat, 3, recorded);
        _advance(23 days);
        _confirmFixtureActivity();
        uint256 fourth = _votedRetirement(9454);
        _execute(fourth);
        _checkWindow(seat, 3, recorded);
        _finish(fourth);
        uint64 warning = uint64(vm.getBlockTimestamp());
        _checkWindow(seat, 4, warning);
        assertGe(warning, recorded + 30 days);
        uint256 tooEarly = _votedRetirement(9455);
        assertLt(gov.proposal(tooEarly).end, warning + 30 days);
        _execute(tooEarly);
        _advance(1 days);
        _finish(tooEarly);
        _checkWindow(seat, 4, warning);
        assertTrue(gov.isEligibleMember(alice));
        _confirmFixtureActivity();
        uint256 fifth = _votedRetirement(9456);
        _execute(fifth);
        _finish(fifth);
        _checkWindow(seat, 5, uint64(vm.getBlockTimestamp()));
        assertGe(gov.fifthMissedAt(seat), warning + 30 days);
        assertFalse(gov.isEligibleMember(alice));
    }

    function testDelayedExecutionAndReadmissionCannotChargeTwoNearbyCloses() public {
        uint256 a = _votedRetirement(9403);
        uint256 seat = gov.memberSeat(alice);
        _execute(a);
        _finish(a);
        uint64 recorded = uint64(vm.getBlockTimestamp());
        vm.prank(alice);
        members.resign();
        _returnWithinWindow();
        assertEq(gov.memberSeat(alice), seat);
        _checkWindow(seat, 1, recorded);
        uint256 b = _otherRetirement(9404);
        assertLt(gov.proposal(b).end, gov.proposal(a).end + 30 days);
        vm.warp(gov.proposal(b).end);
        gov.finalize(b);
        // Execute before expiry but let the final attendance page lag by a month.
        vm.warp(gov.decisionDeadline(b) - 1);
        gov.execute(b);
        _advance(31 days);
        _finish(b);
        _checkWindow(seat, 1, recorded);
    }

    function testExtendedBallotAndEarlierClosingSuccessorShareOneAbsence() public {
        uint256 a = _retirementBallot(9405);
        for (uint256 i; i < 59; ++i) {
            vm.prank(_fixtureWallet(i));
            gov.castVote(a, 1);
        }
        _advance(1 hours);
        uint256 b = _otherRetirement(9406);
        vm.warp(gov.proposal(a).end);
        vm.prank(bob);
        gov.castVote(a, 1);
        assertGt(gov.proposal(a).end, gov.proposal(b).end);
        vm.warp(gov.proposal(a).end);
        gov.finalize(a);
        gov.finalize(b);
        vm.warp(gov.proposal(b).eta);
        gov.execute(a);
        _finish(a);
        gov.execute(b);
        _finish(b);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
        // The extension also prevents another charge 30 days after the original opening.
        uint256 c = _votedRetirement(9407);
        assertLt(gov.proposal(c).end, gov.proposal(a).end + 30 days);
        _execute(c);
        _finish(c);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
    }

    function _finish(uint256 id) private {
        while (gov.closedTechnicalCount() < gov.proposal(id).order) assertTrue(gov.settleAttendance(id, 32));
    }

    function _applyAgain() private returns (uint256 application) {
        journal.refresh(alice);
        vm.prank(alice);
        application = members.submitApplication(bytes32("same seat"));
        _advance(15 minutes);
        members.observe(alice);
        _advance(7 days);
        members.observe(alice);
        _advance(7 days);
        members.observe(alice);
    }

    function _returnWithinWindow() private {
        members.queueAdmission(_applyAgain());
        assertGt(members.processAdmissions(32), 1);
    }

    function testFinancialExpiryDuringBallotWaivesOnlyThatSeatsAbsence() public {
        source.withdraw(alice, 600e8);
        _advance(1 days);
        uint256 id = _votedRetirement(9301);
        assertTrue(gov.isEligibleMember(alice));
        _execute(id);
        assertFalse(gov.isEligibleMember(alice));
        _finish(id);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(_fixtureWallet(96))), 1);
        assertEq(gov.missedVotesForSeat(1), 0);
    }

    function testFinancialExpiryExactlyAtExclusiveBallotEndPreservesAbsence() public {
        uint256 id = _votedRetirement(9303);
        source.withdraw(alice, 600e8);
        _execute(id);
        assertFalse(gov.isEligibleMember(alice));
        _finish(id);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
    }

    function testPersonalRotationDuringBallotPreservesSeatObligation() public {
        _qualify(carol);
        uint256 id = _votedRetirement(9304);
        uint256 seat = gov.memberSeat(alice);
        _advance(2 days);
        members.observe(carol);
        vm.prank(carol);
        gov.consentRotation(seat);
        vm.prank(alice);
        gov.rotateWallet(carol);
        _execute(id);
        _finish(id);
        assertEq(gov.memberSeat(carol), seat);
        assertEq(gov.missedVotesForSeat(seat), 1);
    }

    function testUnavailableAttendanceHistoryDefersPageWithoutBlockingExecution() public {
        uint256 id = _votedRetirement(9305);
        vm.mockCallRevert(address(members), abi.encodeWithSelector(members.attendanceGroupAtClose.selector),
            abi.encodeWithSelector(GovernanceMembership.PendingMembershipUpdate.selector));
        _execute(id);
        assertEq(gov.attendanceCursor(id), 0);
        assertFalse(gov.settleAttendance(id, 32));
        assertEq(gov.closedTechnicalCount(), 0);
        vm.clearMockedCalls();
        _finish(id);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
    }

    function testNewRemoteHorizonDuringNativeBallotMustCoverTheVotingWindow() public {
        _advance(1 days);
        uint256 id = _votedRetirement(9306);
        uint64 opened = gov.proposal(id).start;
        bytes memory query = abi.encodeCall(journal.financialHorizon, (alice));
        vm.mockCall(address(journal), query, abi.encode(opened - 60));
        _execute(id);
        assertEq(gov.attendanceCursor(id), 0);
        assertFalse(gov.settleAttendance(id, 32));
        // The remaining uncertainty now fits inside the seat's unused tolerance.
        vm.mockCall(address(journal), query, abi.encode(opened + 60));
        _finish(id);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
    }

    function testResignationExactlyAtBallotEndCountsAndSurvivesRepeatedReadmission() public {
        uint256 id = _votedRetirement(9302);
        uint256 seat = gov.memberSeat(alice);
        vm.warp(gov.proposal(id).end);
        vm.prank(alice);
        members.resign();
        gov.finalize(id);
        vm.warp(gov.proposal(id).eta);
        gov.execute(id);
        _returnWithinWindow();
        vm.prank(alice);
        members.resign();
        _returnWithinWindow();
        _finish(id);
        assertEq(gov.missedVotesForSeat(seat), 1);
        for (uint64 epoch = 1; epoch <= 3; ++epoch) {
            assertEq(gov.missedVotesForEpoch(seat, epoch, gov.closedTechnicalCount()), 1);
        }
    }

    function _fifthAwaitingSettlement() private returns (uint256 id) {
        uint64 lastCounted;
        for (uint256 i; i < 4; ++i) {
            if (i != 0) _advance(23 days);
            _confirmFixtureActivity();
            uint256 earlier = _votedRetirement(9310 + i);
            _execute(earlier);
            _finish(earlier);
            lastCounted = uint64(vm.getBlockTimestamp());
            _checkWindow(gov.memberSeat(alice), i + 1, lastCounted);
        }
        _advance(23 days);
        _confirmFixtureActivity();
        id = _votedRetirement(9314);
        assertEq(gov.proposal(id).end, lastCounted + 30 days);
        _execute(id);
        _checkWindow(gov.memberSeat(alice), 4, lastCounted);
        assertGt(gov.attendanceCursor(id), 0);
    }

    function testLateFifthAbsenceExcludesReadmittedSeatWhenOrderCloses() public {
        uint256 seat = gov.memberSeat(alice);
        uint256 id = _fifthAwaitingSettlement();
        assertEq(gov.missedVotesForSeat(seat), 4);
        vm.prank(alice);
        members.resign();
        _returnWithinWindow();
        assertTrue(gov.isEligibleMember(alice));
        _finish(id);
        assertEq(gov.missedVotesForSeat(seat), 5);
        assertEq(gov.fifthMissedAt(seat), gov.electorateSnapshots().technicalClosedAt(gov.proposal(id).order));
        assertFalse(gov.isEligibleMember(alice));
    }

    function testLateFifthAbsenceBeforeReadmissionEnforcesWaitFromExit() public {
        uint256 id = _fifthAwaitingSettlement();
        vm.prank(alice);
        members.resign();
        uint64 exited = uint64(vm.getBlockTimestamp());
        _finish(id);
        uint256 application = _applyAgain();
        vm.expectRevert(GovernanceMembership.NotQualified.selector);
        members.queueAdmission(application);
        vm.warp(uint256(exited) + 30 days);
        members.observe(alice);
        members.queueAdmission(application);
        members.processAdmissions(32);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }

    function testLateAttendanceCannotReviveDebtAfterThirtyDayBreak() public {
        uint256 id = _votedRetirement(9320);
        _execute(id);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(alice);
        members.resign();
        _advance(30 days);
        _returnWithinWindow();
        _finish(id);
        assertEq(gov.missedVotesForEpoch(seat, 1, gov.closedTechnicalCount()), 1);
        _checkWindow(seat, 0, 0);
    }
}

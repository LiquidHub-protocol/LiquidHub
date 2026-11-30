// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceFixture} from "./Governance.t.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";

contract AttendanceContinuityTest is GovernanceFixture {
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
        _returnWithinWindow();
        vm.prank(alice);
        members.resign();
        _returnWithinWindow();
        gov.execute(id);
        _finish(id);
        assertEq(gov.missedVotesForSeat(seat), 1);
        for (uint64 epoch = 1; epoch <= 3; ++epoch) {
            assertEq(gov.missedVotesForEpoch(seat, epoch, gov.closedTechnicalCount()), 1);
        }
    }

    function _fifthAwaitingSettlement() private returns (uint256 id) {
        for (uint256 i; i < 4; ++i) {
            uint256 earlier = _votedRetirement(9310 + i);
            _execute(earlier);
            _finish(earlier);
        }
        id = _votedRetirement(9314);
        _execute(id);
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
        assertEq(gov.missedVotesForSeat(seat), 0);
    }
}

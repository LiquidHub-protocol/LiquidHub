// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {GovernanceFixture} from "./Governance.t.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceExposureJournal} from "../src/GovernanceExposureJournal.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";

contract ParticipationPolicyTest is GovernanceFixture {
    function _policy(uint16 current, uint16 pending, uint64 eta, uint64 id) private view {
        (uint16 actual, uint16 announced, uint64 effectiveAt, uint64 changeId) = journal.sensitiveQuorumPolicy();
        assertEq(actual, current);
        assertEq(journal.sensitiveQuorumBps(), current);
        assertEq(announced, pending);
        assertEq(effectiveAt, eta);
        assertEq(changeId, id);
    }

    function testSensitiveQuorumOnlySafeBoundedNoticeAndCancellation() public {
        _policy(4000, 0, 0, 0);
        address[3] memory denied = [founderVoter, alice, address(gov)];
        for (uint256 i; i < denied.length; ++i) {
            vm.prank(denied[i]);
            vm.expectRevert(GovernanceExposureJournal.Unauthorized.selector);
            journal.scheduleSensitiveQuorum(3300);
        }
        vm.startPrank(founder);
        vm.expectRevert(GovernanceExposureJournal.InvalidSensitiveQuorum.selector);
        journal.scheduleSensitiveQuorum(3299);
        vm.expectRevert(GovernanceExposureJournal.InvalidSensitiveQuorum.selector);
        journal.scheduleSensitiveQuorum(5001);
        vm.expectRevert(GovernanceExposureJournal.InvalidSensitiveQuorum.selector);
        journal.scheduleSensitiveQuorum(4000);
        journal.scheduleSensitiveQuorum(3300);
        uint64 eta = uint64(vm.getBlockTimestamp() + 7 days);
        _policy(4000, 3300, eta, 1);
        vm.expectRevert(GovernanceExposureJournal.InvalidQuorumChange.selector);
        journal.scheduleSensitiveQuorum(5000);
        vm.stopPrank();
        vm.prank(founderVoter);
        vm.expectRevert(GovernanceExposureJournal.Unauthorized.selector);
        journal.cancelSensitiveQuorum(1);
        _advance(7 days - 1);
        _policy(4000, 3300, eta, 1);
        vm.startPrank(founder);
        journal.cancelSensitiveQuorum(1);
        _policy(4000, 0, 0, 0);
        journal.scheduleSensitiveQuorum(5000);
        vm.expectRevert(GovernanceExposureJournal.InvalidQuorumChange.selector);
        journal.cancelSensitiveQuorum(1);
        _advance(7 days - 1);
        _policy(4000, 5000, eta + 7 days - 1, 2);
        _advance(1);
        _policy(5000, 0, 0, 0);
        vm.expectRevert(GovernanceExposureJournal.InvalidQuorumChange.selector);
        journal.cancelSensitiveQuorum(2);
        journal.scheduleSensitiveQuorum(3300);
        _policy(5000, 3300, uint64(vm.getBlockTimestamp() + 7 days), 3);
        journal.cancelSensitiveQuorum(3);
        _advance(7 days);
        _policy(5000, 0, 0, 0);
        vm.stopPrank();
    }

    function testSensitiveQuorumIsFrozenAcrossElectoratePagesAtChangeDeadline() public {
        vm.prank(founder);
        journal.scheduleSensitiveQuorum(5000);
        _advance(7 days - 1);
        _ensureBindingPopulation();
        bytes memory payload = _fundedPayload(9310);
        vm.prank(alice);
        uint256 id = gov.propose(T.Action.Development, payload, bytes32("prepare"));
        vm.prank(bob); gov.support(id);
        gov.openNextTechnical();
        uint256 s = gov.proposalSnapshots(id);
        assertGt(s, 0);
        assertEq(gov.proposal(id).start, 0);
        _advance(1);
        _policy(5000, 0, 0, 0);
        for (uint256 i; i < 5 && gov.proposal(id).start == 0; ++i) gov.processElectorate(id, 32);
        assertGt(gov.proposal(id).start, 0);
        assertEq(gov.proposalSnapshots(id), s);
        uint256 total = gov.electorateSnapshots().capitalSnapshots().snapshot(s).total;
        assertGt(total, 0);
        assertEq(gov.electorateSnapshots().capitalSnapshots().quorum(s, true), (total * 40 + 99) / 100);
    }

    function testSensitiveQuorumNewBallotAtMinimumAdoptsWithSameEightyFourVotes() public {
        vm.prank(founder);
        journal.scheduleSensitiveQuorum(3300);
        _advance(7 days);
        uint256 id = _ballotWithSilentInvestors(81);
        uint256 s = gov.proposalSnapshots(id);
        assertEq(gov.proposal(id).yes, 84);
        assertEq(gov.electorateSnapshots().capitalSnapshots().snapshot(s).yes, 49_800e8);
        assertEq(gov.electorateSnapshots().capitalSnapshots().quorum(s, true), 42_834e8);
        _advance(7 days);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
    }

    function testSensitiveQuorumExtensionAndOutcomeUseOriginalRate() public {
        uint256 id = _ballotWithSilentInvestors(81);
        uint256 s = gov.proposalSnapshots(id);
        vm.prank(founder);
        journal.scheduleSensitiveQuorum(3300);
        _advance(7 days);
        _policy(3300, 0, 0, 0);
        assertEq(gov.electorateSnapshots().capitalSnapshots().quorum(s, true), 51_920e8);
        assertEq(gov.proposal(id).end, gov.proposal(id).start + 7 days + 72 hours);
        _advance(72 hours);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.NoQuorum));
    }

    function testSensitiveQuorumChallengeFreezesAtOriginalSnapshotDevelopmentStaysAt25() public {
        vm.prank(founder);
        journal.scheduleSensitiveQuorum(5000);
        _advance(7 days);
        uint256 id = _attendanceBallot(9301);
        uint256 s = gov.proposalSnapshots(id);
        uint256 total = gov.electorateSnapshots().capitalSnapshots().snapshot(s).total;
        assertGt(total, 0);
        assertEq(gov.electorateSnapshots().capitalSnapshots().quorum(s, false), (total + 3) / 4);
        vm.prank(founder);
        journal.scheduleSensitiveQuorum(3300);
        _votes(id, 60);
        _advance(7 days);
        _policy(3300, 0, 0, 0);
        gov.finalize(id);
        vm.prank(_fixtureWallet(1)); gov.supportChallenge(id, bytes32("review"));
        vm.prank(_fixtureWallet(2)); gov.supportChallenge(id, bytes32("review"));
        assertEq(gov.challenge(id).capitalQuorum, (total + 1) / 2);
        assertEq(gov.challenge(id).quorum, (gov.proposal(id).electorate * 60 + 99) / 100);
    }

    function _votes(uint256 id, uint256 count) internal {
        for (uint256 i; i < count; ++i) {
            vm.prank(_fixtureWallet(i));
            gov.castVote(id, 1);
        }
    }

    function testOnlySelfOrSuccessfulVoteRenewsAndFounderNeverExpires() public {
        uint256 seat = gov.memberSeat(alice);
        uint64 first = members.activityUntil(seat);
        assertEq(members.ACTIVITY_PERIOD(), 90 days);
        (,,uint64 admitted,,,,,) = members.seats(seat);
        assertEq(first, admitted + 90 days);
        _advance(1 days);
        members.observe(alice);
        assertEq(members.activityUntil(seat), first);
        vm.expectRevert();
        members.recordVoteActivity(seat);
        vm.prank(founderVoter);
        vm.expectRevert();
        members.confirmActivity();
        vm.prank(alice);
        members.confirmActivity();
        assertEq(members.activityUntil(seat), vm.getBlockTimestamp() + members.ACTIVITY_PERIOD());
        uint256 id = _orientation(9110);
        _advance(1 days);
        vm.prank(alice);
        gov.castVote(id, 3);
        uint64 until = members.activityUntil(seat);
        assertEq(until, vm.getBlockTimestamp() + members.ACTIVITY_PERIOD());
        _advance(1 days);
        vm.prank(alice);
        vm.expectRevert();
        gov.castVote(id, 1);
        assertEq(members.activityUntil(seat), until);
        _advance(until - vm.getBlockTimestamp() - 1);
        assertTrue(members.isEligibleMember(alice));
        _advance(1);
        assertFalse(members.isEligibleMember(alice));
        assertTrue(members.isEligibleMember(founderVoter));
        vm.prank(alice);
        vm.expectRevert();
        members.confirmActivity();
        assertFalse(members.eligibleAtSnapshot(seat, members.revision(), until, 0));
        _advance(1 days);
        members.observe(alice);
        (,,,,,,uint8 reason, bool active) = members.seats(seat);
        assertFalse(active);
        assertEq(reason, 4);
        assertEq(members.periodAt(alice, 0).untilTimestamp, until);
        assertTrue(members.isEligibleMember(founderVoter));
    }

    function _ballotWithSilentInvestors(uint256 firstSilent) private returns (uint256 id) {
        _ensureBindingPopulation();
        for (uint256 i = firstSilent; i < 97; ++i) fixtureSource.invest(_fixtureWallet(i), 9400e8);
        for (uint256 i; i < 3; ++i) {
            _advance(i == 0 ? 6 hours : 7 days);
            for (uint256 k = firstSilent; k < 97; ++k) members.observe(_fixtureWallet(k));
        }
        id = _retirementBallot(8300);
        assertEq(gov.proposal(id).electorate, 100);
        assertEq(gov.proposal(id).quorum, 60);
        _votes(id,firstSilent);
        vm.prank(alice); gov.castVote(id,1);
        vm.prank(bob); gov.castVote(id,1);
        vm.prank(founderVoter); gov.castVote(id,1);
    }

    function testNinetyOneYesWithNineSilentLargeInvestorsPassAtDaySeven() public {
        uint256 id = _ballotWithSilentInvestors(88);
        uint256 s = gov.proposalSnapshots(id);
        assertEq(gov.electorateSnapshots().capitalSnapshots().snapshot(s).total, 99_000e8);
        assertEq(gov.electorateSnapshots().capitalSnapshots().quorum(s,true), 39_600e8);
        assertEq(gov.proposal(id).yes,91);
        assertEq(gov.electorateSnapshots().capitalSnapshots().snapshot(s).yes,54000e8);
        _advance(7 days);
        assertEq(gov.proposal(id).end, gov.proposal(id).start + 7 days);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Adopted));
    }

    function testSilentSeatsExpireWithoutPunishingFailedQuorumOrReducingThresholds() public {
        // Sixteen silent seats still hold enough capped capital to miss quorum.
        uint256 id = _ballotWithSilentInvestors(81);
        uint256 s = gov.proposalSnapshots(id);
        assertEq(gov.electorateSnapshots().capitalSnapshots().snapshot(s).total, 129_800e8);
        assertEq(gov.electorateSnapshots().capitalSnapshots().quorum(s,true), 51_920e8);
        assertEq(gov.proposal(id).yes,84);
        assertEq(gov.electorateSnapshots().capitalSnapshots().snapshot(s).yes,49_800e8);
        _advance(7 days);
        assertEq(gov.proposal(id).end, gov.proposal(id).start + 7 days + 72 hours);
        _advance(72 hours);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.NoQuorum));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(_fixtureWallet(90))),0);
        assertFalse(gov.founderFactoryPhaseActive());
        uint64 until = members.activityUntil(gov.memberSeat(_fixtureWallet(90)));
        _advance(until - vm.getBlockTimestamp());
        assertEq(gov.activeMemberCount(),84);
        for (uint256 i=81; i<97; ++i) members.observe(_fixtureWallet(i));
        assertEq(gov.liveMandates(),84);
        assertTrue(gov.founderFactoryPhaseActive());
        assertFalse(members.hasBindingElectorate());
    }

    function testOneAgainstVoteCanCloseTheFinancialGapForEightyFourSeats() public {
        uint256 id = _ballotWithSilentInvestors(81);
        uint256 snapshotId = gov.proposalSnapshots(id);
        uint64 deadline = gov.proposal(id).end;
        _advance(7 days);
        assertEq(gov.proposal(id).end, deadline + 72 hours);
        vm.prank(_fixtureWallet(81));
        gov.castVote(id, 2);
        assertEq(gov.electorateSnapshots().capitalSnapshots().snapshot(snapshotId).no, 5000e8);
        _advance(72 hours);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
    }

    function testSixtySeatsNeedTwoFurtherExpressedVotesAtSixteenHundredUsd() public {
        _ensureBindingPopulation();
        // 58 x $600, one $10,000 position capped at $5,000 and the founder.
        // The 40 remaining seats each have $1,600 in the same frozen electorate.
        for (uint256 i = 56; i < 97; ++i) fixtureSource.invest(_fixtureWallet(i), i == 56 ? 9400e8 : 1000e8);
        for (uint256 round; round < 3; ++round) {
            _advance(round == 0 ? 6 hours : 7 days);
            for (uint256 i = 56; i < 97; ++i) members.observe(_fixtureWallet(i));
        }
        uint256 id = _retirementBallot(8301);
        uint256 snapshotId = gov.proposalSnapshots(id);
        _votes(id,57);
        vm.prank(alice); gov.castVote(id,1);
        vm.prank(bob); gov.castVote(id,1);
        vm.prank(founderVoter); gov.castVote(id,1);
        assertEq(gov.proposal(id).yes, 60);
        assertEq(gov.electorateSnapshots().capitalSnapshots().snapshot(snapshotId).yes, 39800e8);
        assertEq(gov.electorateSnapshots().capitalSnapshots().quorum(snapshotId,true), 41520e8);
        uint64 deadline = gov.proposal(id).end;
        _advance(7 days);
        assertEq(gov.proposal(id).end, deadline + 72 hours);
        vm.prank(_fixtureWallet(57)); gov.castVote(id,2);
        assertFalse(gov.electorateSnapshots().capitalSnapshots().hasQuorum(snapshotId,true));
        vm.prank(_fixtureWallet(58)); gov.castVote(id,2);
        assertTrue(gov.electorateSnapshots().capitalSnapshots().hasQuorum(snapshotId,true));
        _advance(72 hours);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
    }

    function testIndependentSensitiveResultBeforeExtendedConsultationAttendanceStillOrdered() public {
        _ensureBindingPopulation();
        vm.prank(bob); uint256 a=gov.propose(T.Action.Orientation,abi.encode(bytes32("Q")),bytes32("Q"));
        vm.prank(alice);gov.support(a);
        assertEq(_openReady(),a);
        _votes(a,32);
        _advance(6 hours);
        uint256 b=_retirementBallot(8501);
        _votes(b,60);
        _advance(7 days);
        uint64 closedAt=gov.proposal(b).end;
        assertEq(gov.proposal(a).end, closedAt+66 hours);
        gov.finalize(b);
        assertEq(uint8(gov.proposal(b).result),uint8(TechnicalGovernance.Result.Adopted));
        assertEq(gov.proposal(b).eta, closedAt+48 hours);
        assertEq(gov.finalizedTechnicalCount(),0);
        assertEq(gov.closedTechnicalCount(),0);
        _advance(66 hours);
        gov.finalize(a);
        assertEq(gov.finalizedTechnicalCount(),2);
    }

    function testLastSecondQuorumGivesOneFullDayWithoutReset() public {
        uint256 id=_retirementBallot(8520);
        _votes(id,59);
        uint64 end=gov.proposal(id).end;
        _advance(7 days-1);
        vm.prank(bob);gov.castVote(id,1);
        uint64 revised=end+1 days-1;
        assertEq(gov.proposal(id).end,revised);
        _advance(1 days-1);
        vm.prank(alice);gov.castVote(id,2);
        assertEq(gov.proposal(id).end,revised);
        vm.expectRevert();
        gov.finalize(id);
        _advance(1);
        gov.finalize(id);
        assertEq(gov.proposal(id).eta,revised+48 hours);
    }

    function testLateCapitalQuorumAlsoGetsReactionTime() public {
        _ensureBindingPopulation();
        // 36,000 < 40% of 94,600. One more expressed seat adds 5,000.
        for(uint256 i=60;i<68;++i) fixtureSource.invest(_fixtureWallet(i),4400e8);
        for(uint256 j;j<3;++j) {
            _advance(j==0 ? 6 hours : 7 days);
            for(uint256 i=60;i<68;++i) members.observe(_fixtureWallet(i));
        }
        uint256 id=_retirementBallot(8521);
        _votes(id,60);
        uint64 end=gov.proposal(id).end;
        _advance(6 days + 12 hours);
        vm.prank(_fixtureWallet(60)); gov.castVote(id,2);
        assertEq(gov.proposal(id).end,end+12 hours);
    }

    function testAdditionalLateVoteAfterQuorumDoesNotMoveDeadline() public {
        uint256 id=_retirementBallot(8522);
        _votes(id,60);
        uint64 end=gov.proposal(id).end;
        _advance(7 days-1);
        vm.prank(bob);gov.castVote(id,1);
        assertEq(gov.proposal(id).end,end);
    }
}

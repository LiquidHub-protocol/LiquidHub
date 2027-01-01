// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {GovernanceFixture} from "./Governance.t.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceCapitalSnapshots} from "../src/GovernanceCapitalSnapshots.sol";

contract QuorumExtensionTest is GovernanceFixture {
    function _votes(uint256 id, uint256 from, uint256 until, uint8 choice) private {
        for (uint256 i = from; i < until; ++i) {
            vm.prank(_fixtureWallet(i));
            gov.castVote(id, choice);
        }
    }

    function _at(uint256 time) private {
        vm.warp(time);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _result(uint256 id, TechnicalGovernance.Result expected) private {
        gov.finalize(id); // no fixture votes
        assertEq(uint8(gov.proposal(id).result), uint8(expected));
    }

    function testAbsentLargeInvestorCannotBlockNinetyNineExpressedSeats() public {
        _ensureBindingPopulation();
        source.invest(alice, 50_000e8);
        fixtureSource.invest(alice, 50_000e8);
        for (uint256 i; i < 3; ++i) {
            _advance(i == 0 ? 6 hours : 7 days);
            members.observe(alice);
        }
        (uint256 matured,,,) = journal.votingCapital(alice);
        assertEq(matured, 100_600e8);
        uint256 id = _retirementBallot(7300);
        uint256 snapshotId = gov.proposalSnapshots(id);
        GovernanceCapitalSnapshots capital = gov.electorateSnapshots().capitalSnapshots();
        assertEq(capital.weight(snapshotId, gov.memberSeat(alice)), 5_000e8);
        assertEq(capital.weight(snapshotId, 1), 0);
        assertEq(capital.snapshot(snapshotId).total, 63_800e8);
        assertEq(capital.quorum(snapshotId, true), 25_520e8);
        assertEq(gov.proposal(id).quorum, 60);
        _votes(id, 0, 97, 1);
        vm.prank(bob); gov.castVote(id, 1);
        vm.prank(founderVoter); gov.castVote(id, 1);
        assertEq(gov.proposal(id).yes, 99);
        assertEq(capital.snapshot(snapshotId).yes, 58_800e8);
        _at(gov.proposal(id).start + 7 days);
        _result(id, TechnicalGovernance.Result.Adopted);
    }

    function testOneExtensionAtExactSeatBoundaryKeepsWeightsVotesAndFullWindow() public {
        uint256 id = _retirementBallot(7310);
        uint256 snapshotId = gov.proposalSnapshots(id);
        GovernanceCapitalSnapshots capital = gov.electorateSnapshots().capitalSnapshots();
        assertEq(capital.snapshot(snapshotId).total, 59_400e8);
        uint64 end = gov.proposal(id).end;
        _votes(id, 0, 48, 1);
        vm.prank(bob); gov.castVote(id, 3);
        _at(end - 1);
        assertEq(gov.proposal(id).end, end);
        _at(end);
        assertEq(gov.proposal(id).end, end + 72 hours);
        assertEq(gov.decisionDeadline(id), end + 72 hours + 14 days);
        vm.expectRevert(); gov.finalize(id);
        vm.prank(bob); vm.expectRevert(); gov.castVote(id, 1);
        _votes(id, 48, 60, 1);
        assertEq(gov.proposal(id).end, end + 72 hours);
        assertEq(gov.proposal(id).quorum, 60);
        assertEq(gov.proposalSnapshots(id), snapshotId);
        assertEq(capital.snapshot(snapshotId).yes, 36_000e8);
        _at(end + 72 hours - 1);
        vm.expectRevert(); gov.finalize(id);
        _votes(id, 60, 61, 2);
        _at(end + 72 hours);
        vm.prank(alice); vm.expectRevert(); gov.castVote(id, 1);
        _result(id, TechnicalGovernance.Result.Adopted);
        assertEq(gov.proposal(id).no, 1);
        assertEq(gov.proposal(id).abstain, 1);
        assertEq(gov.proposal(id).eta, end + 72 hours + 48 hours);
    }

    function testAbstentionDoesNotLiftFortySevenToFortyEight() public {
        uint256 id = _retirementBallot(7311);
        _votes(id, 0, 47, 1);
        vm.prank(bob); gov.castVote(id, 3);
        _at(gov.proposal(id).end);
        _result(id, TechnicalGovernance.Result.NoQuorum);
    }

    function testNoSecondExtensionOrAutomaticPassAtFiftyNine() public {
        uint256 id = _retirementBallot(7312);
        _votes(id, 0, 59, 1);
        uint64 end = gov.proposal(id).end;
        _at(end);
        vm.expectRevert(); gov.finalize(id);
        _at(end + 72 hours);
        _result(id, TechnicalGovernance.Result.NoQuorum);
        assertEq(gov.proposal(id).end, end + 72 hours);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }

    function testSensitiveQuorumFractionalBpsRateRoundsUpToLastUsd8Unit() public {
        vm.prank(founder);
        journal.scheduleSensitiveQuorum(3333);
        _advance(7 days);
        uint256 id = _capitalBoundary(1);
        uint256 q = gov.electorateSnapshots().capitalSnapshots().quorum(gov.proposalSnapshots(id), true);
        assertEq(q, 112_500e8 * 3333 / 10_000 + 1);
    }

    function _capitalBoundary(uint256 extra) private returns (uint256 id) {
        _ensureBindingPopulation();
        // 59,400 + 12 * 4,400 + 300 = 112,500. An extra USD8 unit
        // on the uncapped seat must take 36,000 below the extension threshold.
        for (uint256 i = 60; i < 73; ++i) {
            fixtureSource.invest(_fixtureWallet(i), i == 72 ? 300e8 + extra : 4400e8);
        }
        for (uint256 i; i < 3; ++i) {
            _advance(i == 0 ? 6 hours : 7 days);
            for (uint256 j = 60; j < 73; ++j) members.observe(_fixtureWallet(j));
        }
        id = _retirementBallot(7313);
        _votes(id, 0, 60, 1);
        GovernanceCapitalSnapshots capital = gov.electorateSnapshots().capitalSnapshots();
        assertEq(capital.snapshot(gov.proposalSnapshots(id)).total, 112_500e8 + extra);
        assertEq(capital.snapshot(gov.proposalSnapshots(id)).yes, 36_000e8);
        _at(gov.proposal(id).end);
    }

    function testExactCapitalBoundaryAndLateNegativeVoteCount() public {
        uint256 id = _capitalBoundary(0);
        assertEq(gov.proposal(id).end, gov.proposal(id).start + 10 days);
        _votes(id, 60, 61, 2);
        assertFalse(gov.electorateSnapshots().capitalSnapshots().hasQuorum(gov.proposalSnapshots(id), true));
        _votes(id, 61, 62, 2);
        assertTrue(gov.electorateSnapshots().capitalSnapshots().hasQuorum(gov.proposalSnapshots(id), true));
        _at(gov.proposal(id).end);
        _result(id, TechnicalGovernance.Result.Adopted);
    }

    function testJustBelowCapitalBoundaryCannotExtendEvenWithSeatQuorum() public {
        uint256 id = _capitalBoundary(1);
        _result(id, TechnicalGovernance.Result.NoQuorum);
    }

    function testOrientationUsesOnlySeatsAndDevelopmentUsesBothQuorums() public {
        _ensureBindingPopulation();
        uint256 id = _orientation(7314);
        assertEq(gov.proposal(id).quorum, 40);
        _votes(id, 0, 32, 1);
        _at(gov.proposal(id).end);
        _votes(id, 32, 40, 1);
        _at(gov.proposal(id).start + 10 days);
        _result(id, TechnicalGovernance.Result.Adopted);
        id = _attendanceBallot(7315);
        assertEq(gov.proposal(id).quorum, 40);
        assertEq(gov.electorateSnapshots().capitalSnapshots().quorum(gov.proposalSnapshots(id), false), 14_850e8);
        _votes(id, 0, 32, 1);
        _at(gov.proposal(id).end);
        _votes(id, 32, 40, 1);
        _at(gov.proposal(id).start + 10 days);
        _result(id, TechnicalGovernance.Result.Adopted);
    }

    function testFullParticipationTieNeverGetsAnExtension() public {
        uint256 id = _retirementBallot(7316);
        _votes(id, 0, 30, 1);
        _votes(id, 30, 60, 2);
        _at(gov.proposal(id).start + 7 days);
        _result(id, TechnicalGovernance.Result.Tie);
        assertTrue(false, "Intentional failure for required-check CI probe");
    }
}

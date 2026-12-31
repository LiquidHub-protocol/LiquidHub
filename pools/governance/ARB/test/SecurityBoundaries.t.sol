// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard}from "../src/GovernanceTreasuryInstallationGuard.sol";
import {GovernanceFixture, PositionSourceMock, BudgetDollarMock} from "./Governance.t.sol";
import {Test} from "forge-std/Test.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceExecutionLib} from "../src/GovernanceExecutionLib.sol";
import {GovernanceExposureJournal} from "../src/GovernanceExposureJournal.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {IPoolCatalogue} from "../src/interfaces/IGovernanceIntegration.sol";
import {ObjectiveSafetyMock} from "./ObjectiveSafetyMock.sol";

contract GovernanceSecurityBoundariesTest is GovernanceFixture {
    function testPublicInvalidationRequiresExplicitInvalidStateNotUnknownFailure() public {
        uint256 id=_technical(T.Action.RetirePool,abi.encode(address(source),uint8(1),keccak256("fixture evidence")));
        ObjectiveSafetyMock verifier=ObjectiveSafetyMock(address(gov.safetyVerifier()));
        uint256 paid=bounty.paid();
        for(uint8 failure=1;failure<=5;++failure){verifier.setFailure(failure);vm.expectRevert();gov.invalidateProposal(id);assertEq(uint8(gov.proposal(id).result),0);assertEq(bounty.paid(),paid);}
        verifier.setFailure(0);verifier.setAllowed(false);gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Invalidated));
    }
    function _challenge(uint256 id, bytes32 reason) private {
        vm.prank(alice);
        gov.supportChallenge(id, reason);
        vm.prank(bob);
        gov.supportChallenge(id, reason);
    }

    function testFounderAloneCannotCancelAndOneDraftDoesNotBurnAnotherChallenge() public {
        uint256 id = _orientation(5001);
        vm.prank(founderVoter);
        gov.supportChallenge(id, bytes32("draft"));
        assertEq(gov.challenge(id).result, 0);
        _challenge(id, bytes32("actual reason"));
        assertEq(gov.challenge(id).result, 1);
        assertEq(gov.challenge(id).quorum, 2);
        assertEq(gov.challenge(id).end, block.timestamp + 72 hours);
    }

    function testCollectiveCancellationKeepsHistoryAndDoesNotCountAbsence() public {
        uint256 id = _orientation(5002);
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        _challenge(id, bytes32("outside scope"));
        vm.prank(alice);
        gov.castChallengeVote(id, true);
        vm.prank(bob);
        gov.castChallengeVote(id, true);
        _advance(72 hours);
        gov.resolveChallenge(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Cancelled));
        assertEq(
            gov.proposal(id).dossierHash,
            keccak256(abi.encode(T.Action.Orientation, abi.encode(bytes32(uint256(5003)))))
        );
        assertEq(gov.missedVotesForSeat(2), 0);
        vm.expectRevert();
        gov.execute(id);
        vm.expectRevert();
        gov.finalize(id);
    }

    function testAdoptedBallotRemainsContestableUntilExecutionAndAttendanceWaits() public {
        uint256 id = _retirementBallot(5003);
        _yes(id);
        _finalize(id);
        assertEq(gov.closedTechnicalCount(), 0);
        _challenge(id, bytes32("scope after adoption"));
        vm.prank(alice);
        gov.castChallengeVote(id, true);
        vm.prank(bob);
        gov.castChallengeVote(id, true);
        _advance(72 hours);
        vm.expectRevert();
        gov.execute(id);
        gov.resolveChallenge(id);
        assertEq(gov.closedTechnicalCount(), 0);
        vm.warp(gov.proposal(id).eta);
        vm.roll(block.number + 1);
        gov.execute(id);
        assertEq(gov.closedTechnicalCount(), 1);
        assertEq(gov.missedVotesForSeat(1), 0);
    }

    function testAdoptedAttendanceClosesAtDeadlineWithoutExecution() public {
        uint256 id = _retirementBallot(5023);
        _yes(id);
        _finalize(id);
        uint256 cutoff = uint256(gov.proposal(id).eta) + 7 days;
        assertEq(gov.decisionDeadline(id), cutoff);
        vm.warp(cutoff - 1);
        assertFalse(gov.settleAttendance(id,32));
        vm.warp(cutoff);
        assertTrue(gov.settleAttendance(id,32));
        assertEq(gov.closedTechnicalCount(),1);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Adopted));
        assertFalse(gov.settleAttendance(id,32));
        assertEq(gov.missedVotesForSeat(2),0);
    }

    function testLateExecutionCannotCreateAttendanceDebtBeforeSettlement() public {
        uint256 id = _retirementBallot(5024);
        _yes(id);
        _finalize(id);
        address vault = abi.decode(gov.proposal(id).payload, (address));
        assertNotEq(registry.reservationOfVault(vault), bytes32(0));
        vm.warp(uint256(gov.proposal(id).eta) + 7 days);
        vm.expectRevert();
        gov.execute(id);
        vm.prank(address(0xBEEF));
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Expired));
        assertEq(registry.reservationOfVault(vault), bytes32(0));
        assertTrue(registry.isCanonicalActive(vault));
        assertEq(gov.closedTechnicalCount(),1);
        assertEq(gov.missedVotesForSeat(2),0);
    }

    function testDecisionDeadlineLateFinalizationClosesWithoutDebt() public {
        uint256 id = _retirementBallot(5070);
        _yes(id);
        _fixtureVotes(id);
        uint256 cutoff = uint256(gov.proposal(id).end) + 14 days;
        assertEq(gov.decisionDeadline(id), cutoff);
        vm.warp(cutoff);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Expired));
        assertEq(gov.finalizedTechnicalCount(), 1);
        assertEq(gov.closedTechnicalCount(), 1);
        assertEq(gov.missedVotesForSeat(1), 0);
        assertEq(gov.proposal(id).eta, 0);
        vm.expectRevert();
        gov.execute(id);
    }

    function testDecisionDeadlineReviewOnlyFreezesOverlappingTime() public {
        uint256 id = _retirementBallot(5072);
        _yes(id);
        _fixtureVotes(id);
        uint64 end = gov.proposal(id).end;
        vm.warp(end - 1 days);
        _challenge(id, bytes32("overlap"));
        assertEq(gov.decisionDeadline(id), end + 16 days);
        vm.warp(end + 16 days);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Expired));
        assertEq(gov.closedTechnicalCount(), 1);
    }

    function testDecisionDeadlineAdvisoryDirectionHasNoBindingExpiry() public {
        uint256 id = _orientation(5073);
        _yes(id);
        assertEq(gov.decisionDeadline(id), 0);
        _finalize(id);
        assertEq(gov.decisionDeadline(id), 0);
        _advance(32 days);
        gov.execute(id);
    }

    function testDecisionDeadlineLateReviewDoesNotRestartNotice() public {
        uint256 id = _retirementBallot(5071);
        _yes(id);
        _finalize(id);
        _challenge(id, bytes32("review"));
        uint64 cutoff = gov.challenge(id).end + 48 hours + 7 days;
        assertEq(gov.decisionDeadline(id), cutoff);
        vm.warp(cutoff);
        gov.resolveChallenge(id);
        assertEq(gov.decisionDeadline(id), cutoff);
        vm.expectRevert();
        gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Expired));
    }

    function testDecisionDeadlineDevelopmentCappedByFunding() public {
        BudgetDollarMock token = BudgetDollarMock(gov.developmentToken());
        token.mint(alice, 1e6);
        vm.startPrank(alice);
        token.approve(address(gov), 1e6);
        uint64 until = uint64(block.timestamp + 18 days);
        bytes32 project = gov.fundDevelopment(bytes32("terms"), bob, 1e6, until, 1);
        vm.stopPrank();
        vm.prank(bob);
        gov.acceptDevelopment(project);
        uint256 id = _technical(T.Action.Development, abi.encode(project, bytes32("terms")));
        _yes(id);
        _finalize(id);
        assertEq(gov.decisionDeadline(id), until);
        vm.warp(until);
        vm.expectRevert();
        gov.execute(id);
        gov.invalidateProposal(id);
        gov.refundDevelopment(project);
        assertEq(token.balanceOf(alice), 1e6);
    }

    function testRejectedChallengeResumesWithNewNoticeAndCannotRepeat() public {
        uint256 id = _orientation(5004);
        _yes(id);
        _finalize(id);
        _challenge(id, bytes32("disputed"));
        vm.prank(alice);
        gov.castChallengeVote(id, false);
        vm.prank(bob);
        gov.castChallengeVote(id, false);
        _advance(72 hours);
        gov.resolveChallenge(id);
        assertEq(gov.proposal(id).eta, block.timestamp + 48 hours);
        vm.expectRevert();
        gov.execute(id);
        vm.prank(alice);
        vm.expectRevert();
        gov.supportChallenge(id, bytes32("again"));
        _advance(48 hours);
        gov.execute(id);
        vm.expectRevert();
        gov.resolveChallenge(id);
        vm.expectRevert();
        gov.invalidateProposal(id);
    }

    function testChallengeWithoutQuorumCannotCancel() public {
        uint256 id = _orientation(5005);
        _challenge(id, bytes32("no quorum"));
        vm.prank(alice);
        gov.castChallengeVote(id, true);
        _advance(72 hours);
        gov.resolveChallenge(id);
        assertEq(gov.challenge(id).result, 3);
        assertEq(uint8(gov.proposal(id).result), 0);
    }

    function testCancelledPayloadCannotBeResubmittedToEvadeCollectiveReview() public {
        uint256 id = _orientation(5010);
        _challenge(id, bytes32("out of scope"));
        vm.prank(alice);
        gov.castChallengeVote(id, true);
        vm.prank(bob);
        gov.castChallengeVote(id, true);
        _advance(72 hours);
        gov.resolveChallenge(id);
        TechnicalGovernance.Proposal memory old = gov.proposal(id);
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(old.action, old.payload, old.dossierHash);
        vm.prank(alice);
        uint256 corrected = gov.propose(old.action, old.payload, bytes32("new documented proposal"));
        vm.prank(bob);
        gov.support(corrected);
        _authorReady(alice);
        _openReady();
        assertNotEq(gov.proposal(corrected).root, old.root);
        _challenge(corrected, keccak256("new independently reviewable decision"));
        assertEq(gov.challenge(corrected).result, 1);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Cancelled));
    }

    function testTransientObjectiveFailureDoesNotPermanentlyBanTheSameAction() public {
        bytes memory payload = abi.encode(address(source), uint8(1), bytes32("security evidence"));
        uint256 id = _technical(T.Action.RetirePool, payload);
        registry.setCount(5);
        gov.invalidateProposal(id);
        registry.setCount(6);
        vm.prank(alice);
        uint256 next = gov.propose(T.Action.RetirePool, payload, bytes32("new documented conditions"));
        vm.prank(bob);
        gov.support(next);
        _authorReady(alice);
        _openReady();
        assertNotEq(gov.proposal(next).root, gov.proposal(id).root);
        _challenge(next, bytes32("independent review"));
        assertEq(gov.challenge(next).result, 1);
    }

    function testPublicInvalidationChecksContractAndCannotPoisonFutureIds() public {
        vm.expectRevert();
        gov.invalidateProposal(10000);
        uint256 id = _orientation(5006);
        vm.expectRevert();
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), 0);
        assertEq(gov.proposalAuthor(id), alice);
    }

    function testRetirementRequiresTypedReasonAndEvidenceAtEntryAndExecution() public {
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.RetirePool, abi.encode(address(source)), bytes32("missing"));
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.RetirePool, abi.encode(address(source), uint8(0), bytes32("proof")), bytes32("bad reason"));
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.RetirePool, abi.encode(address(source), uint8(1), bytes32(0)), bytes32("missing evidence"));
        uint256 id = _technical(T.Action.RetirePool, abi.encode(address(source), uint8(1), bytes32("incident")));
        _yes(id);
        _finalize(id);
        registry.setCount(5);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Invalidated));
        assertEq(gov.missedVotesForSeat(2), 0);
    }

    function testDevelopmentRequiresFundedAcceptedBoundedCommitment() public {
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.Development, abi.encode(bytes32("fake"), bytes32("terms")), bytes32("dossier"));
        BudgetDollarMock token = BudgetDollarMock(gov.developmentToken());
        token.mint(alice, 100e6);
        vm.startPrank(alice);
        token.approve(address(gov), 100e6);
        bytes32 project = gov.fundDevelopment(bytes32("terms"), bob, 100e6, uint64(block.timestamp + 60 days), 1);
        assertEq(gov.fundedProjectCount(), 1);
        assertEq(gov.fundedProjectId(0), project);
        vm.expectRevert();
        gov.propose(T.Action.Development, abi.encode(project, bytes32("terms")), bytes32("dossier"));
        vm.stopPrank();
        vm.prank(bob);
        gov.acceptDevelopment(project);
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.Development, abi.encode(project, bytes32("other terms")), bytes32("dossier"));
        uint256 id = _technical(T.Action.Development, abi.encode(project, bytes32("terms")));
        _yes(id);
        _finalize(id);
        _advance(48 hours);
        gov.execute(id);
        assertEq(token.balanceOf(bob), 100e6);
        assertEq(token.balanceOf(address(gov)), 0);
        assertTrue(gov.project(project).consumed);
        assertEq(gov.fundedProjectCount(), 0);
    }

    function testExpiredProjectCanBeInvalidatedAndRefundedOnlyToSponsor() public {
        BudgetDollarMock token = BudgetDollarMock(gov.developmentToken());
        token.mint(alice, 1e6);
        vm.startPrank(alice);
        token.approve(address(gov), 1e6);
        bytes32 project = gov.fundDevelopment(bytes32("terms"), bob, 1e6, uint64(block.timestamp + 14 days), 1);
        assertEq(gov.fundedProjectCount(), 1);
        vm.stopPrank();
        vm.prank(bob);
        gov.acceptDevelopment(project);
        uint256 id = _technical(T.Action.Development, abi.encode(project, bytes32("terms")));
        _advance(14 days);
        gov.invalidateProposal(id);
        gov.refundDevelopment(project);
        assertEq(gov.fundedProjectCount(), 0);
        assertEq(token.balanceOf(alice), 1e6);
        assertEq(token.balanceOf(bob), 0);
        vm.expectRevert();
        gov.refundDevelopment(project);
    }

    function testFundedProjectIndexRemovesExpiredEntriesWithoutLosingOtherProjects() public {
        BudgetDollarMock token = BudgetDollarMock(gov.developmentToken());
        token.mint(alice, 2e6);
        vm.startPrank(alice);
        token.approve(address(gov), 2e6);
        bytes32 first = gov.fundDevelopment(bytes32("first"), bob, 1e6, uint64(block.timestamp + 14 days), 1);
        bytes32 second = gov.fundDevelopment(bytes32("second"), bob, 1e6, uint64(block.timestamp + 14 days), 1);
        vm.stopPrank();
        assertEq(gov.projectCount(), 2);
        assertEq(gov.fundedProjectCount(), 2);
        _advance(14 days);
        gov.refundDevelopment(first);
        assertEq(gov.projectCount(), 2);
        assertEq(gov.fundedProjectCount(), 1);
        assertEq(gov.fundedProjectId(0), second);
        gov.refundDevelopment(second);
        assertEq(gov.fundedProjectCount(), 0);
        assertEq(token.balanceOf(alice), 2e6);
    }
}

contract ExposureRoundSecurityTest is Test {
    GovernanceExposureJournal journal;
    PositionSourceMock[] sources;
    address wallet = address(0xA11CE);

    function setUp() public {
        vm.warp(100 days);
        journal = new GovernanceExposureJournal(address(this));
        PoolCatalogue catalogue = new PoolCatalogue(address(this), address(this),new GovernanceTreasuryInstallationGuard());
        journal.configureCatalogue(IPoolCatalogue(address(catalogue)));
        for (uint256 i; i < 33; ++i) {
            PositionSourceMock source = new PositionSourceMock(journal);
            sources.push(source);
            journal.addSource(address(source), 0);
            source.invest(wallet, 1e8);
            source.withdraw(wallet, 1e8);
        }
        sources[0].invest(wallet, 400e8);
        journal.sealInstallation();
        _complete();
    }

    function _complete() private {
        journal.refresh(wallet);
        journal.refresh(wallet);
        journal.refresh(wallet);
    }

    function testPartialPageCannotPauseConfirmedFinancialInsufficiency() public {
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        journal.refresh(wallet);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        (uint256 value, bool valid,, uint64 low) = journal.snapshot(wallet);
        assertTrue(valid);
        assertEq(value, 400e8);
        assertEq(low, 20 minutes);
    }

    function testWithdrawalBetweenPagesUsesCommittedContribution() public {
        sources[0].setNav(800e8);
        journal.refresh(wallet);
        sources[0].withdraw(wallet, 50e8);
        (uint256 value, bool valid,,) = journal.snapshot(wallet);
        assertTrue(valid);
        assertEq(value, 350e8);
        (uint256 cursor,,,,,) = journal.refreshRound(wallet);
        assertEq(cursor, 0);
        _complete();
        (value, valid,,) = journal.snapshot(wallet);
        assertTrue(valid);
        assertEq(value, 750e8);
    }

    function testSevenDaysKnownLowAreNotErasedByRepeatedPartialPages() public {
        for (uint256 i; i < 7 * 24 * 4; ++i) {
            vm.warp(vm.getBlockTimestamp() + 15 minutes);
            _complete();
        }
        (,,, uint64 low) = journal.snapshot(wallet);
        assertEq(low, 7 days);
        assertEq(journal.insufficiencyReachedAt(wallet, 7 days), 100 days + 7 days);
    }

    function testExpiredCommittedQuoteNeverBecomesFreshThroughPartialPage() public {
        vm.warp(vm.getBlockTimestamp() + 31 minutes);
        journal.refresh(wallet);
        (, bool valid,,) = journal.snapshot(wallet);
        assertFalse(valid);
        journal.refresh(wallet);
        journal.refresh(wallet);
        (, valid,,) = journal.snapshot(wallet);
        assertTrue(valid);
    }
}

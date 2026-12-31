// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceFixture} from "./Governance.t.sol";
import {GovernanceBallotLib} from "../src/GovernanceBallotLib.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";
import {GovernanceExecutionLib} from "../src/GovernanceExecutionLib.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {IGovernanceExposureJournal} from "../src/interfaces/IGovernanceIntegration.sol";

contract GovernanceAbuseHardeningTest is GovernanceFixture {
    address private guardian = address(0xBAD1);

    function testObjectiveAdmissionDoesNotLeakMaintenanceHistory() public {
        _qualify(carol);vm.prank(carol);uint256 app=members.submitApplication(bytes32("admission"));
        members.queueAdmission(app);members.processAdmissions(32);
        assertTrue(gov.isEligibleMember(carol));assertEq(gov.maintenanceProposalCount(),0);assertEq(gov.proposalCount(),0);
    }

    function testRecoveryRequiresPreauthorizationTwoDelaysAndNewWalletConsent() public {
        uint256 seat = gov.memberSeat(alice);
        vm.prank(alice); gov.configureWalletRecovery(guardian);
        _qualify(carol);
        vm.prank(guardian); vm.expectRevert(); gov.requestWalletRecovery(seat, carol);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(bob); vm.expectRevert(); gov.requestWalletRecovery(seat, carol);
        vm.prank(guardian); gov.requestWalletRecovery(seat, carol);
        vm.expectRevert(); gov.executeWalletRecovery(seat);
        _advance(7 days - 1); members.observe(carol);
        vm.expectRevert(); gov.executeWalletRecovery(seat);
        _advance(1); members.observe(carol);
        uint64 epoch = members.membershipEpoch(seat);
        gov.executeWalletRecovery(seat);
        assertEq(gov.memberSeat(carol), seat);
        assertEq(members.membershipEpoch(seat), epoch);
        assertEq(gov.memberSeat(alice), 0);
        assertFalse(gov.rotationConsent(seat, carol));
        vm.expectRevert(); gov.executeWalletRecovery(seat);
    }

    function testNewRecoveryMandateCannotBeUsedImmediately() public {
        _qualify(carol);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(alice); gov.configureWalletRecovery(guardian);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(guardian); vm.expectRevert(); gov.requestWalletRecovery(seat, carol);
        _advance(7 days); members.observe(carol);
        vm.prank(guardian); gov.requestWalletRecovery(seat, carol);
        assertEq(gov.memberSeat(alice), seat);
    }

    function testMemberCancelsRecoveryWithoutCompanyApproval() public {
        vm.prank(alice); gov.configureWalletRecovery(guardian);
        _qualify(carol);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(guardian); gov.requestWalletRecovery(seat, carol);
        vm.prank(alice); gov.cancelWalletRecovery();
        _advance(7 days); members.observe(carol);
        vm.expectRevert(); gov.executeWalletRecovery(seat);
        assertEq(gov.memberSeat(alice), seat);
        assertFalse(gov.rotationConsent(seat, carol));
    }

    function testRecoveryCannotReviveAnAutomaticallyExcludedSeat() public {
        vm.prank(alice); gov.configureWalletRecovery(guardian);
        _qualify(carol);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(guardian); gov.requestWalletRecovery(seat, carol);
        source.withdraw(alice, 600e8);
        _advance(7 days); members.observe(alice); members.observe(carol);
        vm.expectRevert(); gov.executeWalletRecovery(seat);
        assertFalse(gov.isEligibleMember(alice));
        assertEq(gov.memberSeat(carol), 0);
    }

    function testConsentIsBoundToChainOwnerNonceAndExpiry() public {
        _qualify(carol);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(carol); gov.consentRotation(seat);
        assertTrue(gov.rotationConsent(seat, carol));
        uint256 chain = block.chainid;
        vm.chainId(chain + 1); assertFalse(gov.rotationConsent(seat, carol));
        vm.chainId(chain);
        vm.prank(alice); gov.configureWalletRecovery(guardian);
        assertFalse(gov.rotationConsent(seat, carol));
        vm.prank(carol); gov.consentRotation(seat);
        _advance(14 days);
        assertFalse(gov.rotationConsent(seat, carol));
        vm.prank(alice); vm.expectRevert(); gov.rotateWallet(carol);
    }

    function testPersonalRecoveryMandateCannotSurviveARealReadmission() public {
        vm.prank(alice); gov.configureWalletRecovery(guardian);
        uint256 seat = gov.memberSeat(alice);
        uint64 epoch = members.membershipEpoch(seat);
        vm.prank(alice); members.resign();
        _advance(15 minutes); members.observe(alice);
        _advance(7 days); members.observe(alice);
        _advance(7 days); members.observe(alice);
        vm.prank(alice); uint256 application = members.submitApplication(bytes32("readmission"));
        members.queueAdmission(application);
        members.openAdmission(application);
        assertEq(gov.memberSeat(alice), seat);
        assertGt(members.membershipEpoch(seat), epoch);
        _qualify(carol);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(guardian); vm.expectRevert(); gov.requestWalletRecovery(seat, carol);
    }

    function testPersonalRecoveryKeepsMissedVotesEpochAndLiveToleranceDebt() public {
        for (uint256 i; i < 2; ++i) {
            if (i != 0) _advance(23 days);
            _confirmFixtureActivity();
            uint256 id = _retirementBallot(4000 + i);
            vm.prank(founderVoter); gov.castVote(id, 1);
            vm.prank(bob); gov.castVote(id, 1);
            _finalize(id);
            _advance(48 hours);
            gov.execute(id);
        }
        uint256 seat = gov.memberSeat(alice);
        uint64 epoch = members.membershipEpoch(seat);
        vm.prank(alice); gov.configureWalletRecovery(guardian);
        _qualify(carol);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(guardian); gov.requestWalletRecovery(seat, carol);
        _advance(5 days); source.withdraw(alice, 600e8);
        _advance(2 days); members.observe(carol);
        assertEq(members.account(alice).used, 0);
        assertEq(members.toleranceUsed(alice), 2 days);
        gov.executeWalletRecovery(seat);
        assertEq(gov.memberSeat(carol), seat);
        assertEq(members.membershipEpoch(seat), epoch);
        assertEq(gov.missedVotesForSeat(seat), 2);
        assertEq(members.toleranceUsed(carol), 2 days);
    }

    function testFounderCannotBeEnrolledInExternalRecoveryOrSubstitution() public {
        vm.prank(founder); vm.expectRevert(); gov.configureWalletRecovery(guardian);
        vm.prank(guardian); vm.expectRevert(); gov.requestWalletRecovery(1, carol);
        vm.expectRevert(); gov.executeWalletRecovery(1);
        vm.prank(founder); vm.expectRevert(); gov.cancelWalletRecovery();
        assertEq(gov.memberSeat(founderVoter), 1);
        assertTrue(gov.isEligibleMember(founderVoter));
    }

    function testRotationDoesNotResetTheThirtyDayAuthorClock() public {
        _qualify(carol);
        uint256 first = _orientation(71);
        _yes(first); _finalize(first);
        uint256 seat = gov.memberSeat(alice);
        uint64 nextAt = gov.nextTechnicalOpening(seat);
        members.observe(carol);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(alice); gov.rotateWallet(carol);
        vm.prank(carol); uint256 next = gov.propose(T.Action.Orientation, abi.encode(bytes32("next")), bytes32("next"));
        vm.prank(bob); gov.support(next);
        assertEq(_openReady(), 0);
        assertEq(gov.proposal(next).start, 0);
        assertEq(gov.nextTechnicalOpening(seat), nextAt);
        vm.warp(nextAt); vm.roll(block.number + 1);
        assertEq(_openReady(), next);
    }

    function testCoolingAuthorCannotBlockAnotherMembersReadyBallot() public {
        uint256 first = _orientation(72); _yes(first); _finalize(first);
        vm.prank(alice); uint256 cooling = gov.propose(T.Action.Orientation, abi.encode(bytes32("cooling")), bytes32("cooling"));
        vm.prank(bob); gov.support(cooling);
        vm.prank(bob); uint256 ready = gov.propose(T.Action.Orientation, abi.encode(bytes32("ready")), bytes32("ready"));
        vm.prank(founderVoter); gov.support(ready);
        assertEq(_openReady(), 0);
        assertEq(_openReady(), ready);
        assertEq(gov.proposal(cooling).start, 0);
        assertEq(gov.readyCount(), 1);
    }

    function testOrientationsCannotCreateAnyMissedVoteDebt() public {
        for (uint256 i; i < 6; ++i) {
            _confirmFixtureActivity();
            uint256 id = _orientation(2000 + i);
            vm.prank(founderVoter); gov.castVote(id, 1);
            vm.prank(bob); gov.castVote(id, 1);
            _finalize(id); _advance(48 hours); gov.settleAttendance(id, 32);
        }
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertTrue(gov.isEligibleMember(alice));
    }

    function testFiveExecutedSelfFundedZeroBudgetProjectsCannotExcludeMembers() public {
        for (uint256 i; i < 5; ++i) {
            _confirmFixtureActivity();
            bytes32 terms = keccak256(abi.encode("self-funded work", i));
            vm.prank(alice);
            bytes32 project = gov.fundDevelopment(terms, alice, 0, uint64(block.timestamp + 365 days), 4);
            assertEq(gov.fundedProjectCount(), 0);
            vm.prank(alice); gov.acceptDevelopment(project);
            uint256 id = _technical(T.Action.Development, abi.encode(project, terms));
            vm.prank(founderVoter); gov.castVote(id, 1);
            vm.prank(bob); gov.castVote(id, 1);
            _finalize(id);
            _advance(48 hours);
            gov.execute(id);
            assertEq(gov.missedVotesForSeat(gov.memberSeat(_fixtureWallet(0))), 0);
            assertEq(gov.activeMemberCount(), 100);
        }
    }

    function testAdoptedRetirementCountsOnlyAfterExecution() public {
        uint256 id = _retirementBallot(5000);
        vm.prank(founderVoter); gov.castVote(id, 1);
        vm.prank(bob); gov.castVote(id, 1);
        _finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
        _advance(48 hours);
        gov.settleAttendance(id, 32);
        assertEq(gov.closedTechnicalCount(), 0);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        gov.execute(id);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
        assertEq(gov.missedVotesForSeat(1), 0);
    }

    function testRejectedRetirementCannotCreateAttendanceDebt() public {
        uint256 id = _retirementBallot(5001);
        vm.prank(founderVoter); gov.castVote(id, 2);
        vm.prank(bob); gov.castVote(id, 2);
        _finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Rejected));
        for (uint256 i; i < 4; ++i) gov.settleAttendance(id, 32);
        assertEq(gov.closedTechnicalCount(), 1);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }

    function testTiedRetirementCannotCreateAttendanceDebt() public {
        uint256 id = _retirementBallot(5002);
        vm.prank(founderVoter); gov.castVote(id, 1);
        vm.prank(bob); gov.castVote(id, 2);
        _finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Tie));
        for (uint256 i; i < 4; ++i) gov.settleAttendance(id, 32);
        assertEq(gov.closedTechnicalCount(), 1);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }

    function testRejectedRetirementRetryCountsOnlyItsExecutedBallot() public {
        uint256 first = _retirementBallot(5010);
        vm.prank(founderVoter); gov.castVote(first, 2);
        vm.prank(bob); gov.castVote(first, 2);
        _finalize(first);
        for (uint256 i; i < 4; ++i) gov.settleAttendance(first, 32);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);

        uint256 retry = _retirementBallot(5010);
        assertNotEq(gov.proposal(retry).root, gov.proposal(first).root);
        assertGt(gov.proposal(retry).order, gov.proposal(first).order);
        vm.prank(founderVoter); gov.castVote(retry, 1);
        vm.prank(bob); gov.castVote(retry, 1);
        _finalize(retry);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        _advance(48 hours);
        gov.execute(retry);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
    }

    function testTiedRetirementContinuationCountsOnlyAfterExecution() public {
        uint256 first = _retirementBallot(5011);
        vm.prank(founderVoter); gov.castVote(first, 1);
        vm.prank(bob); gov.castVote(first, 2);
        _finalize(first);
        for (uint256 i; i < 4; ++i) gov.settleAttendance(first, 32);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);

        uint256 retry = gov.restartTied(first);
        assertNotEq(gov.proposal(retry).root, gov.proposal(first).root);
        _authorReady(alice);
        assertEq(_openReady(), retry);
        vm.prank(founderVoter); gov.castVote(retry, 1);
        vm.prank(bob); gov.castVote(retry, 1);
        _finalize(retry);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        _advance(48 hours);
        gov.execute(retry);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
        vm.expectRevert(); gov.restartTied(first);
    }

    function testTechnicalNoQuorumCannotCreateMissedVoteDebt() public {
        for (uint256 i; i < 6; ++i) {
            _confirmFixtureActivity();
            uint256 id = _attendanceBallot(3000 + i);
            vm.prank(bob); gov.castVote(id, 1);
            vm.warp(gov.proposal(id).end);gov.finalize(id);
            assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.NoQuorum));
        }
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertTrue(gov.isEligibleMember(alice));
    }

    function _shortCommitment(uint256 nonce) private returns (bytes memory payload) {
        _ensureBindingPopulation();
        bytes32 terms = keccak256(abi.encode("accepted bounded work", nonce));
        vm.prank(alice);
        bytes32 project = gov.fundDevelopment(terms, bob, 0, uint64(block.timestamp + 14 days), 4);
        vm.prank(bob); gov.acceptDevelopment(project);
        return abi.encode(project, terms);
    }

    function testExpiredDevelopmentCannotOpenOrCreateAttendanceDebt() public {
        bytes memory payload = _shortCommitment(1);
        vm.prank(alice); uint256 id = gov.propose(T.Action.Development, payload, bytes32("before expiry"));
        vm.prank(bob); gov.support(id);
        _advance(14 days);
        assertEq(gov.openNextTechnical(), 0); // stale head is deferred without opening a ballot
        assertEq(gov.readyCount(), 1);
        assertEq(gov.proposal(id).start, 0);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        gov.invalidateProposal(id);
        assertEq(gov.readyCount(), 0); // invalidation removes the ready entry immediately
        vm.expectRevert(TechnicalGovernance.QuorumUnavailable.selector); gov.openNextTechnical();
        assertGt(_orientation(90001), 0);
    }

    function testConditionsLostDuringVotingCannotCreateRejectedBallotAbsences() public {
        bytes memory payload = _shortCommitment(2);
        vm.prank(alice); uint256 id = gov.propose(T.Action.Development, payload, bytes32("expires in ballot"));
        vm.prank(bob); gov.support(id);
        _advance(8 days); _openReady();
        vm.prank(bob); gov.castVote(id, 2);
        vm.prank(founderVoter); gov.castVote(id, 2);
        _fixtureVotes(id);
        vm.warp(gov.proposal(id).end); vm.roll(block.number + 1);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Rejected));
        for (uint256 i; i < 4; ++i) gov.settleAttendance(id, 32);
        assertEq(gov.closedTechnicalCount(), 1);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertTrue(gov.isEligibleMember(alice));
    }

    function testRejectedBallotAttendanceClosesAfterCommitmentExpires() public {
        bytes memory payload = _shortCommitment(20);
        _advance(6 days);
        vm.prank(alice); uint256 first = gov.propose(T.Action.Orientation, abi.encode(bytes32("first")), bytes32("first"));
        vm.prank(bob); gov.support(first);
        _openReady();
        vm.prank(bob); uint256 second = gov.propose(T.Action.Development, payload, bytes32("second"));
        vm.prank(alice); gov.support(second);
        _openReady();
        vm.prank(alice); gov.castVote(first, 1);
        vm.prank(bob); gov.castVote(first, 1);
        vm.prank(alice); gov.castVote(second, 2);
        vm.prank(bob); gov.castVote(second, 2);
        _fixtureVotes(second);
        for(uint256 i;i<97;++i){vm.prank(_fixtureWallet(i));gov.castVote(first,1);}
        vm.warp(gov.proposal(first).end); vm.roll(block.number + 1);
        gov.finalize(first);
        gov.finalize(second);
        assertEq(uint8(gov.proposal(second).result), uint8(TechnicalGovernance.Result.Rejected));
        vm.warp(gov.proposal(first).eta); vm.roll(block.number + 1);
        gov.settleAttendance(first, 32);
        gov.settleAttendance(second, 32);
        assertEq(gov.closedTechnicalCount(), 2);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(bob)), 0);
    }

    function testWithdrawnHistoryDoesNotGrowMaintenanceIndexOrBlockFIFO() public {
        for (uint256 i; i < 40; ++i) {
            vm.prank(alice);
            uint256 withdrawn = gov.propose(T.Action.Orientation, abi.encode(bytes32(i + 1)), bytes32(i + 1));
            vm.prank(bob); gov.support(withdrawn);
            vm.prank(alice); gov.withdrawProposal(withdrawn);
        }
        assertEq(gov.proposalCount(), 40);
        assertEq(gov.maintenanceProposalCount(), 0);
        vm.prank(bob);
        uint256 valid = gov.propose(T.Action.Orientation, abi.encode(bytes32("valid")), bytes32("valid"));
        vm.prank(founderVoter); gov.support(valid);
        assertEq(gov.maintenanceProposalCount(), 1);
        assertEq(gov.maintenanceProposalId(0), valid);
        assertEq(gov.readyCount(), 1);
        assertEq(_openReady(), valid);
        assertEq(gov.proposal(valid).start, block.timestamp);
    }

    function testTermsExpiredDuringExecutionNoticeCannotAcquireAttendancePenalties() public {
        bytes memory payload = _shortCommitment(3);
        vm.prank(alice); uint256 id = gov.propose(T.Action.Development, payload, bytes32("expires in notice"));
        vm.prank(bob); gov.support(id);
        _advance(6 days); _openReady();
        vm.prank(bob); gov.castVote(id, 1);
        vm.prank(founderVoter); gov.castVote(id, 1);
        _finalize(id); _advance(48 hours);
        gov.settleAttendance(id, 32);
        assertEq(gov.closedTechnicalCount(), 1);
        vm.expectRevert(GovernanceBallotLib.InvalidProposal.selector); gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Expired));
    }

    function _applicants(uint256 n) private returns (uint256[] memory ids) {
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            address candidate = address(uint160(0x50000 + i));
            source.invest(candidate, 500e8); members.observe(candidate);
            vm.prank(candidate); ids[i] = members.submitApplication(keccak256(abi.encode(i)));
        }
        _advance(7 days);
        for (uint256 i; i < n; ++i) members.observe(address(uint160(0x50000 + i)));
        _advance(7 days);
        for (uint256 i; i < n; ++i) {
            members.observe(address(uint160(0x50000 + i)));
            members.queueAdmission(ids[i]);
        }
    }

    function testHundredWithdrawnApplicantsDoNotReserveFutureAdmissionSessions() public {
        uint256[] memory ids = _applicants(101);
        for (uint256 i; i < 100; ++i) source.withdraw(address(uint160(0x50000 + i)), 500e8);
        assertEq(gov.proposalCount(), 0);
        uint256 paid = bounty.paid();
        for (uint256 i; i < 3; ++i) {
            uint256 beforeGas = gasleft();
            assertEq(members.processAdmissions(32), 0);
            assertLt(beforeGas - gasleft(), 4_500_000);
        }
        assertEq(members.nextAdmission(), ids[96]);
        uint256 seat = members.processAdmissions(32);
        assertEq(seat,gov.memberSeat(address(uint160(0x50000+100))));
        assertEq(members.admissionSeat(ids[100]),seat);
        assertEq(gov.proposalCount(),0);
        assertEq(members.admissionQueueLength(), 0);
        assertEq(bounty.paid(), paid);
    }

    function testUnknownCandidateIsDeferredWithoutLosingItsFifoPriority() public {
        uint256[] memory ids = _applicants(3);
        address first = address(uint160(0x50000));
        bytes memory query = abi.encodeCall(IGovernanceExposureJournal.snapshot, (first));
        vm.mockCall(address(journal), query, abi.encode(uint256(0), false, uint64(0), uint64(0)));
        uint256 ticket = members.admissionPriority(ids[0]);
        uint256 seat=members.processAdmissions(32);
        assertEq(members.admissionSeat(ids[1]),seat);
        assertTrue(members.admissionDeferred(ids[0]));
        assertEq(members.admissionPriority(ids[0]), ticket);
        vm.clearMockedCalls();
        members.observe(first); members.queueAdmission(ids[0]);
        assertEq(members.nextAdmission(), ids[0]);
        assertEq(members.admissionPriority(ids[0]), ticket);
        assertGt(members.openAdmission(ids[0]), 0);
    }

    function testStaleObservationsAreDeferredRatherThanCancelled() public {
        uint256[] memory ids = _applicants(2);
        _advance(31 minutes);
        assertEq(members.processAdmissions(1), 0);
        assertTrue(members.admissionDeferred(ids[0]));
        assertEq(members.nextAdmission(), ids[1]);
        members.observe(address(uint160(0x50000)));
        members.queueAdmission(ids[0]);
        assertEq(members.nextAdmission(), ids[0]);
    }

    function testADeferredWithdrawerCannotReuseItsOldQueuePriorityAfterRequalification() public {
        uint256[] memory ids = _applicants(2);
        address first = address(uint160(0x50000));
        bytes memory query = abi.encodeCall(IGovernanceExposureJournal.snapshot, (first));
        vm.mockCall(address(journal), query, abi.encode(uint256(0), false, uint64(0), uint64(0)));
        assertEq(members.processAdmissions(1), 0);
        uint256 original = members.admissionPriority(ids[0]);
        vm.clearMockedCalls();
        source.withdraw(first, 500e8); source.invest(first, 500e8); _advance(15 minutes); members.observe(first);
        _advance(7 days); members.observe(first);
        _advance(7 days); members.observe(first);
        members.queueAdmission(ids[0]);
        assertGt(members.admissionPriority(ids[0]), original);
        assertEq(members.nextAdmission(), ids[1]);
        members.observe(address(uint160(0x50001)));
        assertGt(members.openAdmission(ids[1]), 0);
    }

    function testAdmissionsHaveNoPeriodicQuotaAndDirectCallsObeyFifo() public {
        uint256[] memory ids=_applicants(100);
        vm.expectRevert();members.openAdmission(ids[99]);
        for(uint256 i;i<100;++i)assertGt(members.openAdmission(ids[i]),0);
        assertEq(members.admissionQueueLength(),0);assertEq(gov.proposalCount(),0);
        vm.expectRevert();members.openAdmission(ids[99]);
        vm.expectRevert();members.processAdmissions(33);
    }
}

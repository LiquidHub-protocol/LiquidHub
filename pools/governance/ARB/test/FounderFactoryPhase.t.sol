// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {CatalogueFixture} from "./Catalogue.t.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceBallotLib} from "../src/GovernanceBallotLib.sol";
import {GovernanceAdmissionRegistry} from "../src/GovernanceAdmissionRegistry.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";

contract FounderFactoryPhaseTest is CatalogueFixture {
    function _ensureBindingPopulation() internal override {}

    function _request(uint256 nonce) internal view returns (T.InstanceRequest memory r) {
        r = T.InstanceRequest(
            bytes32(nonce), bytes32("model"), bytes32("configuration"), bytes32("economics"),
            bytes32("installation"), bytes32("evidence"), block.chainid, 100, bytes32(0)
        );
    }

    function _mockPrerequisite(bytes32 candidate) internal {
        bytes memory payload = abi.encode(candidate);
        vm.mockCall(address(catalogue), abi.encodeWithSelector(catalogue.validateAction.selector,
            T.Action.AdmitAssetConfiguration, payload), abi.encode());
        GovernanceAdmissionRegistry admissions = catalogue.admissionRegistry();
        uint256 nonce=uint256(candidate)>=1000?uint256(candidate)-1000:uint256(candidate);
        vm.mockCall(address(admissions.treasuryInstallationGuard()),abi.encodeWithSelector(
            admissions.treasuryInstallationGuard().assertPoolPrerequisite.selector,address(catalogue),
            T.Action.AdmitAssetConfiguration,payload,_request(nonce)),abi.encode());
        vm.mockCall(address(admissions), abi.encodeWithSelector(admissions.candidateChain.selector,
            T.Action.AdmitAssetConfiguration, payload), abi.encode(block.chainid));
        vm.mockCall(address(catalogue), abi.encodeWithSelector(catalogue.applyGovernanceAction.selector,
            T.Action.AdmitAssetConfiguration), abi.encode());
    }

    function _propose(uint256 nonce) internal returns (uint256 id) {
        bytes32 candidate = bytes32(nonce + 1000);
        _mockPrerequisite(candidate);
        vm.prank(founderVoter);
        id = gov.proposeFactoryPrerequisite(
            T.Action.AdmitAssetConfiguration, abi.encode(candidate), bytes32(nonce), _request(nonce)
        );
    }

    function _grow(uint256 count) internal { _growFrom(0, count); }
    function _growFrom(uint256 start, uint256 count) internal {
        for (uint256 i = start; i < start + count; ++i) {
            address wallet = _fixtureWallet(i);
            members.observe(wallet);
            vm.prank(address(gov));
            uint256 seat = members.admit(wallet);
            vm.prank(address(members));
            gov.onMembershipAdmitted(seat);
        }
    }

    function _open(uint256 id) internal {
        _advance(48 hours);
        assertEq(gov.openNextTechnical(), id);
        for (uint256 i; gov.proposal(id).start == 0 && i < 4; ++i) gov.processElectorate(id, 32);
        assertGt(gov.proposal(id).start, 0);
    }

    function testFounderFactoryAtThreeSeatsHasOneVoteAndNoExternalAttendanceDebt() public {
        assertEq(members.seatCount(), 3);
        uint256 id = _propose(1);
        assertTrue(gov.proposal(id).founderFactory);
        assertEq(gov.proposal(id).supportCount, 0);
        vm.prank(alice); vm.expectRevert(); gov.support(id);
        assertEq(gov.proposal(id).founderFactoryInstance, bytes32(uint256(1)));
        assertEq(gov.founderFactoryIntentByInstance(bytes32(uint256(1))), bytes32(0));
        _open(id);
        vm.prank(founderVoter); vm.expectRevert(); gov.supportChallenge(id, bytes32("review"));
        vm.prank(alice); vm.expectRevert(); gov.supportChallenge(id, bytes32("review"));
        vm.prank(founderVoter); vm.expectRevert(); gov.castChallengeVote(id, true);
        vm.expectRevert(); gov.resolveChallenge(id);
        assertEq(gov.challenge(id).result, 0);
        gov.assertDecisionValid(id);
        assertEq(gov.proposal(id).electorate, 1);
        assertEq(gov.proposal(id).quorum, 1);
        vm.prank(alice); vm.expectRevert(); gov.castVote(id, 1);
        vm.prank(founder); vm.expectRevert(); gov.castVote(id, 1); // Safe is not the voting wallet.
        vm.prank(founderVoter); gov.castVote(id, 1);
        vm.warp(gov.proposal(id).end); vm.roll(block.number + 1);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
        _advance(48 hours);
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
        assertEq(gov.founderFactoryIntentByInstance(bytes32(uint256(1))), gov.proposal(id).founderFactoryIntent);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(bob)), 0);
        assertEq(gov.nextTechnicalOpening(1), 0);
        T.InstanceRequest memory different = _request(1);
        different.installationHash = bytes32("different installation");
        vm.mockCall(address(catalogue),abi.encodeWithSelector(catalogue.validateAction.selector,
            T.Action.AuthorizeInstance,abi.encode(different)),abi.encode());
        vm.prank(founderVoter); vm.expectRevert();
        gov.propose(T.Action.AuthorizeInstance, abi.encode(different),bytes32("different dossier"));
        assertGt(_propose(2), id); // No 30-day cooldown and no pool count ceiling.
    }

    function testFounderMandateReturnsAfterConfirmedDepartureAtHundred() public {
        _grow(96);
        assertEq(members.seatCount(), 99);
        uint256 id = _propose(3);
        assertTrue(gov.founderFactoryPhaseActive());
        _growFrom(96, 1);
        assertEq(members.seatCount(), 100);
        assertTrue(gov.founderFactoryPhaseClosed());
        assertFalse(gov.founderFactoryPhaseActive());
        gov.openNextTechnical();
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Cancelled));
        vm.prank(founderVoter); vm.expectRevert();
        gov.proposeFactoryPrerequisite(
            T.Action.AdmitAssetConfiguration, abi.encode(bytes32(uint256(4))), bytes32(uint256(4)), _request(4)
        );
        vm.prank(_fixtureWallet(96)); members.resign();
        assertEq(gov.liveMandates(), 99);
        assertTrue(gov.founderFactoryPhaseActive());
        assertGt(_propose(4), id);
    }

    function testThresholdPrerequisiteReconcilesExpiredMandateWithoutKeeper() public {
        _grow(97);
        address wallet = _fixtureWallet(0);
        fixtureSource.withdraw(wallet, 600e8);
        _advance(7 days - 1);
        (address[] memory due, uint256 count,) = members.pendingExclusions(0);
        assertEq(count, 99);
        assertEq(due.length, 0);
        _advance(1);
        (due,,) = members.pendingExclusions(0);
        assertEq(due.length, 1);
        assertEq(due[0], wallet);
        assertEq(gov.liveMandates(), 100);
        assertEq(gov.activeMemberCount(), 99);
        uint256 id = _propose(710);
        assertEq(gov.liveMandates(), 99);
        assertTrue(gov.proposal(id).founderFactory);
        (due, count,) = members.pendingExclusions(0);
        assertEq(due.length, 0);
        assertEq(count, 98);
        _open(id);
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        _finalize(id);
        _advance(48 hours);
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
    }

    function testThresholdAuthorizedInstanceReconcilesFifthMissAndKeepsSafeChecks() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("reconcile");
        T.InstanceRequest memory request = _request(instance, MODEL, 500);
        bytes memory configuration = abi.encode(instance, MODEL, uint24(500), bytes32("calibration"), bytes32("economics"));
        request.configurationHash = keccak256(configuration);
        catalogue.publishConfiguration(configuration);
        _approveExternalAddresses(founder, instance, MODEL, request.configurationHash);
        _grow(97);
        uint256 seat = members.memberSeat(_fixtureWallet(96));
        vm.mockCall(address(gov), abi.encodeCall(gov.missedVotesForSeat, (seat)), abi.encode(uint256(5)));
        vm.mockCall(address(gov), abi.encodeCall(gov.fifthMissedAt, (seat)), abi.encode(uint64(block.timestamp)));
        (address[] memory due,,) = members.pendingExclusions(96);
        assertEq(due.length, 1);
        assertEq(due[0], _fixtureWallet(96));
        vm.prank(founder);
        vm.expectRevert();
        gov.propose(T.Action.AuthorizeInstance, abi.encode(request), bytes32("denied"));
        assertEq(gov.liveMandates(), 100);
        vm.prank(founderVoter);
        uint256 id = gov.propose(T.Action.AuthorizeInstance, abi.encode(request), bytes32("company"));
        assertTrue(gov.proposal(id).founderFactory);
        assertEq(gov.liveMandates(), 99);
        assertFalse(gov.isEligibleMember(_fixtureWallet(96)));
    }

    function testThresholdUnknownReadingCannotTriggerFounderMode() public {
        _grow(97);
        address wallet = _fixtureWallet(96);
        vm.mockCallRevert(address(journal), abi.encodeCall(journal.snapshot, (wallet)), bytes("unavailable"));
        (address[] memory due,,) = members.pendingExclusions(96);
        assertEq(due.length, 0);
        uint256 id = _propose(711);
        assertFalse(gov.proposal(id).founderFactory);
        assertEq(gov.liveMandates(), 100);
    }

    function testThresholdUrgentPagesSeparateSixHourRefreshFromExpiredSeats() public {
        _grow(97);
        (address[] memory due, uint256 count, address[] memory refreshDue) = members.pendingExclusions(96);
        assertEq(count, 99);
        assertEq(due.length + refreshDue.length, 0, "fresh seats");
        fixtureSource.withdraw(_fixtureWallet(96), 600e8);
        _advance(6 hours);
        (due,, refreshDue) = members.pendingExclusions(96);
        assertEq(due.length, 0, "grace still running");
        assertEq(refreshDue.length, 3);
        _advance(7 days - 6 hours);
        (due,, refreshDue) = members.pendingExclusions(96);
        assertEq(due.length, 1);
        assertEq(refreshDue.length, 2);
        assertEq(gov.observeBatch(due), 1, "first keeper excludes");
        assertEq(gov.observeBatch(due), 0, "stale keeper batch");
        assertEq(gov.liveMandates(), 99);
        vm.prank(_fixtureWallet(0));
        members.resign();
        (due, count, refreshDue) = members.pendingExclusions(96);
        assertEq(count, 97);
        assertEq(due.length, 0, "compact live page");
        assertEq(refreshDue.length, 1);
    }

    function testThresholdNonFactoryDoesNotReconcileOrAcquirePrivilege() public {
        _grow(97);
        fixtureSource.withdraw(_fixtureWallet(0), 600e8);
        _advance(7 days);
        bytes memory development = _fundedPayload(901);
        vm.prank(founderVoter);
        uint256 id = gov.propose(T.Action.Development, development, bytes32("funded"));
        assertFalse(gov.proposal(id).founderFactory);
        assertEq(gov.liveMandates(), 100);
        (address[] memory due,,) = members.pendingExclusions(0);
        assertEq(gov.observeBatch(due), 1);
        assertTrue(gov.founderFactoryPhaseActive());
        assertFalse(gov.proposal(id).founderFactory);
    }

    function testFounderBallotCannotReviveEvenWhenNoKeeperObservedTheCrossing() public {
        _grow(96);
        uint256 stale = _propose(83);
        _growFrom(96, 1);
        vm.prank(_fixtureWallet(96)); members.resign();
        assertTrue(gov.founderFactoryPhaseActive());
        vm.expectRevert(); gov.assertDecisionValid(stale);
        gov.openNextTechnical();
        assertEq(uint8(gov.proposal(stale).result), uint8(TechnicalGovernance.Result.Cancelled));
        assertGt(_propose(83), stale);
    }

    function testCollectivePrerequisiteDraftLeavesFounderDossierAvailable() public {
        bytes32 candidate = bytes32(uint256(1081));
        bytes memory payload = abi.encode(candidate);
        T.InstanceRequest memory request = _request(81);
        _mockPrerequisite(candidate);

        vm.prank(alice);
        uint256 collective = gov.proposeFactoryPrerequisite(
            T.Action.AdmitAssetConfiguration, payload, bytes32("collective"), request
        );
        vm.prank(bob);
        vm.expectRevert(GovernanceBallotLib.InvalidProposal.selector);
        gov.proposeFactoryPrerequisite(T.Action.AdmitAssetConfiguration, payload, bytes32("duplicate"), request);

        uint256 founding = _propose(81);
        assertNotEq(gov.proposal(founding).root, gov.proposal(collective).root);
        assertEq(gov.proposal(founding).founderFactoryIntent, gov.proposal(collective).founderFactoryIntent);
        assertEq(gov.founderFactoryIntentByInstance(request.instanceId), bytes32(0));
        _advance(48 hours);
        assertEq(gov.openNextTechnical(), collective);
        assertEq(gov.proposal(collective).start, 0);
        assertEq(gov.openNextTechnical(), founding);
        assertEq(gov.proposal(founding).quorum, 1);
        vm.prank(founderVoter);
        gov.castVote(founding, 1);
        _finalize(founding);
        _advance(48 hours);
        gov.execute(founding);
        assertEq(gov.founderFactoryIntentByInstance(request.instanceId), keccak256(abi.encode(request)));
        gov.processElectorate(collective, 32);
        assertEq(uint8(gov.proposal(collective).result), uint8(TechnicalGovernance.Result.Cancelled));
    }

    function testFounderAuthorizationDraftLeavesCollectiveDossierAvailableAtHandover() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("handover");
        T.InstanceRequest memory memberPool = _request(instance, MODEL, 500);
        T.InstanceRequest memory companyPool = _request(instance, MODEL, 500);
        bytes memory companyConfiguration = abi.encode(instance, MODEL, uint24(500), bytes32("calibration"), bytes32("economics"));
        companyPool.configurationHash = keccak256(companyConfiguration);
        catalogue.publishConfiguration(companyConfiguration);
        catalogue.publishConfiguration(_unitConfiguration(instance, MODEL, 500));
        _approveExternalAddresses(founder, instance, MODEL, companyPool.configurationHash);
        _approveExternalAddresses(founder, instance, MODEL, memberPool.configurationHash);
        assertEq(addressReview.identityOf(companyPool), addressReview.identityOf(memberPool));

        vm.prank(founderVoter);
        uint256 founding = gov.propose(T.Action.AuthorizeInstance, abi.encode(companyPool), bytes32("founding"));
        vm.prank(alice);
        uint256 collective = gov.propose(T.Action.AuthorizeInstance, abi.encode(memberPool), bytes32("collective"));
        assertNotEq(gov.proposal(founding).root, gov.proposal(collective).root);
        assertFalse(gov.proposal(collective).founderFactory);
        _grow(97);
        _advance(48 hours);
        assertEq(gov.openNextTechnical(), 0);
        assertEq(uint8(gov.proposal(founding).result), uint8(TechnicalGovernance.Result.Cancelled));
        assertEq(_openReady(), collective);
        assertEq(gov.proposal(collective).electorate, 99);
        assertEq(gov.proposal(collective).quorum, 60);
        assertEq(gov.proposal(collective).recusedSeat, gov.memberSeat(alice));
        vm.expectRevert(TechnicalGovernance.NotEligible.selector);
        vm.prank(alice); gov.castVote(collective, 1);
    }

    function testCutoffAfterAdoptionPreventsExecutionAndOtherBindingVotesRemainCollective() public {
        uint256 id = _propose(5);
        _open(id);
        vm.prank(founderVoter); gov.castVote(id, 1);
        vm.warp(gov.proposal(id).end); vm.roll(block.number + 1); gov.finalize(id);
        _grow(97);
        _advance(48 hours);
        vm.expectRevert(); gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Invalidated));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        bytes memory development = _fundedPayload(809);
        vm.prank(founderVoter);
        uint256 ordinary = gov.propose(T.Action.Development, development, bytes32("ordinary"));
        assertFalse(gov.proposal(ordinary).founderFactory);
        assertEq(gov.proposal(ordinary).supportCount, 1);
    }

    function testHundredthSeatDuringFounderBallotCannotAdoptIt() public {
        uint256 id = _propose(55);
        _open(id);
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        _grow(97);
        vm.warp(gov.proposal(id).end);
        vm.roll(block.number + 1);
        gov.finalize(id);
        assertTrue(gov.proposal(id).result != TechnicalGovernance.Result.Adopted);
        vm.expectRevert();
        gov.execute(id);
    }

    function testPrerequisiteCannotTargetAnotherChainOrChangeExactPoolIntent() public {
        bytes32 candidate = bytes32(uint256(700));
        _mockPrerequisite(candidate);
        T.InstanceRequest memory wrong = _request(6);
        wrong.chainId = block.chainid + 1;
        vm.prank(founderVoter); vm.expectRevert();
        gov.proposeFactoryPrerequisite(T.Action.AdmitAssetConfiguration, abi.encode(candidate), bytes32("wrong"), wrong);
        uint256 id = _propose(6);
        vm.prank(founderVoter); gov.withdrawProposal(id);
        T.InstanceRequest memory revised = _request(6);
        revised.configurationHash = bytes32("changed");
        vm.prank(founderVoter); vm.expectRevert();
        gov.proposeFactoryPrerequisite(T.Action.AdmitAssetConfiguration, abi.encode(candidate), bytes32("changed"), revised);
    }

    function testFounderAbstentionCannotRestartAsCollectiveTie() public {
        uint256 id = _propose(61);
        _open(id);
        vm.prank(founderVoter);
        gov.castVote(id, 2);
        vm.warp(gov.proposal(id).end);
        vm.roll(block.number + 1);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Rejected));
        vm.expectRevert();
        gov.restartTied(id);
    }

    function testOtherBindingDecisionCannotUseFounderOnlyElectorate() public {
        bytes memory development = _fundedPayload(810);
        vm.prank(founderVoter);
        uint256 id = gov.propose(T.Action.Development, development, bytes32("funded"));
        vm.prank(alice); gov.support(id);
        assertFalse(gov.proposal(id).founderFactory);
        gov.openNextTechnical();
        assertEq(gov.proposal(id).start, 0);
    }

    function testPoolAuthorizationStillNeedsExactSafeAddressReview() public {
        T.InstanceRequest memory request = _request(80);
        bytes memory payload = abi.encode(request);
        vm.mockCall(address(catalogue), abi.encodeWithSelector(catalogue.validateAction.selector,
            T.Action.AuthorizeInstance, payload), abi.encode());
        vm.prank(founderVoter);
        uint256 id = gov.propose(T.Action.AuthorizeInstance, payload, bytes32("pool"));
        assertTrue(gov.proposal(id).founderFactory);
        _advance(48 hours);
        assertEq(gov.openNextTechnical(), 0);
        assertEq(gov.proposal(id).start, 0);
        assertTrue(gov.proposal(id).queued);
    }
}

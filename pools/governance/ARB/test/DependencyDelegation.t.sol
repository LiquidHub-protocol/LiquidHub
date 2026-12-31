// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {CatalogueFixture} from "./Catalogue.t.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {PoolExternalAddressReview as Review} from "../src/PoolExternalAddressReview.sol";
import {ExternalDependencyLib as D} from "../src/ExternalDependencyLib.sol";
import {GovernanceCapitalSnapshots} from "../src/GovernanceCapitalSnapshots.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";

contract DependencyDelegationTest is CatalogueFixture {
    T.Action private constant APPROVE = T.Action.ApproveDossierDependencies;
    function _switch(bool enabled) private {
        vm.prank(founder);
        catalogue.setDependencyVoting(enabled);
    }

    function _dossier() private returns(bytes32 hash,bytes memory payload) {
        _prepareModel(MODEL,T.Profile.EXPOSED);
        hash=catalogue.publishConfiguration(_unitConfiguration("external review",MODEL,500));
        bytes32 digest=addressReview.dossierDependencyDigest(MODEL,hash);
        payload=abi.encode(MODEL,hash,catalogue.dependencyVotingEpoch(),digest);
    }

    function _addressBallot(bytes32 model, bytes32 name, address proposer, bool separate)
        private returns (uint256 id)
    {
        bytes memory raw = _unitConfiguration(name, model, 500);
        bytes32 hash = catalogue.publishConfiguration(raw);
        if (separate) {
            T.AssetDependencies memory assets = abi.decode(validator.dependencyDescriptor(raw, T.Profile.EXPOSED), (T.AssetDependencies));
            assets.token0 = address(10);
            vm.mockCall(address(validator), abi.encodeCall(validator.dependencyDescriptor, (raw, T.Profile.EXPOSED)), abi.encode(abi.encode(assets)));
        }
        bytes memory payload = abi.encode(model, hash, catalogue.dependencyVotingEpoch(), addressReview.dossierDependencyDigest(model,hash));
        if (proposer != alice) {
            GovernanceCapitalSnapshots capital = gov.electorateSnapshots().capitalSnapshots();
            vm.prank(alice); capital.setDependencyBallotConsent(proposer, payload, name, true);
        }
        vm.prank(proposer); id = gov.propose(APPROVE, payload, name);
        if (gov.proposal(id).supportCount == 0) { vm.prank(bob); gov.support(id); }
        vm.prank(founderVoter); gov.support(id);
        assertEq(_openReady(), id);
        assertEq(gov.proposal(id).recusedSeat, gov.memberSeat(alice));
        vm.prank(alice); vm.expectRevert(TechnicalGovernance.NotEligible.selector); gov.castVote(id, 1);
        _yes(id);
        _fixtureVotes(id);
        assertEq(gov.proposal(id).yes, 99);
        assertEq(gov.electorateSnapshots().capitalSnapshots().weight(gov.proposalSnapshots(id),gov.memberSeat(alice)),0);
    }

    function _openAddressReview(uint256 id) private {
        vm.prank(bob); gov.supportChallenge(id, "addresses");
        vm.prank(founderVoter); gov.supportChallenge(id, "addresses");
    }

    function testSharedDependencyReviewAcrossModelsBlocksEarlierExecutionAndFreesOnResolution() public {
        _switch(true);
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareModel("alternative", T.Profile.EXPOSED);
        uint256 first = _addressBallot(MODEL,"one",alice,false);
        uint256 contested = _addressBallot("alternative","two",bob,false);
        uint256 separate = _addressBallot(MODEL,"three",_fixtureWallet(1),true);
        vm.warp(gov.proposal(separate).end); vm.roll(vm.getBlockNumber()+1);
        gov.finalize(first); gov.finalize(contested); gov.finalize(separate);
        _openAddressReview(contested);
        _advance(48 hours);
        vm.expectRevert(GovernanceCapitalSnapshots.RelatedBallotUnderReview.selector);
        gov.execute(first);
        gov.execute(separate);
        _advance(1 days);
        gov.resolveChallenge(contested);
        gov.execute(first);
        assertTrue(addressReview.approvedDependencies(D.dependencyKey(block.chainid,0,address(11),address(0),0)));
    }

    function testSharedDependencyReviewCancellationKeepsSecondLockUntilItsResolution() public {
        _switch(true);
        _prepareModel(MODEL,T.Profile.EXPOSED);
        _prepareModel("alternative",T.Profile.EXPOSED);
        uint256 first = _addressBallot(MODEL,"older",alice,false);
        uint256 second = _addressBallot("alternative","newer",bob,false);
        uint256 next = _addressBallot(MODEL,"waiting",_fixtureWallet(1),false);
        vm.warp(gov.proposal(next).end); vm.roll(vm.getBlockNumber()+1);
        gov.finalize(first); gov.finalize(second); gov.finalize(next);
        _openAddressReview(first);
        _openAddressReview(second);
        for (uint256 i; i < 97; ++i) {
            vm.prank(_fixtureWallet(i)); gov.castChallengeVote(first,true);
        }
        _advance(3 days);
        gov.resolveChallenge(first);
        assertEq(uint8(gov.proposal(first).result),uint8(TechnicalGovernance.Result.Cancelled));
        vm.expectRevert(GovernanceCapitalSnapshots.RelatedBallotUnderReview.selector);
        gov.execute(next);
        gov.resolveChallenge(second);
        gov.execute(next);
        assertEq(gov.electorateSnapshots().openAdoptedReviews(),0);
    }

    function testPendingSharedDependencyReviewReleasesAfterObjectiveInvalidation() public {
        _switch(true);
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareModel("alternative", T.Profile.EXPOSED);
        uint256 contested = _addressBallot(MODEL,"first",alice,false);
        uint256 next = _addressBallot("alternative","next",bob,false);
        _openAddressReview(contested);
        assertFalse(gov.electorateSnapshots().canFinalizeOrder(gov.proposal(contested).order,gov.proposal(next).order));
        // The Safe can disable delegation during a challenge. Cleanup uses the frozen keys.
        _switch(false);
        gov.invalidateProposal(contested);
        assertEq(gov.electorateSnapshots().openAdoptedReviews(),0);
    }

    function testOneHundredAndOneEligibleSeatsStillCannotVoteUntilSafeEnables() public {
        address w=address(0x77777);
        _qualify(w);
        vm.prank(address(gov));uint256 seat=members.admit(w);
        vm.prank(address(members));gov.onMembershipAdmitted(seat);
        assertEq(gov.activeMemberCount(),101);
        (,bytes memory payload)=_dossier();
        vm.prank(alice);vm.expectRevert(PoolCatalogue.InvalidPublication.selector);
        gov.propose(APPROVE,payload,"delegation never enabled");
        assertEq(catalogue.dependencyVotingEpoch(),0);
    }

    function testSafeAloneControlsTheSingleSwitchAtOneHundredEligibleMembers() public {
        assertEq(catalogue.dependencyVotingEpoch(),0);
        vm.prank(founderVoter); vm.expectRevert(PoolCatalogue.Unauthorized.selector);
        catalogue.setDependencyVoting(true);
        vm.prank(address(gov)); vm.expectRevert(PoolCatalogue.Unauthorized.selector);
        catalogue.setDependencyVoting(true);
        _switch(true);assertEq(catalogue.dependencyVotingEpoch(),1);
        vm.prank(_fixtureWallet(96));members.resign();
        assertEq(gov.activeMemberCount(),99);
        vm.mockCallRevert(address(gov.electorateSnapshots().capitalSnapshots()),abi.encodeWithSelector(GovernanceCapitalSnapshots.hasEligibleSeats.selector),bytes("unavailable"));
        _switch(false);assertEq(catalogue.dependencyVotingEpoch(),2);
        vm.clearMockedCalls();
        vm.prank(founder);vm.expectRevert(PoolCatalogue.InvalidState.selector);
        catalogue.setDependencyVoting(true);
    }

    function testConsentBindsDossierPresenterAndEpochAndCanBeRevoked() public {
        _switch(true);
        (,bytes memory payload) = _dossier();
        GovernanceCapitalSnapshots capital = gov.electorateSnapshots().capitalSnapshots();
        bytes32 dossier = "terms";
        bytes memory required = abi.encodeWithSelector(GovernanceCapitalSnapshots.DependencyConsentRequired.selector, alice);
        vm.expectRevert(required); vm.prank(bob); gov.propose(APPROVE,payload,dossier);
        vm.expectRevert(GovernanceCapitalSnapshots.UnauthorizedBallot.selector);
        vm.prank(bob); capital.setDependencyBallotConsent(bob,payload,dossier,true);
        vm.prank(alice); capital.setDependencyBallotConsent(bob,payload,dossier,true);
        vm.expectRevert(required); vm.prank(bob); gov.propose(APPROVE,payload,"changed text");
        vm.expectRevert(required); vm.prank(founderVoter); gov.propose(APPROVE,payload,dossier);
        vm.prank(alice); capital.setDependencyBallotConsent(bob,payload,dossier,false);
        vm.expectRevert(required); vm.prank(bob); gov.propose(APPROVE,payload,dossier);
        vm.prank(alice); capital.setDependencyBallotConsent(bob,payload,dossier,true);
        _switch(false); _switch(true);
        (bytes32 model,bytes32 hash,,bytes32 digest)=abi.decode(payload,(bytes32,bytes32,uint256,bytes32));
        payload=abi.encode(model,hash,catalogue.dependencyVotingEpoch(),digest);
        vm.expectRevert(required); vm.prank(bob); gov.propose(APPROVE,payload,dossier);
        vm.prank(alice); capital.setDependencyBallotConsent(bob,payload,dossier,true);
        uint256 seat=gov.memberSeat(alice);
        vm.prank(bob); uint256 id=gov.propose(APPROVE,payload,dossier);
        assertEq(gov.proposal(id).recusedSeat,seat);
        assertFalse(capital.dependencyBallotConsent(keccak256(abi.encode(alice,bob,keccak256(payload),dossier))));
    }

    function testFounderSeatCannotBeRecusedWithoutItsOwnConsent() public {
        _switch(true);
        _prepareModel(MODEL,T.Profile.EXPOSED);
        bytes memory raw=abi.encode(bytes32("named founder"),MODEL,uint24(500),bytes32("calibration"),
            bytes32("economics"),founderVoter,alice,uint256(1 ether),keccak256("LIQUIDHUB_POOL_AUTHOR_V1"));
        bytes32 hash=catalogue.publishConfiguration(raw);
        bytes memory payload=abi.encode(MODEL,hash,catalogue.dependencyVotingEpoch(),addressReview.dossierDependencyDigest(MODEL,hash));
        vm.expectRevert(abi.encodeWithSelector(GovernanceCapitalSnapshots.DependencyConsentRequired.selector,founderVoter));
        vm.prank(bob); gov.propose(APPROVE,payload,"terms");
        assertEq(gov.memberSeat(founderVoter),1);
    }

    function testTiedAddressBallotRetainsConsentedSeatOnPublicContinuation() public {
        _switch(true);
        (,bytes memory payload) = _dossier();
        GovernanceCapitalSnapshots capital = gov.electorateSnapshots().capitalSnapshots();
        vm.prank(alice); capital.setDependencyBallotConsent(bob,payload,"terms",true);
        vm.prank(bob); uint256 id = gov.propose(APPROVE,payload,"terms");
        vm.prank(founderVoter); gov.support(id);
        assertEq(_openReady(), id);
        for (uint256 i; i<60; ++i) {
            vm.prank(_fixtureWallet(i)); gov.castVote(id, i<30 ? 1 : 2);
        }
        _finalize(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Tie));
        vm.prank(address(0xbad00)); uint256 next = gov.restartTied(id);
        assertEq(gov.proposal(next).recusedSeat,gov.memberSeat(alice));
        assertEq(gov.proposalAuthor(next),bob);
        assertEq(gov.proposal(next).dossierHash,gov.proposal(id).dossierHash);
    }

    function testConsentAfterRotationRequiresTheCurrentSeatWalletAsWell() public {
        _switch(true);
        (,bytes memory payload) = _dossier();
        GovernanceCapitalSnapshots capital = gov.electorateSnapshots().capitalSnapshots();
        uint256 seat = gov.memberSeat(alice);
        _qualify(carol);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(alice); gov.rotateWallet(carol);
        vm.prank(alice); capital.setDependencyBallotConsent(bob,payload,"terms",true);
        vm.expectRevert(abi.encodeWithSelector(GovernanceCapitalSnapshots.DependencyConsentRequired.selector,carol));
        vm.prank(bob); gov.propose(APPROVE,payload,"terms");
        vm.prank(carol); capital.setDependencyBallotConsent(bob,payload,"terms",true);
        vm.prank(bob); uint256 id = gov.propose(APPROVE,payload,"terms");
        assertEq(gov.proposal(id).recusedSeat,seat);
    }

    function testSparseActivationChecksExactlyOneHundredDistinctEligibleSeats() public {
        address extra = address(0x77777);
        _qualify(extra);
        vm.prank(address(gov)); uint256 last = members.admit(extra);
        vm.prank(address(members)); gov.onMembershipAdmitted(last);
        uint256 departed = gov.memberSeat(bob);
        vm.prank(bob); members.resign();
        assertEq(gov.activeMemberCount(),100);
        assertTrue(members.hasBindingElectorate());
        vm.expectRevert(PoolCatalogue.InvalidState.selector); vm.prank(founder); catalogue.setDependencyVoting(true);
        uint256[100] memory ids;
        uint256 count;
        for (uint256 i=1; i<=last; ++i) if (i!=departed) ids[count++]=i;
        assertEq(count,100);
        uint256 previous=ids[99];
        ids[99]=ids[98];
        vm.expectRevert(PoolCatalogue.InvalidState.selector); vm.prank(founder); catalogue.enableDependencyVotingWithSeats(ids);
        ids[99]=last+1;
        vm.expectRevert(PoolCatalogue.InvalidState.selector); vm.prank(founder); catalogue.enableDependencyVotingWithSeats(ids);
        ids[99]=previous;
        vm.expectRevert(PoolCatalogue.Unauthorized.selector); vm.prank(founderVoter); catalogue.enableDependencyVotingWithSeats(ids);
        vm.prank(founder); catalogue.enableDependencyVotingWithSeats(ids);
        assertEq(catalogue.dependencyVotingEpoch(),1);
        vm.prank(extra); members.resign();
        _switch(false);
        vm.expectRevert(PoolCatalogue.InvalidState.selector); vm.prank(founder); catalogue.enableDependencyVotingWithSeats(ids);
        assertEq(catalogue.dependencyVotingEpoch(),2);
    }

    function testDecisionDeadlineDependenciesExpireAfterFourteenDays() public {
        _switch(true);
        (,bytes memory payload) = _dossier();
        uint256 id = _technical(APPROVE, payload);
        _yes(id);
        _finalize(id);
        uint64 cutoff = gov.proposal(id).eta + 14 days;
        assertEq(gov.decisionDeadline(id), cutoff);
        vm.warp(cutoff);
        vm.expectRevert();
        gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Expired));
    }

    function testCollectiveBallotRecordsExactReusableAddressesAndLeavesPoolUnauthorized() public {
        _switch(true);
        (bytes32 hash,bytes memory payload)=_dossier();
        uint256 id=_technical(APPROVE,payload);
        TechnicalGovernance.Proposal memory p=gov.proposal(id);
        assertFalse(p.founderFactory);assertEq(p.quorum,60);assertEq(p.end-p.start,7 days);
        _yes(id);_finalize(id);
        vm.expectRevert();gov.execute(id);
        _advance(48 hours);gov.execute(id);
        addressReview.assertApproved("future instance",MODEL,hash);
        assertEq(catalogue.instanceCount(),0);
        _switch(false);addressReview.assertApproved("another pool",MODEL,hash);
        vm.expectRevert(Review.InvalidDecision.selector);addressReview.dossierDependencyDigest(MODEL,hash);
    }

    function testOneActivationCoversAnotherChainAndDifferentDependencyRoles() public {
        _switch(true);
        (,bytes memory local)=_dossier();
        _decision(APPROVE,local);

        bytes32 remoteId="BASE_DN";
        T.ModelPublication memory m=_publication(remoteId,T.Profile.DN);
        uint256 otherChain=block.chainid==8453 ? 42161 : 8453;
        m.chainId=otherChain;m.technicalFingerprint=catalogue.publicationFingerprint(m);
        vm.prank(founder);catalogue.publishModel(m);
        bytes memory raw=_unitConfiguration("remote pool",remoteId,500);
        bytes32 hash=catalogue.publishConfiguration(raw);
        T.AssetDependencies memory assets=abi.decode(validator.dependencyDescriptor(raw,T.Profile.DN),(T.AssetDependencies));
        assets.chainId=otherChain;
        D.Routing memory routes;routes.augustus=address(901);routes.executor=address(902);
        assets.liquidityRoutes=abi.encode(routes);
        // The fixture models the descriptor read from a received destination validator.
        vm.mockCall(address(validator),abi.encodeWithSelector(validator.dependencyDescriptor.selector,raw,T.Profile.DN),abi.encode(abi.encode(assets)));
        (D.Dependency[] memory deps,bool[] memory approved)=addressReview.dependencies(remoteId,hash);
        uint256 roles;
        for(uint256 i;i<deps.length;++i){assertFalse(approved[i]);roles|=uint256(1)<<deps[i].kind;}
        assertEq(roles & 399,399); // tokens, USD feeds, Aave collateral/debt, swap service and executor
        _decision(APPROVE,abi.encode(remoteId,hash,uint256(1),addressReview.dossierDependencyDigest(remoteId,hash)));
        addressReview.assertApproved("future remote pool",remoteId,hash);
        assertEq(catalogue.dependencyVotingEpoch(),1);
        assertEq(catalogue.instanceCount(),0);
    }

    function testDisablingAndReenablingCannotReviveAnAdoptedVote() public {
        _switch(true);(bytes32 hash,bytes memory payload)=_dossier();
        uint256 id=_technical(APPROVE,payload);_yes(id);_finalize(id);
        _switch(false);_switch(true);_advance(48 hours);
        vm.expectRevert();gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(uint256(gov.proposal(id).result),uint256(TechnicalGovernance.Result.Invalidated));
        vm.expectRevert(Review.DependencyApprovalPending.selector);addressReview.assertApproved("pool",MODEL,hash);
    }

    function testDossierForAnotherModelAndOutOfBoundsFeeCannotRegisterAddresses() public {
        _switch(true);_prepareModel(MODEL,T.Profile.EXPOSED);
        bytes32 other=catalogue.publishConfiguration(_unitConfiguration("pool","different model",500));
        bytes32 excessive=catalogue.publishConfiguration(_unitConfiguration("pool",MODEL,10000));
        bytes32[2] memory hashes=[other,excessive];
        for(uint256 i;i<hashes.length;++i){
            bytes memory payload=abi.encode(MODEL,hashes[i],uint256(1),addressReview.dossierDependencyDigest(MODEL,hashes[i]));
            vm.expectRevert();catalogue.validateAction(APPROVE,payload);
        }
    }

    function testChangedDescriptorSuspendedDependencyAndFounderShortcutRejected() public {
        _switch(true);(bytes32 hash,bytes memory payload)=_dossier();
        catalogue.validateAction(APPROVE,payload);
        validator.setPairOverride(hash,address(999));
        vm.expectRevert(PoolCatalogue.InvalidPublication.selector);catalogue.validateAction(APPROVE,payload);
        validator.setPairOverride(hash,address(0));
        vm.prank(founder);addressReview.approveToken(block.chainid,address(11));
        bytes32 key=D.dependencyKey(block.chainid,0,address(11),address(0),bytes32(0));
        vm.prank(founder);addressReview.setDependencySuspended(key,true,"incident");
        vm.expectRevert(Review.InvalidDecision.selector);catalogue.validateAction(APPROVE,payload);
        vm.prank(address(gov));vm.expectRevert(Review.Unauthorized.selector);
        addressReview.setDependencySuspended(key,false,"recover");
        vm.mockCall(address(gov),abi.encodeWithSelector(gov.liveMandates.selector),abi.encode(uint256(99)));
        vm.prank(founderVoter);vm.expectRevert();gov.propose(APPROVE,payload,"founder shortcut");
        T.InstanceRequest memory r=_request("another",MODEL,500);
        vm.prank(founderVoter);vm.expectRevert();gov.proposeFactoryPrerequisite(APPROVE,payload,"wrong action",r);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceFixture} from "./Governance.t.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceCapitalSnapshots} from "../src/GovernanceCapitalSnapshots.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";

contract DoubleMajorityTest is GovernanceFixture {
    function _ensureBindingPopulation() internal override {}
    function _finalize(uint256 id) internal override {vm.warp(gov.proposal(id).end);vm.roll(block.number+1);gov.finalize(id);}
    function _candidate(uint256 i) internal pure returns(address) { return address(uint160(0x70000 + i)); }
    function _grow(uint256 count) internal {
        uint256[] memory ids = new uint256[](count);
        for(uint256 i; i<count; ++i) {
            address w = _candidate(i); source.invest(w, 500e8); members.observe(w);
            vm.prank(w); ids[i] = members.submitApplication(keccak256(abi.encode("candidate",i)));
        }
        for(uint256 day=0; day<2; ++day) {
            _advance(7 days);
            for(uint256 i; i<count; ++i) members.observe(_candidate(i));
        }
        for(uint256 i; i<count; ++i) { members.queueAdmission(ids[i]); members.processAdmissions(32); }
        members.observe(alice); members.observe(bob);
    }
    function _prepared() internal returns(uint256 id) {
        id = _technical(T.Action.Development, _fundedPayload(500));
        for(uint256 i;gov.proposal(id).start==0&&i<40;++i){if(gov.electorateSnapshots().snapshot(gov.proposalSnapshots(id)).complete)break;gov.processElectorate(id,32);}
    }
    function _capital(uint256 id) internal view returns(GovernanceCapitalSnapshots.Snapshot memory) {
        return gov.electorateSnapshots().capitalSnapshots().snapshot(gov.proposalSnapshots(id));
    }
    function testObjectiveAdmissionNoBallotNoCompanyVetoAndNoSessionLimit() public {
        _grow(100);
        assertEq(gov.activeMemberCount(),103);
        assertEq(gov.proposalCount(),0);
        assertEq(gov.maintenanceProposalCount(),0);
        assertEq(gov.memberSeat(founderVoter),1);
        assertEq(members.admissionQueueLength(),0);
    }
    function testBindingWaitsAt99AndOpensAt100WithoutBlockingConsultations() public {
        _grow(96);
        uint256 id = _prepared(); assertEq(gov.proposal(id).start,0);
        assertEq(gov.technicalOpenedCount(),0);
        vm.prank(founderVoter); uint256 poll = gov.propose(T.Action.Orientation,abi.encode(bytes32("poll")),bytes32("poll")); vm.prank(bob);gov.support(poll);gov.openNextTechnical();for(uint256 i;i<4&&gov.proposal(poll).start==0;++i)gov.processElectorate(poll,32); assertGt(gov.proposal(poll).start,0);
        address w = _candidate(96); source.invest(w,500e8); members.observe(w);
        vm.prank(w); uint256 application = members.submitApplication(bytes32("hundred"));
        _advance(7 days); members.observe(w); _advance(7 days); members.observe(w);
        members.queueAdmission(application); members.processAdmissions(32);
        for(uint256 i;i<97;++i) members.observe(_candidate(i));
        members.observe(alice); members.observe(bob);
        for(uint256 i;i<5&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);
        assertGt(gov.proposal(id).start,0); assertEq(gov.proposal(id).electorate,100);
        assertEq(gov.proposal(id).end - gov.proposal(id).start,7 days);
    }
    function _developmentWithTwoLargeOpponents(uint256 supporters) private returns (uint256 id) {
        source.invest(alice,100_000e8); source.invest(bob,100_000e8);
        _grow(97);
        for (uint256 i; i < 2; ++i) {
            _advance(7 days); members.observe(alice); members.observe(bob);
        }
        members.observe(bob); for(uint256 i;i<97;++i)members.observe(_candidate(i));
        id=_prepared();
        for(uint256 i;i<38;++i){vm.prank(_candidate(i));gov.castVote(id,i<supporters ? 1 : 2);}
        vm.prank(alice);gov.castVote(id,2);
        vm.prank(bob);gov.castVote(id,2);
        assertEq(gov.proposal(id).quorum,40);
        assertEq(gov.proposal(id).yes,supporters);
        assertEq(gov.proposal(id).no,40-supporters);
        assertEq(_capital(id).total,58_500e8);
    }
    function testTwoLargeOpponentsCannotOutweighThirtyEightSmallSupporters() public {
        uint256 id=_developmentWithTwoLargeOpponents(38);
        assertEq(_capital(id).yes,19_000e8);
        assertEq(_capital(id).no,10_000e8);
        _finalize(id);assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Adopted));
    }
    function testSeatMajorityWithoutCapitalMajorityIsRejected() public {
        // 28 seats support, but the two capped opponents and ten smaller
        // opponents hold a majority of the expressed capital.
        uint256 id=_developmentWithTwoLargeOpponents(28);
        assertEq(_capital(id).yes,14_000e8);
        assertEq(_capital(id).no,15_000e8);
        _finalize(id);assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Rejected));
    }
    function testCapitalMajorityAloneCannotMeetSeatQuorumAndFounderHasZeroCapital() public {
        _grow(97); uint256 id=_prepared();
        vm.prank(alice);gov.castVote(id,1);
        vm.prank(founderVoter);gov.castVote(id,1);
        assertEq(gov.electorateSnapshots().capitalSnapshots().weight(gov.proposalSnapshots(id),1),0);
        _finalize(id);assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.NoQuorum));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(bob)),0);
    }
    function testBothMajoritiesCanExecuteWithoutFounderAndRemainFrozenAfterWithdrawal() public {
        _grow(97);uint256 id=_prepared();uint256 total=_capital(id).total;
        for(uint256 i;i<60;++i){vm.prank(_candidate(i));gov.castVote(id,1);}
        source.withdraw(_candidate(0),500e8);members.observe(_candidate(0));
        assertEq(_capital(id).total,total);
        _finalize(id);assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Adopted));
        _advance(48 hours);gov.execute(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Executed));
        assertEq(gov.memberSeat(founderVoter),1);
    }
    function testStaleCapitalCannotOpenAndPublicRefreshResumes() public {
        _grow(97);_advance(31 minutes);
        uint256 id=_prepared();assertEq(gov.proposal(id).start,0);
        for(uint256 i;i<97;++i)members.observe(_candidate(i));members.observe(alice);members.observe(bob);
        for(uint256 i;i<5&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);assertGt(gov.proposal(id).start,0);
    }
    function testCapitalIncreaseCannotInheritAgeAndWithdrawalReducesImmediately() public {
        uint256 old=600e8;source.invest(alice,400e8);_advance(15 minutes);members.observe(alice);
        (uint256 m,,,) = journal.votingCapital(alice);assertEq(m,old);
        _advance(7 days);members.observe(alice);(m,,,) = journal.votingCapital(alice);assertEq(m,old);
        _advance(7 days);members.observe(alice);(m,,,) = journal.votingCapital(alice);assertEq(m,1000e8);
        uint64 cutoff=journal.votingRevision();uint64 timestamp=uint64(block.timestamp);
        source.withdraw(alice,700e8);
        (uint256 historical,bool valid)=journal.votingCapitalAt(alice,cutoff,timestamp);
        assertTrue(valid);assertEq(historical,1000e8);
        (m,,,) = journal.votingCapital(alice);assertEq(m,300e8);
        source.invest(bob,700e8);members.observe(bob);(m,,,) = journal.votingCapital(bob);assertEq(m,600e8);
    }
    function testAdmissionReservedEnumAndBootstrapPathCannotBeUsedAfterSealing() public {
        vm.prank(alice);vm.expectRevert();gov.propose(T.Action.Admission,abi.encode(carol,1),bytes32("no"));
        vm.expectRevert();gov.openAdmissionBallot(carol,1,bytes32("no"),0,1);
        vm.prank(alice);vm.expectRevert();gov.claimBootstrapSeat();
    }
    function testPublicPreparationCannotInitializeUnendorsedOrUnknownProposal() public {
        _grow(97);bytes memory payload=_fundedPayload(500);
        vm.prank(alice);uint256 id=gov.propose(T.Action.Development,payload,bytes32("needs support"));
        assertEq(gov.proposal(id).supportCount,1);
        vm.expectRevert();gov.processElectorate(id,32);
        vm.expectRevert();gov.processElectorate(0,32);
        vm.expectRevert();gov.processElectorate(id+1,64);
        assertEq(gov.proposalSnapshots(id),0);assertEq(gov.readyCount(),0);
        vm.prank(bob);gov.support(id);gov.openNextTechnical();
        for(uint256 i;i<4&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);
        assertGt(gov.proposal(id).start,0);assertEq(gov.proposal(id).electorate,100);
    }
    function testPublicPreparationRequiresQueuedOpeningAndLeavesNoOpenedQueueEntry() public {
        _grow(97);bytes memory payload=_fundedPayload(501);
        vm.prank(alice);uint256 id=gov.propose(T.Action.Development,payload,bytes32("ready first"));
        vm.prank(bob);gov.support(id);assertEq(gov.readyCount(),1);
        vm.expectRevert();gov.processElectorate(id,32);
        assertEq(gov.readyCount(),1);assertTrue(gov.proposal(id).queued);
        gov.openNextTechnical();
        for(uint256 i;i<4&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);
        assertGt(gov.proposal(id).start,0);assertFalse(gov.proposal(id).queued);assertEq(gov.readyCount(),0);
    }
    function testPublicPreparationCannotBypassAuthorIntervalAndResumesAfterIt() public {
        _grow(97);uint256 previous=_prepared();uint64 first=gov.proposal(previous).start;_finalize(previous);
        for(uint256 i;i<97;++i)members.observe(_candidate(i));members.observe(alice);members.observe(bob);
        bytes memory payload=_fundedPayload(502);
        vm.prank(alice);uint256 id=gov.propose(T.Action.Development,payload,bytes32("cooling author"));
        vm.prank(bob);gov.support(id);assertEq(gov.openNextTechnical(),0);
        vm.expectRevert();gov.processElectorate(id,32);assertEq(gov.proposalSnapshots(id),0);
        vm.warp(uint256(first)+30 days);vm.roll(block.number+1);
        for(uint256 i;i<97;++i)members.observe(_candidate(i));members.observe(alice);members.observe(bob);
        gov.openNextTechnical();for(uint256 i;i<4&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);
        assertGe(gov.proposal(id).start,uint256(first)+30 days);
    }
    function testFounderCannotWriteCapitalWeightsOrVoteOutsideGovernor() public {
        _grow(97);uint256 id=_prepared();uint256 snapshot=gov.proposalSnapshots(id);
        GovernanceCapitalSnapshots capital=gov.electorateSnapshots().capitalSnapshots();
        uint256 total=capital.snapshot(snapshot).total;
        uint256 seat=gov.memberSeat(alice);
        vm.prank(founder);vm.expectRevert();capital.create(snapshot,uint64(block.timestamp));
        vm.prank(founder);vm.expectRevert();capital.record(snapshot,seat,alice);
        vm.prank(founder);vm.expectRevert();capital.finish(snapshot);
        vm.prank(founder);vm.expectRevert();capital.castVote(snapshot,seat,1,false);
        assertEq(capital.snapshot(snapshot).total,total);
        assertEq(capital.snapshot(snapshot).yes,0);
    }
    function testKnownSeatKeepsAttendanceDebtThroughResignationAndReadmission() public {
        _qualify(carol);vm.prank(carol);uint256 app=members.submitApplication(bytes32("first"));
        members.queueAdmission(app);members.processAdmissions(32);
        uint256 seat=gov.memberSeat(carol);
        vm.mockCall(address(gov),abi.encodeCall(gov.missedVotesForSeat,(seat)),abi.encode(uint256(3)));
        vm.prank(carol);members.resign();vm.clearMockedCalls();
        vm.prank(carol);uint256 next=members.submitApplication(bytes32("return"));
        _advance(15 minutes);members.observe(carol);_advance(7 days);members.observe(carol);_advance(7 days);members.observe(carol);
        members.queueAdmission(next);members.processAdmissions(32);
        assertEq(gov.memberSeat(carol),seat);assertEq(gov.missedVotesForSeat(seat),3);
        assertEq(gov.memberSeat(founderVoter),1);assertEq(gov.missedVotesForSeat(1),0);
    }
    function testFiveMissesCannotBeErasedByResigningBeforeMaterializedExclusion() public {
        uint256 seat=gov.memberSeat(alice);
        vm.mockCall(address(gov),abi.encodeCall(gov.missedVotesForSeat,(seat)),abi.encode(uint256(5)));
        vm.prank(alice);members.resign();vm.clearMockedCalls();
        vm.prank(alice);uint256 app=members.submitApplication(bytes32("return"));
        _advance(15 minutes);members.observe(alice);_advance(7 days);members.observe(alice);_advance(7 days);members.observe(alice);
        vm.expectRevert();members.queueAdmission(app);
        _advance(16 days);members.observe(alice);members.queueAdmission(app);members.processAdmissions(32);
        assertTrue(gov.isEligibleMember(alice));assertEq(gov.missedVotesForSeat(seat),0);
    }
    function testProfitsDoNotImmediatelyIncreaseMatureCapitalAndDebtReducesWeight() public {
        source.setNav(2400e8);journal.refresh(alice);
        (uint256 weight,bool valid)=journal.votingCapitalAt(alice,journal.votingRevision(),uint64(block.timestamp));
        assertTrue(valid);assertEq(weight,600e8);
        source.setNav(600e8);journal.refresh(alice);
        (weight,valid)=journal.votingCapitalAt(alice,journal.votingRevision(),uint64(block.timestamp));
        assertTrue(valid);assertEq(weight,300e8);
    }
}

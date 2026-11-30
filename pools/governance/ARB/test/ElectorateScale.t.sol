// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard}from "../src/GovernanceTreasuryInstallationGuard.sol";
import {ObjectiveSafetyMock} from "./ObjectiveSafetyMock.sol";
import {IObjectivePoolSafety} from "../src/interfaces/IObjectivePoolSafety.sol";
import {
    GovernanceTest,
    PositionSourceMock,
    GovernanceRegistryMock,
    LocalVotingMock,
    BountyMock
} from "./Governance.t.sol";
import {Test} from "forge-std/Test.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";
import {GovernanceExposureJournal} from "../src/GovernanceExposureJournal.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {ElectorateSnapshots} from "../src/ElectorateSnapshots.sol";
import {GovernanceTypes as G} from "../src/GovernanceTypes.sol";
import {
    IGovernanceExposureJournal,
    IGovernanceLifecycleRegistry,
    IPoolCatalogue,
    IGovernanceBountyRecipient
} from "../src/interfaces/IGovernanceIntegration.sol";

/// @notice Real membership/snapshot/ballot state machines at 100 and 1000 seats;
/// source valuation and lifecycle are explicit unit fixtures, not fork evidence.
contract ElectorateScaleTest is Test {
    function _population(uint256 n)
        private
        returns (TechnicalGovernance gov, GovernanceMembership members, PositionSourceMock source)
    {
        vm.warp(100 days);
        vm.roll(100);
        GovernanceExposureJournal journal = new GovernanceExposureJournal(address(this));
        PoolCatalogue catalogue = new PoolCatalogue(address(0xF001), address(this),new GovernanceTreasuryInstallationGuard());
        address[] memory nominees = new address[](n - 1);
        for (uint256 i; i < n - 1; ++i) {
            nominees[i] = address(uint160(0x1000 + i));
        }
        members = new GovernanceMembership(address(0xF002), address(0xF001), address(this), IGovernanceExposureJournal(address(journal)));
        gov = new TechnicalGovernance(
            address(0xF001),
            address(this),
            IGovernanceExposureJournal(address(journal)),
            IPoolCatalogue(address(catalogue)),
            members,
            nominees
        );
        members.configureGovernance(address(gov));
        catalogue.configureGovernance(address(gov));
        journal.configureCatalogue(IPoolCatalogue(address(catalogue)));
        GovernanceRegistryMock registry = new GovernanceRegistryMock(address(gov));
        LocalVotingMock voting = new LocalVotingMock();
        BountyMock bounty = new BountyMock();
        gov.configureSafetyVerifier(IObjectivePoolSafety(address(new ObjectiveSafetyMock(address(gov)))));
        gov.configureProtocol(
            IGovernanceLifecycleRegistry(address(registry)),
            address(voting),
            IGovernanceBountyRecipient(address(bounty))
        );
        source = new PositionSourceMock(journal);
        gov.registerBootstrapVault(
            address(source), address(source), address(0), bytes32("UNIT"), 0, bytes32("UNISWAP_V3"), 1
        );
        journal.sealInstallation();
        catalogue.sealInstallation();
        for (uint256 i; i < n - 1; ++i) {
            source.invest(nominees[i], 600e8);
            members.observe(nominees[i]);
        }
        for (uint256 stage; stage < 2; ++stage) {
            vm.warp(vm.getBlockTimestamp() + 7 days);
            vm.roll(block.number + 1);
            for (uint256 i; i < n - 1; ++i) {
                members.observe(nominees[i]);
            }
        }
        for (uint256 i; i < n - 1; ++i) {
            vm.prank(nominees[i]);
            gov.claimBootstrapSeat();
        }
        for (uint256 i; i < (n + 31) / 32; ++i) {
            gov.prepareBootstrapElectorate(32);
        }
        gov.sealInstallation();
    }

    function _ballot(TechnicalGovernance gov,uint256 n,bool sensitive) private returns(uint256 id) {
        bytes memory payload;
        G.Action action;
        if(sensitive){action=G.Action.RetirePool; // canonical bootstrap source is read from the fixture journal
            GovernanceExposureJournal journal=GovernanceExposureJournal(address(gov.exposure()));
            payload=abi.encode(journal.sources(0),uint8(1),bytes32("security evidence"));
        }else{action=G.Action.Development;vm.prank(address(0x1000));bytes32 project=gov.fundDevelopment(bytes32("bounded"),address(this),0,uint64(block.timestamp+14 days),4);gov.acceptDevelopment(project);payload=abi.encode(project,bytes32("bounded"));}
        vm.prank(address(0x1000));id=gov.propose(action,payload,bytes32("scale dossier"));
        vm.prank(address(0x1001));gov.support(id);
        uint256 gasBefore=gasleft();gov.openNextTechnical();assertLt(gasBefore-gasleft(),4_500_000);
        assertEq(gov.proposal(id).start,0);
        vm.prank(address(0x1000));vm.expectRevert();gov.castVote(id,1);
        for(uint256 i;i<(n+31)/32;++i){gasBefore=gasleft();gov.processElectorate(id,32);assertLt(gasBefore-gasleft(),4_500_000);}
        assertEq(gov.proposal(id).electorate,n);
        assertEq(gov.proposal(id).end-gov.proposal(id).start,7 days);
        assertEq(gov.proposal(id).quorum,(n*(sensitive?60:40)+99)/100);
    }
    function _scale(uint256 n) private {
        (TechnicalGovernance gov,GovernanceMembership members,PositionSourceMock source)=_population(n);
        uint256 id=_ballot(gov,n,false);
        for(uint256 i;i<n-1;++i){vm.prank(address(uint160(0x1000+i)));gov.castVote(id,1);}
        vm.prank(address(0xF002));gov.castVote(id,1);
        uint256 snap=gov.proposalSnapshots(id);
        source.withdraw(address(uint160(0x1000+n-2)),600e8);
        vm.warp(gov.proposal(id).end);members.observe(address(uint160(0x1000+n-2)));
        assertEq(gov.electorateSnapshots().snapshot(snap).totalEligible,n);
        uint256 gasBefore=gasleft();gov.finalize(id);assertLt(gasBefore-gasleft(),450_000);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Adopted));
        vm.warp(gov.proposal(id).eta);gov.settleAttendance(id,32);assertEq(gov.closedTechnicalCount(),1);
    }
    function testHundredMembersFixedWindowPublicPages() public {_scale(100);}
    function testKeeperCompletesFreshPagesAfterPreparationExpiresAtSeat96() public {
        (TechnicalGovernance gov,,PositionSourceMock source) = _population(100);
        vm.prank(address(0x1000));
        uint256 id = gov.propose(G.Action.RetirePool, abi.encode(address(source), uint8(1), bytes32("security")), bytes32("review"));
        vm.prank(address(0x1001));
        gov.support(id);
        gov.openNextTechnical();
        ElectorateSnapshots snapshots = gov.electorateSnapshots();
        uint256 old = gov.proposalSnapshots(id);
        gov.processElectorate(id, 32);
        gov.processElectorate(id, 32);
        assertEq(snapshots.snapshot(old).cursor, 96);
        vm.warp(vm.getBlockTimestamp() + 31 minutes);
        gov.processElectorate(id, 32);
        uint256 fresh = gov.proposalSnapshots(id);
        assertNotEq(fresh, old);
        assertEq(snapshots.snapshot(fresh).cursor, 32);
        for (uint256 i; i < 3; ++i) gov.processElectorate(id, 32);
        assertEq(gov.proposalSnapshots(id), fresh);
        assertEq(gov.proposal(id).start, 0, "expired financial quotes must not open a ballot");
        GovernanceExposureJournal journal = GovernanceExposureJournal(address(gov.exposure()));
        for (uint256 i; i < 99; ++i) journal.refresh(address(uint160(0x1000 + i)));
        for (uint256 i; i < 4; ++i) gov.processElectorate(id, 32);
        assertNotEq(gov.proposalSnapshots(id), fresh);
        assertGt(gov.proposal(id).start, 0);
        assertEq(gov.proposal(id).electorate, 100);
        assertEq(gov.proposal(id).quorum, 60);
    }
    function testThousandMembersFixedWindowPublicPages() public {_scale(1000);}
    function _cancel(uint256 n) private {
        (TechnicalGovernance gov,,)=_population(n);uint256 id=_ballot(gov,n,false);
        for(uint256 i;i<n-1;++i){vm.prank(address(uint160(0x1000+i)));gov.castVote(id,1);}
        vm.prank(address(0x1000));gov.supportChallenge(id,bytes32("scope"));vm.prank(address(0x1001));gov.supportChallenge(id,bytes32("scope"));
        for(uint256 i;i<n-1;++i){vm.prank(address(uint160(0x1000+i)));gov.castChallengeVote(id,true);}
        vm.warp(gov.challenge(id).end);gov.resolveChallenge(id);
        for(uint256 i;i<(n+31)/32;++i){uint256 gasBefore=gasleft();gov.settleAttendance(id,32);assertLt(gasBefore-gasleft(),4_500_000);}
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Cancelled));
        for(uint256 i=1;i<=n;++i)assertEq(gov.missedVotesForSeat(i),0);
    }
    function testCancelledHundredMemberBallotUsesBoundedPages() public {_cancel(100);}
    function testCancelledThousandMemberBallotUsesBoundedPages() public {_cancel(1000);}
    function testNoQuorumWithHundredAbstentionsClearsAttendanceInBoundedPages() public {
        (TechnicalGovernance gov,,)=_population(100);uint256 id=_ballot(gov,100,false);
        for(uint256 i;i<99;++i){vm.prank(address(uint160(0x1000+i)));gov.castVote(id,3);}vm.prank(address(0xF002));gov.castVote(id,3);
        vm.warp(gov.proposal(id).end);gov.finalize(id);for(uint256 i;i<4;++i)gov.settleAttendance(id,32);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.NoQuorum));
        for(uint256 i=1;i<=100;++i)assertEq(gov.missedVotesForSeat(i),0);
    }
    function testDirectSnapshotCompletionCannotOpenVoteOrBypassSensitiveQuorum() public {
        (TechnicalGovernance gov,,PositionSourceMock source)=_population(100);
        vm.prank(address(0x1000));uint256 id=gov.propose(G.Action.RetirePool,abi.encode(address(source),uint8(1),bytes32("security")),bytes32("dossier"));
        vm.prank(address(0x1001));gov.support(id);gov.openNextTechnical();
        uint256 snapshot=gov.proposalSnapshots(id);for(uint256 i;i<4;++i)gov.electorateSnapshots().process(snapshot,32);
        assertEq(gov.proposal(id).start,0);vm.prank(address(0x1000));vm.expectRevert();gov.castVote(id,1);
        gov.processElectorate(id,32);
        assertEq(gov.proposalSnapshots(id), snapshot, "a completed public snapshot must be reused");
        for(uint256 i;i<4&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);
        assertEq(gov.proposalSnapshots(id), snapshot);
        assertEq(gov.proposal(id).quorum,60);
        vm.prank(address(0x1000));gov.castVote(id,1);vm.warp(gov.proposal(id).end);gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.NoQuorum));
    }

    function testExpiredFinancialReferenceCannotOpenCompletedSnapshot() public {
        (TechnicalGovernance gov,,PositionSourceMock source)=_population(100);
        address journal=address(gov.exposure());
        address remote=address(0xBEEF);
        vm.mockCall(journal,abi.encodeWithSignature("multichainHub()"),abi.encode(remote));
        vm.mockCall(remote,abi.encodeWithSignature("chainCount()"),abi.encode(uint256(1)));
        vm.mockCall(remote,abi.encodeWithSignature("chainRevision()"),abi.encode(uint64(1)));
        vm.prank(address(0x1000));
        uint256 id=gov.propose(G.Action.RetirePool,abi.encode(address(source),uint8(1),bytes32("security")),bytes32("dossier"));
        vm.prank(address(0x1001));gov.support(id);
        gov.openNextTechnical();
        uint256 snapshot=gov.proposalSnapshots(id);
        uint64 timestamp=gov.electorateSnapshots().snapshot(snapshot).timestamp;
        vm.mockCall(remote,abi.encodeWithSignature("epochFreshUntil(uint64)",timestamp),abi.encode(timestamp+5 minutes));
        for(uint256 i;i<4;++i)gov.electorateSnapshots().process(snapshot,32);
        vm.warp(timestamp+5 minutes+1);
        vm.mockCall(journal,abi.encodeWithSignature("snapshotTime()"),abi.encode(uint64(0)));
        vm.expectRevert();gov.processElectorate(id,32);
        assertEq(gov.proposalSnapshots(id),snapshot);
        assertEq(gov.proposal(id).start,0);
    }

    function testNewerFinancialReferenceDoesNotDiscardFreshElectorate() public {
        (TechnicalGovernance gov,,PositionSourceMock source)=_population(100);
        address journal=address(gov.exposure());
        address remote=address(0xBEEF);
        vm.mockCall(journal,abi.encodeWithSignature("multichainHub()"),abi.encode(remote));
        vm.mockCall(remote,abi.encodeWithSignature("chainCount()"),abi.encode(uint256(1)));
        vm.mockCall(remote,abi.encodeWithSignature("chainRevision()"),abi.encode(uint64(1)));
        vm.prank(address(0x1000));
        uint256 id=gov.propose(G.Action.RetirePool,abi.encode(address(source),uint8(1),bytes32("security")),bytes32("dossier"));
        vm.prank(address(0x1001));gov.support(id);
        gov.openNextTechnical();
        uint256 snapshot=gov.proposalSnapshots(id);
        uint64 timestamp=gov.electorateSnapshots().snapshot(snapshot).timestamp;
        vm.mockCall(remote,abi.encodeWithSignature("epochFreshUntil(uint64)",timestamp),abi.encode(timestamp+1 hours));
        gov.processElectorate(id,32);
        vm.warp(timestamp+900);
        vm.mockCall(journal,abi.encodeWithSignature("snapshotTime()"),abi.encode(timestamp+900));
        gov.processElectorate(id,32);
        assertEq(gov.proposalSnapshots(id),snapshot);
        for(uint256 i;i<4&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);
        assertEq(gov.proposalSnapshots(id),snapshot);
        assertGt(gov.proposal(id).start,0);
    }
}

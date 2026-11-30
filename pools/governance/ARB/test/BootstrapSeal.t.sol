// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {GovernanceFixture} from "./Governance.t.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";
import {GovernanceTimeHistory} from "../src/multichain/GovernanceTimeHistory.sol";

contract BootstrapSealTest is GovernanceFixture {
    function _sealFixtureGovernance() internal override {}

    function testDepartedNomineeMayRequalifyAndReclaimOnlyTheSameSeatBeforeSeal() public {
        uint256 seat = members.memberSeat(alice);
        uint64 epoch = members.membershipEpoch(seat);
        gov.prepareBootstrapElectorate(32);
        vm.prank(alice);
        members.resign();
        vm.expectRevert(TechnicalGovernance.QuorumUnavailable.selector);
        gov.sealInstallation();
        vm.prank(alice);
        vm.expectRevert(GovernanceMembership.NotQualified.selector);
        gov.claimBootstrapSeat();
        _advance(1 days);
        members.observe(alice);
        _advance(7 days);
        members.observe(alice);
        _advance(7 days);
        members.observe(alice);
        vm.prank(alice);
        gov.claimBootstrapSeat();
        assertEq(members.memberSeat(alice), seat);
        assertEq(members.membershipEpoch(seat), epoch + 1);
        assertEq(gov.liveMandates(), 3);
        gov.prepareBootstrapElectorate(32);
        gov.sealInstallation();
        assertTrue(gov.installationSealed());
        vm.prank(alice);
        vm.expectRevert(TechnicalGovernance.Unauthorized.selector);
        gov.claimBootstrapSeat();
    }

    function testOnlyBootstrapMayReplaceAnActualVacancyBeforeSealing() public {
        vm.expectRevert(GovernanceTimeHistory.InvalidBootstrapNomination.selector);
        gov.replaceDepartedBootstrapNominee(alice, carol);
        vm.prank(alice);
        members.resign();
        vm.expectRevert(GovernanceTimeHistory.InvalidBootstrapNomination.selector);
        gov.replaceDepartedBootstrapNominee(bob, carol);
        vm.prank(bob);
        vm.expectRevert(TechnicalGovernance.Unauthorized.selector);
        gov.replaceDepartedBootstrapNominee(alice, carol);
        address[4] memory forbidden = [address(0), founder, founderVoter, bob];
        for (uint256 i; i < forbidden.length; ++i) {
            vm.expectRevert(GovernanceTimeHistory.InvalidBootstrapNomination.selector);
            gov.replaceDepartedBootstrapNominee(alice, forbidden[i]);
        }
        gov.replaceDepartedBootstrapNominee(alice, carol);
        assertFalse(gov.bootstrapNominee(alice));
        assertTrue(gov.bootstrapNominee(carol));
        vm.expectRevert(GovernanceTimeHistory.InvalidBootstrapNomination.selector);
        gov.replaceDepartedBootstrapNominee(alice, _fixtureWallet(0));
        vm.prank(alice);
        vm.expectRevert(TechnicalGovernance.Unauthorized.selector);
        gov.claimBootstrapSeat();
        vm.prank(carol);
        vm.expectRevert(GovernanceMembership.NotQualified.selector);
        gov.claimBootstrapSeat();
        _qualify(carol);
        vm.prank(carol);
        gov.claimBootstrapSeat();
        gov.sealInstallation();
        assertEq(gov.liveMandates(), 3);
        assertTrue(members.isEligibleMember(founderVoter));
        vm.prank(carol);
        members.resign();
        vm.expectRevert(TechnicalGovernance.Unauthorized.selector);
        gov.replaceDepartedBootstrapNominee(carol, _fixtureWallet(0));
    }

    function testAnUnclaimedReplacementTransfersOnlyTheSameVacancy() public {
        vm.prank(alice);
        members.resign();
        gov.replaceDepartedBootstrapNominee(alice, carol);
        address ready = _fixtureWallet(0);
        gov.replaceDepartedBootstrapNominee(carol, ready);
        assertFalse(gov.bootstrapNominee(carol));
        vm.prank(ready);
        gov.claimBootstrapSeat();
        gov.sealInstallation();
        assertEq(gov.liveMandates(), 3);
    }

    function testExpiryBetweenPreparationAndSealBlocksWithoutAnExclusionTransaction() public {
        source.withdraw(alice, 600e8);
        _advance(7 days - 5 minutes);
        assertTrue(members.isEligibleMember(alice));
        gov.prepareBootstrapElectorate(32);
        _advance(5 minutes);
        assertFalse(members.isEligibleMember(alice));
        assertEq(gov.liveMandates(), 3);
        vm.expectRevert(TechnicalGovernance.QuorumUnavailable.selector);
        gov.sealInstallation();
        members.observe(alice);
        gov.replaceDepartedBootstrapNominee(alice, carol);
    }

    function testInvalidFinancialBoundaryCannotSealTheBootstrap() public {
        gov.prepareBootstrapElectorate(32);
        (,,,uint64 timestamp) = gov.electorateSnapshots().status(gov.bootstrapElectorate());
        vm.mockCall(address(journal), abi.encodeWithSignature("snapshotValid(uint64)", timestamp), abi.encode(false));
        vm.expectRevert(TechnicalGovernance.QuorumUnavailable.selector);
        gov.sealInstallation();
        vm.clearMockedCalls();
        gov.sealInstallation();
        assertTrue(gov.installationSealed());
    }

    function _prepareLaggingEpoch(uint64 remaining) private returns (uint256 id) {
        uint64 referenceTime = uint64(vm.getBlockTimestamp());
        _advance(45 minutes);
        uint64 prepared = uint64(vm.getBlockTimestamp());
        address hub = address(0xBEEF);
        vm.mockCall(address(journal), abi.encodeWithSignature("multichainHub()"), abi.encode(hub));
        vm.mockCall(hub, abi.encodeWithSignature("chainCount()"), abi.encode(uint256(1)));
        vm.mockCall(hub, abi.encodeWithSignature("chainRevision()"), abi.encode(uint64(1)));
        vm.mockCall(hub, abi.encodeWithSignature("epochFreshUntil(uint64)", referenceTime),
            abi.encode(prepared + remaining));
        vm.mockCall(address(journal), abi.encodeWithSignature("snapshotTime()"), abi.encode(referenceTime));
        vm.mockCall(address(journal), abi.encodeWithSignature("observationTimestamp(address)"), abi.encode(referenceTime));
        gov.prepareBootstrapElectorate(32);
        id = gov.bootstrapElectorate();
        assertTrue(gov.electorateSnapshots().finalityBound(id));
        assertEq(gov.electorateSnapshots().preparedAt(id), prepared);
        assertEq(gov.electorateSnapshots().snapshot(id).timestamp, referenceTime);
    }

    function testLaggingRemoteReferenceCanSealThroughItsExactExpiry() public {
        uint256 id = _prepareLaggingEpoch(12 minutes);
        _advance(12 minutes);
        uint256 atExpiry = vm.snapshotState();
        gov.sealInstallation();
        assertTrue(gov.installationSealed());
        assertTrue(vm.revertToState(atExpiry));
        _advance(1);
        assertTrue(gov.electorateSnapshots().financialValid(id));
        vm.expectRevert(TechnicalGovernance.QuorumUnavailable.selector);
        gov.sealInstallation();
    }

    function testLatePredecessorDebtIsRecheckedAtActualBootstrapSealing() public {
        vm.mockCall(address(members), abi.encodeCall(members.openingHorizon, (alice)), abi.encode(uint64(0)));
        uint256 id = _prepareLaggingEpoch(1 hours);
        assertEq(gov.electorateSnapshots().bootstrapElectorateTotal(id), 3);
        uint64 revision = members.revision();
        vm.mockCall(address(members), abi.encodeCall(members.toleranceUsed, (alice)), abi.encode(uint64(7 days)));
        assertEq(members.revision(), revision);
        assertEq(gov.electorateSnapshots().bootstrapElectorateTotal(id), 0);
        vm.expectRevert(TechnicalGovernance.QuorumUnavailable.selector);
        gov.sealInstallation();
    }

    function testBootstrapPreparationExpiresIndependentlyOfALiveRemoteEpoch() public {
        uint256 id = _prepareLaggingEpoch(1 hours);
        _advance(30 minutes);
        assertEq(gov.electorateSnapshots().bootstrapElectorateTotal(id), 3);
        _advance(1);
        vm.expectRevert(TechnicalGovernance.QuorumUnavailable.selector);
        gov.sealInstallation();
        gov.prepareBootstrapElectorate(32);
        assertGt(gov.bootstrapElectorate(), id);
        gov.sealInstallation();
        assertTrue(gov.installationSealed());
    }
}

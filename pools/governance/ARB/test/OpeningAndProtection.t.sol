// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {CatalogueFixture} from "./Catalogue.t.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";

contract OpeningAndProtectionTest is CatalogueFixture {
    function _startPreparation() private returns (uint256 id) {
        bytes memory payload = _fundedPayload(1);
        vm.prank(alice);
        id = gov.propose(T.Action.Development, payload, bytes32("funded scope"));
        vm.prank(bob);
        gov.support(id);
        assertEq(gov.openNextTechnical(), id);
        assertEq(gov.proposal(id).start, 0);
    }

    function _completePages(uint256 id) private {
        uint256 snapshot = gov.proposalSnapshots(id);
        while (!gov.electorateSnapshots().snapshot(snapshot).complete) {
            gov.electorateSnapshots().process(snapshot, 32);
        }
        gov.processElectorate(id, 32);
    }

    function testDepartureBeforeOpeningRestartsAndCannotCountAtOldFinancialBoundary() public {
        uint256 id = _startPreparation();
        uint256 old = gov.proposalSnapshots(id);
        uint64 boundary = gov.electorateSnapshots().snapshot(old).timestamp;
        _advance(1);
        vm.prank(_fixtureWallet(0));
        members.resign();
        vm.mockCall(address(journal), abi.encodeWithSignature("snapshotTime()"), abi.encode(boundary));
        _completePages(id);
        assertNotEq(gov.proposalSnapshots(id), old);
        _completePages(id);
        assertEq(gov.proposal(id).start, 0);
        assertEq(gov.electorateSnapshots().snapshot(gov.proposalSnapshots(id)).totalEligible, 99);
    }

    function testRoutineObservationKeepsPreparationAndOpenedElectorateStaysFixed() public {
        uint256 id = _startPreparation();
        uint256 snapshot = gov.proposalSnapshots(id);
        _advance(16 minutes);
        members.observe(alice);
        _completePages(id);
        assertEq(gov.proposalSnapshots(id), snapshot);
        assertGt(gov.proposal(id).start, 0);
        _advance(1);
        vm.prank(_fixtureWallet(0));
        members.resign();
        assertEq(gov.proposal(id).electorate, 100);
        vm.prank(alice);
        gov.castVote(id, 1);
    }

    function testToleranceExpiryDuringPreparationRequiresOneHundredLiveSeats() public {
        address wallet = _fixtureWallet(0);
        fixtureSource.withdraw(wallet, 600e8);
        _advance(7 days - 30);
        journal.refresh(alice);
        journal.refresh(bob);
        for (uint256 i = 1; i < 97; ++i) journal.refresh(_fixtureWallet(i));
        uint256 id = _startPreparation();
        uint256 snapshot = gov.proposalSnapshots(id);
        while (!gov.electorateSnapshots().snapshot(snapshot).complete) {
            gov.electorateSnapshots().process(snapshot, 32);
        }
        assertEq(7 days - members.toleranceUsed(wallet), 30);
        _advance(30);
        assertFalse(members.isEligibleMember(wallet));
        gov.processElectorate(id, 32);
        assertEq(gov.proposal(id).start, 0);
    }

    function testOpeningCostWithNinetyNineWalletsNeedingALiveCheck() public {
        address hub = address(0xBEEF);
        vm.mockCall(address(journal), abi.encodeWithSignature("multichainHub()"), abi.encode(hub));
        vm.mockCall(hub, abi.encodeWithSignature("chainCount()"), abi.encode(uint256(1)));
        vm.mockCall(hub, abi.encodeWithSignature("chainRevision()"), abi.encode(uint64(1)));
        vm.mockCall(hub, abi.encodeWithSignature("epochFreshUntil(uint64)"), abi.encode(uint64(block.timestamp + 1 hours)));
        // The remote evidence is valid, but the wallet observation does not guarantee future tolerance.
        vm.mockCall(address(journal), abi.encodeWithSignature("observationTimestamp(address)"), abi.encode(uint64(1)));
        uint256 id = _startPreparation();
        uint256 snap = gov.proposalSnapshots(id);
        while (!gov.electorateSnapshots().snapshot(snap).complete) gov.electorateSnapshots().process(snap, 32);
        uint256 before = gasleft();
        gov.processElectorate(id, 32);
        uint256 cost = before - gasleft();
        emit log_named_uint("Opening gas with 99 live tolerance checks", cost);
        assertLt(cost, 4_500_000);
        assertGt(gov.proposal(id).start, 0);
    }

    function _pendingProtection() private returns (bytes32 alternative, uint64 boundary) {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        alternative = bytes32("ALTERNATIVE");
        _prepareDistinctModel(alternative, T.Profile.EXPOSED);
        // Collect a majority before finishing public pagination.
        vm.prank(alice);
        _approveProtection(MODEL, alternative);
        for (uint256 i; i < 50; ++i) {
            vm.prank(_fixtureWallet(i));
            _approveProtection(MODEL, alternative);
        }
        uint256 snapshot = catalogue.protectionInfo(MODEL).snapshotId;
        while (!gov.electorateSnapshots().snapshot(snapshot).complete) {
            gov.electorateSnapshots().process(snapshot, 32);
        }
        boundary = gov.electorateSnapshots().snapshot(snapshot).timestamp;
        assertFalse(catalogue.protectedNow(MODEL));
    }

    function testRevokedProofRequiresFreshProtectionApprovals() public {
        (bytes32 alternative, uint64 boundary) = _pendingProtection();
        bytes memory query = abi.encodeWithSignature("snapshotValid(uint64)", boundary);
        vm.mockCall(address(journal), query, abi.encode(false));
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _processProtection(MODEL, 32, alternative);
        assertFalse(catalogue.protectedNow(MODEL));
        uint256 oldEpoch = catalogue.protectionInfo(MODEL).epoch;
        _advance(1);
        vm.prank(alice);
        _approveProtection(MODEL, alternative);
        assertEq(catalogue.protectionInfo(MODEL).epoch, oldEpoch + 1);
        assertEq(catalogue.protectionInfo(MODEL).approvals, 1);
        assertFalse(catalogue.protectedNow(MODEL));
        for (uint256 i; i < 50; ++i) {
            vm.prank(_fixtureWallet(i));
            _approveProtection(MODEL, alternative);
        }
        for (uint256 i; i < 4 && !catalogue.protectedNow(MODEL); ++i) {
            _processProtection(MODEL, 32, alternative);
        }
        assertTrue(catalogue.protectedNow(MODEL));
    }

    function testProofReaderOutagePreservesProtectionApprovalsAndAllowsRetry() public {
        (bytes32 alternative, uint64 boundary) = _pendingProtection();
        bytes memory query = abi.encodeWithSignature("snapshotValid(uint64)", boundary);
        bytes memory unavailable = abi.encodeWithSignature("Unavailable()");
        vm.mockCallRevert(address(journal), query, unavailable);
        vm.expectRevert(unavailable);
        _processProtection(MODEL, 32, alternative);
        vm.prank(bob);
        vm.expectRevert(unavailable);
        _approveProtection(MODEL, alternative);
        assertEq(catalogue.protectionInfo(MODEL).approvals, 51);
        assertFalse(catalogue.protectedNow(MODEL));
        vm.mockCall(address(journal), query, abi.encode(true));
        _processProtection(MODEL, 32, alternative);
        assertTrue(catalogue.protectedNow(MODEL));
    }
}

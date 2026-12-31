// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {CatalogueFixture} from "./Catalogue.t.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {GovernanceTreasuryInstallationGuard} from "../src/GovernanceTreasuryInstallationGuard.sol";
import {IProtectionRecurrence} from "../src/ModelProtectionHistory.sol";

contract RollingProtectionTest is CatalogueFixture {
    bytes32 private constant ALT = bytes32("OTHER_FAMILY");
    bytes32 private constant FIRST = bytes32("first");
    bytes32 private constant SECOND = bytes32("second");
    bytes32 private constant THIRD = bytes32("third");
    GovernanceTreasuryInstallationGuard private guard;
    bytes32 private fingerprint;

    function _prepareProtection() private {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(ALT, T.Profile.EXPOSED);
        guard = catalogue.admissionRegistry().treasuryInstallationGuard();
        (T.ModelPublication memory publication,,) = catalogue.model(MODEL);
        fingerprint = publication.technicalFingerprint;
        _confirmFixtureActivity();
    }

    function _suspend(uint8 reason, bytes32 evidence) private {
        bytes32 subject = _proofSubject(MODEL);
        for (uint256 i; i < 51; ++i) {
            vm.prank(_fixtureWallet(i));
            catalogue.approveProtection(MODEL, ALT, subject, reason, evidence);
            if (i == 0) {
                assertEq(catalogue.protectionInfo(MODEL).approvals, 1);
                assertFalse(catalogue.protectionInfo(MODEL).used);
            }
        }
        for (uint256 i; i < 4 && !catalogue.protectedNow(MODEL); ++i) {
            catalogue.processProtection(MODEL, 32, ALT, subject, reason, evidence);
        }
        assertTrue(catalogue.protectedNow(MODEL));
        assertEq(catalogue.protectionInfo(MODEL).endedAt, vm.getBlockTimestamp() + 10 days);
    }

    function _denied(bytes32 model, bytes32 subject, uint8 reason, bytes32 proof) private {
        vm.prank(alice);
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        catalogue.approveProtection(model, ALT, subject, reason, proof);
    }

    function testRollingTwoStartsExpireIndividuallyAndPreserveBothDeadlines() public {
        _prepareProtection();
        uint64 start = uint64(vm.getBlockTimestamp());
        _suspend(1, FIRST);
        _advance(10 days - 1);
        _denied(MODEL, _proofSubject(MODEL), 2, SECOND);
        _advance(1);
        _denied(MODEL, _proofSubject(MODEL), 1, FIRST);
        _advance(1 days);
        _suspend(2, SECOND);
        assertEq(catalogue.startDeadline(MODEL, start), start + 50 days);
        assertEq(catalogue.startDeadline(MODEL, start + 5 days), start + 50 days);
        assertEq(catalogue.startDeadline(MODEL, start + 10 days), start + 50 days);
        assertEq(catalogue.startDeadline(MODEL, start + 21 days), start + 51 days);
        vm.prank(address(catalogue));
        assertEq(guard.protectionDeadline(fingerprint, start, 7 days), start + 27 days);
        vm.prank(address(catalogue));
        assertEq(guard.protectionDeadline(fingerprint, start - 7 days, 7 days), start);
        (uint256 n, uint64 last, uint64 first, uint64 next) = guard.protectionHistory(address(catalogue),fingerprint);
        assertEq(n, 2);
        assertEq(last, start + 11 days);
        assertEq(first, start);
        assertEq(next, start + 90 days);
        _confirmFixtureActivity();
        _advance(79 days - 1);
        _denied(MODEL, _proofSubject(MODEL), 3, THIRD);
        _advance(1);
        _denied(MODEL, _proofSubject(MODEL), 1, FIRST);
        _suspend(3, THIRD);
        assertEq(catalogue.startDeadline(MODEL, start), start + 50 days);
        (n,,,next) = guard.protectionHistory(address(catalogue), fingerprint);
        assertEq(n, 3);
        assertEq(next, start + 101 days);
    }

    function testRollingSameCategoryNeedsSamePoolAndConfirmedNewEpisode() public {
        _prepareProtection();
        uint64 start = uint64(vm.getBlockTimestamp());
        _suspend(1, FIRST);
        _advance(10 days);
        bytes32 subject = _proofSubject(MODEL);
        registry.setProtectionModel(address(0x4444), MODEL);
        _denied(MODEL, bytes32(uint256(0x4444)), 1, SECOND);
        bytes memory query = abi.encodeCall(IProtectionRecurrence.verifiedRecurrence,(subject,1,FIRST,SECOND,start));
        vm.mockCall(address(gov.safetyVerifier()), query, abi.encode(false));
        _denied(MODEL, subject, 1, SECOND);
        vm.mockCall(address(gov.safetyVerifier()), query, abi.encode(true));
        _suspend(1, SECOND);
        _advance(10 days);
        _denied(MODEL, subject, 3, THIRD);
    }

    function testRollingAliasSharesQuotaAndUnfinishedRoundDoesNotConsumeIt() public {
        _prepareProtection();
        bytes32 aliasId = bytes32("alias");
        _prepareModel(aliasId, T.Profile.EXPOSED);
        vm.prank(alice);
        catalogue.approveProtection(MODEL, ALT, _proofSubject(MODEL), 1, FIRST);
        _advance(1 days);
        (uint256 n,,,) = guard.protectionHistory(address(catalogue), fingerprint);
        assertEq(n, 0);
        _suspend(1, FIRST);
        assertTrue(catalogue.protectedNow(aliasId));
        _advance(10 days);
        _suspend(2, SECOND);
        _advance(10 days);
        _denied(aliasId, _proofSubject(aliasId), 3, THIRD);
        assertFalse(catalogue.protectedNow(aliasId));
        assertFalse(catalogue.protectedNow(ALT));
    }
}

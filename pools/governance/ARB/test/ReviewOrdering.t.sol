// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {GovernanceCapitalSnapshots} from "../src/GovernanceCapitalSnapshots.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";

contract ReviewOrderingTest is Test {
    GovernanceCapitalSnapshots private capital;
    uint64 public finalizedTechnicalCount;
    uint64 public constant technicalOpenedCount = 258;
    mapping(uint64 => bool) private underReview;
    mapping(uint64 => TechnicalGovernance.Result) private results;
    mapping(uint64 => bytes32) private poolOverride;

    function setUp() public {
        // A queue of already opened ballots. By default each concerns a distinct pool.
        vm.warp(30 days);
        capital = new GovernanceCapitalSnapshots(address(0), address(this));
        underReview[1] = true;
    }

    function ballotOrderContext(uint64 order) external view returns (uint256 id, bool contested, uint256 chain) {
        if (order != 0 && order <= technicalOpenedCount) return (order, underReview[order], block.chainid);
        return (0, false, 0);
    }

    function proposal(uint256 id) external view returns (TechnicalGovernance.Proposal memory p) {
        if (id == 0 || id > technicalOpenedCount) return p;
        uint64 order = uint64(id);
        p.action = T.Action.SetPoolCapacity;
        bytes32 pool = poolOverride[order] == 0 ? bytes32(id) : poolOverride[order];
        p.payload = abi.encode(block.chainid, pool, uint8(1));
        p.order = order;
        p.root = bytes32(id);
        p.start = 1;
        p.end = 7 days + 1;
        p.result = results[order];
    }

    function testPublicPagesCanAdvanceBeyondSixtyFourIndependentPredecessors() public {
        uint64 last = 70;
        assertFalse(capital.canFinalizeOrder(1, last));
        for (uint256 page; page < 4 && !capital.canFinalizeOrder(1, last); ++page) {
            vm.prank(makeAddr("public caller"));
            assertTrue(capital.advanceReviewOrder(last));
        }
        assertTrue(capital.canFinalizeOrder(1, last));
        underReview[1] = false;
        assertFalse(capital.canFinalizeOrder(1, last), "ordinary ordering resumes after the review");
        finalizedTechnicalCount = last - 1;
        assertTrue(capital.canFinalizeOrder(last, last));
    }

    function testReviewPagesStopAtConflictOnSecondPageAndResumeAfterResolution() public {
        uint64 last = 70;
        poolOverride[33] = bytes32(uint256(last));
        for (uint256 page; page < 4; ++page) {
            vm.prank(makeAddr("keeper"));
            capital.advanceReviewOrder(last);
            assertFalse(capital.canFinalizeOrder(1, last), "a pending predecessor still owns the same pool");
        }
        results[33] = TechnicalGovernance.Result.Invalidated;
        for (uint256 page; page < 4 && !capital.canFinalizeOrder(1, last); ++page) {
            vm.prank(makeAddr("another keeper"));
            assertTrue(capital.advanceReviewOrder(last));
        }
        assertTrue(capital.canFinalizeOrder(1, last));
    }

    function testOverlappingReviewsAcrossBitmapWordsReleaseOnlyTheirOwnOrder() public {
        bytes32 pool = bytes32("shared pool");
        for (uint64 order = 254; order <= 257; ++order) poolOverride[order] = pool;
        capital.setAdoptedReview(255, true);
        capital.setAdoptedReview(256, true);
        assertEq(capital.openAdoptedReviews(), 2);
        capital.assertNoEarlierReviewedEffect(254);
        capital.assertNoEarlierReviewedEffect(255);
        vm.expectRevert(GovernanceCapitalSnapshots.RelatedBallotUnderReview.selector);
        capital.assertNoEarlierReviewedEffect(256);
        vm.expectRevert(GovernanceCapitalSnapshots.RelatedBallotUnderReview.selector);
        capital.assertNoEarlierReviewedEffect(257);
        capital.assertNoEarlierReviewedEffect(258);
        capital.setAdoptedReview(255, false);
        assertEq(capital.openAdoptedReviews(), 1);
        capital.assertNoEarlierReviewedEffect(256);
        vm.expectRevert(GovernanceCapitalSnapshots.RelatedBallotUnderReview.selector);
        capital.assertNoEarlierReviewedEffect(257);
        capital.setAdoptedReview(256, false);
        assertEq(capital.openAdoptedReviews(), 0);
        capital.assertNoEarlierReviewedEffect(257);
    }

    function testLaterReviewOfAnAdoptedPredecessorIsCheckedAcrossCachedPages() public {
        uint64 last = 70;
        poolOverride[10] = bytes32(uint256(last));
        results[10] = TechnicalGovernance.Result.Adopted;
        assertTrue(capital.advanceReviewOrder(last));
        assertTrue(capital.advanceReviewOrder(last));
        assertTrue(capital.canFinalizeOrder(1, last));
        capital.setAdoptedReview(10, true);
        assertFalse(capital.canFinalizeOrder(1, last));
        vm.expectRevert(GovernanceCapitalSnapshots.RelatedBallotUnderReview.selector);
        capital.assertNoEarlierReviewedEffect(last);
        capital.setAdoptedReview(10, false);
        assertTrue(capital.canFinalizeOrder(1, last));
    }
}

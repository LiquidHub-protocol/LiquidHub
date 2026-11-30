// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {GovernanceExposureJournal} from "../../src/GovernanceExposureJournal.sol";
import {GovernanceCrossChainTypes as C} from "../../src/multichain/GovernanceCrossChainTypes.sol";
import {IPoolCatalogue} from "../../src/interfaces/IGovernanceIntegration.sol";

contract ZeroExposurePositionSource {
    GovernanceExposureJournal public immutable governanceExposureJournal;
    uint256 public totalShares;
    uint256 private nav;

    constructor(GovernanceExposureJournal journal) {
        governanceExposureJournal = journal;
    }

    function checkpointAccountingBusy() external pure returns (bool) {
        return false;
    }

    function rangeManager() external pure returns (address) {
        return address(0);
    }

    function getCurrentPortfolioValue() external view returns (uint256) {
        return nav;
    }

    function record(address wallet, uint256 shares, uint256 credited, bool withdrawal) external {
        totalShares = shares;
        nav = credited;
        governanceExposureJournal.recordExposure(wallet, shares, credited, withdrawal);
    }
}

contract ZeroExposureHistoryTest is Test {
    GovernanceExposureJournal private journal;
    ZeroExposurePositionSource private source;
    address private constant WALLET = address(0xB0B);
    uint64 private from;

    function setUp() public {
        vm.warp(100 days);
        from = uint64(block.timestamp);
        journal = new GovernanceExposureJournal(address(this));
        journal.configureCatalogue(IPoolCatalogue(address(this)));
        source = new ZeroExposurePositionSource(journal);
        journal.addSource(address(source), 0);
    }

    function testRealJournalLazilyProvesZeroTimeWithoutKeeperWrites() public {
        source.record(WALLET, 1e18, 500e8, false);
        journal.refresh(WALLET);
        vm.warp(from + 14 days);
        source.record(WALLET, 0, 0, true);
        C.Exposure memory first = journal.historicalExposure(WALLET, uint64(block.timestamp));
        assertTrue(first.valid);
        assertEq(first.zeroSeconds, from);
        vm.warp(from + 21 days);
        C.Exposure memory afterWeek = journal.historicalExposure(WALLET, from + 21 days);
        assertTrue(afterWeek.valid);
        assertEq(afterWeek.zeroSeconds - first.zeroSeconds, 7 days);
        assertEq(afterWeek.value, 0);
    }

    function testRealJournalDustDepositCannotErasePriorZeroTime() public {
        source.record(WALLET, 1e18, 500e8, false);
        vm.warp(from + 14 days);
        source.record(WALLET, 0, 0, true);
        vm.warp(from + 20 days);
        source.record(WALLET, 1e18, 1e8, false);
        vm.warp(from + 20 days + 10);
        source.record(WALLET, 0, 0, true);
        vm.warp(from + 21 days);
        C.Exposure memory x = journal.historicalExposure(WALLET, uint64(block.timestamp));
        assertTrue(x.valid);
        assertEq(x.zeroSeconds, from + 7 days - 10);
        C.Exposure memory beforeDust = journal.historicalExposure(WALLET, from + 19 days);
        assertEq(beforeDust.zeroSeconds, from + 5 days);
        C.Exposure memory duringDust = journal.historicalExposure(WALLET, from + 20 days + 5);
        assertFalse(duringDust.valid);
        assertEq(duringDust.zeroSeconds, from + 6 days);
    }

    function testAnyNonzeroPositionStopsTheIntrinsicZeroClockAcrossMultiplePools() public {
        ZeroExposurePositionSource second = new ZeroExposurePositionSource(journal);
        journal.addSource(address(second), 0);
        source.record(WALLET, 1e18, 250e8, false);
        second.record(WALLET, 1e18, 250e8, false);
        vm.warp(from + 14 days);
        source.record(WALLET, 0, 0, true);
        vm.warp(from + 21 days);
        second.record(WALLET, 0, 0, true);
        vm.warp(from + 28 days);
        C.Exposure memory x = journal.historicalExposure(WALLET, uint64(block.timestamp));
        assertEq(x.zeroSeconds, from + 7 days);
    }

    function testNoHistoryMeansEmptyAndNotAnInventedPriceQuote() public {
        vm.warp(from + 21 days);
        C.Exposure memory x = journal.historicalExposure(WALLET, uint64(block.timestamp));
        assertTrue(x.valid);
        assertEq(x.credited, 0);
        assertEq(x.value, 0);
        assertEq(x.zeroSeconds, block.timestamp);
        vm.expectRevert();
        journal.historicalExposure(WALLET, uint64(block.timestamp + 1));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./TreasuryDepositBountyLimits.t.sol";
import {TreasuryConversionFallback} from "../contracts/src/TreasuryConversionFallback.sol";
import {TreasuryPolicyLib} from "../contracts/src/TreasuryPolicyLib.sol";
import {SequencerCheckedAggregator} from "../contracts/src/SequencerCheckedAggregator.sol";

contract ConversionTestVenue is TreasuryFullFillRouter {
    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    uint128 public liquidity = 100;

    constructor(address a, address b, uint24 tier) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        fee = tier;
    }

    function setLiquidity(uint128 amount) external {
        liquidity = amount;
    }

    function factory() external view returns (address) {
        return address(this);
    }

    function getPool(address a, address b, uint24 tier) external view returns (address) {
        return tier == fee && ((a == token0 && b == token1) || (a == token1 && b == token0))
            ? address(this)
            : address(0);
    }
}

contract ConversionTestRouterAlias {
    address public immutable factory;

    constructor(address origin) {
        factory = origin;
    }
}

contract ConversionTestSequencer {
    bool public down;
    uint256 public start = 1;

    function set(bool failed, uint256 since) external {
        down = failed;
        start = since;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, down ? int256(1) : int256(0), start, block.timestamp, 1);
    }
}

contract ConversionTestOracleProxy {
    TreasuryLimitMockFeed public aggregator;

    constructor(TreasuryLimitMockFeed source) {
        aggregator = source;
    }

    function setAggregator(TreasuryLimitMockFeed source) external {
        aggregator = source;
    }

    function decimals() external view returns (uint8) {
        return aggregator.decimals();
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return aggregator.latestRoundData();
    }
}

contract ConversionTestSlowHistoricalFeed {
    /// Model a costly historical observation. It cannot supply a current price.
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 start = gasleft();
        while (start - gasleft() < 225_000) {}
        return (1, 1e8, 1, 1, 1);
    }
}

contract TreasuryConversionFallbackTest is Test {
    Treasury private t;
    TreasuryConversionFallback private policy;
    TreasuryLimitMockToken private token;
    TreasuryLimitMockToken private usdc;
    TreasuryLimitMockFeed private raw;
    TreasuryLimitMockFeed private secondary;
    ConversionTestSequencer private sequencer;
    ConversionTestVenue private primary;
    ConversionTestVenue private reserve;
    address private wrapped;

    function setUp() public {
        vm.warp(100000);
        token = new TreasuryLimitMockToken(18);
        usdc = new TreasuryLimitMockToken(6);
        primary = new ConversionTestVenue(address(token), address(usdc), 500);
        reserve = new ConversionTestVenue(address(token), address(usdc), 100);
        raw = new TreasuryLimitMockFeed(2000e8);
        secondary = new TreasuryLimitMockFeed(1990e8);
        sequencer = new ConversionTestSequencer();
        wrapped = address(new SequencerCheckedAggregator(address(raw), address(sequencer), 3600));
        t = new Treasury(address(usdc), address(primary), 1000e6, false, 0);
        policy = t.conversionFallback();
        t.setSwapFeed(address(token), wrapped, 100, 3600);
        t.setSwapFeed(address(usdc), address(new TreasuryLimitMockFeed(1e8)), 100, 3600);
        t.setSwapPoolFee(address(token), 500);
        t.setPublicConversion(address(token), 1 ether, 1e6, 1 hours);
        t.sealAsset(address(token));
        t.sealAsset(address(usdc));
        t.sealConfiguration();
        usdc.mint(address(primary), 10000e6);
        usdc.mint(address(reserve), 10000e6);
        token.mint(address(t), 3 ether);
    }

    function _approve() private {
        t.approveConversionFallback(address(token), address(secondary), address(reserve), 100);
    }

    function testDefaultUpperBoundForFirstOracleAndReplacement() public { _checkDefaultBound(1); }
    function testDefaultLowerBoundForFirstOracleAndReplacement() public { _checkDefaultBound(-1); }

    function _checkDefaultBound(int256 direction) private {
        address asset = address(token);
        assertEq(policy.rotationDeviationBps(asset), 50);
        int256 edge = 2000e8 + direction * 10e8;
        secondary.setAnswer(edge + direction);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        _approve();
        (address original,,,address originalRouter,) = policy.backups(asset);
        assertEq(original, address(0));
        assertEq(originalRouter, address(0));
        secondary.setAnswer(edge);
        _approve();

        TreasuryLimitMockFeed next = new TreasuryLimitMockFeed(edge + direction);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        policy.scheduleConversionFallbackRotation(asset, address(next), address(0), 0, address(0));
        next.setAnswer(edge);
        policy.scheduleConversionFallbackRotation(asset, address(next), address(0), 0, address(0));
        (uint64 id, uint64 earliest,,,,) = policy.pendingRotations(asset);
        vm.warp(earliest);
        next.setAnswer(edge + direction);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        policy.executeConversionFallbackRotation(asset, id);
        (address stillActive,,,,) = policy.backups(asset);
        assertEq(stillActive, address(secondary));
        next.setAnswer(edge);
        vm.prank(address(42));
        policy.executeConversionFallbackRotation(asset, id);
        (address installed,,,,) = policy.backups(asset);
        assertEq(installed, address(next));
    }

    function testInitialOracleNeedsTwoFreshPricesAndRouteCanBeApprovedSeparately() public {
        address asset = address(token);
        raw.setUpdatedAt(block.timestamp - 3601);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        _approve();
        t.approveConversionFallback(asset, address(0), address(reserve), 100);
        raw.setUpdatedAt(0);
        secondary.setUpdatedAt(block.timestamp - 3601);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.approveConversionFallback(asset, address(secondary), address(0), 0);
        (address empty,,,address stillActive,) = policy.backups(asset);
        assertEq(empty, address(0));
        assertEq(stillActive, address(reserve));
        secondary.setUpdatedAt(block.timestamp - 3600);
        t.approveConversionFallback(asset, address(secondary), address(0), 0);
        (address installed,,,,) = policy.backups(asset);
        assertEq(installed, address(secondary));
    }

    function testPrimaryWinsAndEachBackupReturnsIndependently() public {
        _approve();
        assertEq(t.effectiveConversionFeed(address(token)), wrapped);
        t.convertSourceFeeChunk(address(t), address(token), 0.25 ether);
        assertGt(primary.lastMinimum(), 0);
        assertEq(reserve.lastMinimum(), 0);
        raw.setUpdatedAt(block.timestamp - 3601);
        assertEq(t.effectiveConversionFeed(address(token)), address(secondary));
        t.convertSourceFeeChunk(address(t), address(token), 0.25 ether);
        assertEq(primary.lastMinimum(), 492525000);
        raw.setUpdatedAt(block.timestamp);
        primary.setLiquidity(0);
        (address selected,,) = t.conversionFallback().routeFor(address(token));
        assertEq(selected, address(primary));
        vm.mockCall(
            address(usdc), abi.encodeWithSignature("balanceOf(address)", address(primary)), abi.encode(uint256(0))
        );
        t.convertSourceFeeChunk(address(t), address(token), 0.25 ether);
        assertEq(reserve.lastMinimum(), 495e6);
        primary.setLiquidity(100);
        vm.clearMockedCalls();
        (selected,,) = t.conversionFallback().routeFor(address(token));
        assertEq(selected, address(primary));
        assertEq(t.effectiveConversionFeed(address(token)), wrapped);
        (uint256 left,,) = t.previewFeeConversion(address(token));
        assertEq(left, 0.25 ether);
        assertEq(token.allowance(address(t), address(primary)), 0);
        assertEq(token.allowance(address(t), address(reserve)), 0);
    }

    function testOrdinaryFallbackPinsProxyOriginUntilSafeRotation() public {
        ConversionTestOracleProxy proxy = new ConversionTestOracleProxy(secondary);
        TreasuryLimitMockFeed replacement = new TreasuryLimitMockFeed(1990e8);
        t.approveConversionFallback(address(token), address(proxy), address(reserve), 100);

        raw.setUpdatedAt(block.timestamp - 3601);
        assertEq(t.effectiveConversionFeed(address(token)), address(proxy));

        proxy.setAggregator(replacement);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.effectiveConversionFeed(address(token));
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.convertSourceFeeChunk(address(t), address(token), 0.25 ether);
        assertEq(t.cumulativeUsdcRevenue(address(t)), 0);

        proxy.setAggregator(raw);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.effectiveConversionFeed(address(token));

        proxy.setAggregator(secondary);
        assertEq(t.effectiveConversionFeed(address(token)), address(proxy));

        raw.setUpdatedAt(block.timestamp);
        policy.scheduleConversionFallbackRotation(address(token), address(replacement), address(0), 0, address(0));
        (uint64 id, uint64 executableAt,,,,) = policy.pendingRotations(address(token));
        vm.warp(executableAt);
        raw.setUpdatedAt(block.timestamp);
        replacement.setUpdatedAt(block.timestamp);
        policy.executeConversionFallbackRotation(address(token), id);

        raw.setUpdatedAt(block.timestamp - 3601);
        assertEq(t.effectiveConversionFeed(address(token)), address(replacement));
    }

    function testChangedOrdinaryBackupCannotVetoIndependentSafeRecovery() public {
        ConversionTestOracleProxy proxy = new ConversionTestOracleProxy(secondary);
        TreasuryLimitMockFeed unapproved = new TreasuryLimitMockFeed(2500e8);
        TreasuryLimitMockFeed candidate = new TreasuryLimitMockFeed(2000e8);
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(2000e8);
        t.approveConversionFallback(address(token), address(proxy), address(reserve), 100);
        raw.setUpdatedAt(1);
        proxy.setAggregator(unapproved);

        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.effectiveConversionFeed(address(token));
        policy.scheduleOracleRecovery(address(token), address(candidate), address(witness));
        (uint64 id, uint64 executableAt,,,,) = policy.pendingRotations(address(token));
        vm.warp(executableAt);
        policy.executeConversionFallbackRotation(address(token), id);
        assertEq(t.effectiveConversionFeed(address(token)), address(candidate));
    }

    function testOnlySafeMayPreapproveDistinctInstalledComponentsOnce() public {
        vm.prank(address(99));
        vm.expectRevert();
        t.approveConversionFallback(address(token), address(secondary), address(reserve), 100);
        TreasuryConversionFallback book = t.conversionFallback();
        vm.expectRevert();
        book.approve(address(token), address(secondary), address(reserve), 100);
    }

    function testIndependentApprovalsCannotReplaceOrReusePrimary() public {
        vm.expectRevert();
        t.approveConversionFallback(address(token), address(raw), address(0), 0);
        vm.expectRevert();
        t.approveConversionFallback(address(token), address(0), address(primary), 500);
        vm.expectRevert();
        t.approveConversionFallback(address(usdc), address(0), address(reserve), 100);
        vm.expectRevert();
        t.approveConversionFallback(address(77), address(secondary), address(0), 0);
        t.approveConversionFallback(address(token), address(secondary), address(0), 0);
        t.approveConversionFallback(address(token), address(0), address(reserve), 100);
        vm.expectRevert();
        t.approveConversionFallback(address(token), address(secondary), address(0), 0);
        vm.expectRevert();
        t.approveConversionFallback(address(token), address(0), address(reserve), 100);
    }

    function testBackupCannotBeApprovedBeforeSafeTakesSealedTreasury() public {
        Treasury fresh = new Treasury(address(usdc), address(primary), 1000e6, false, 0);
        fresh.setSwapFeed(address(token), wrapped, 100, 3600);
        fresh.setSwapPoolFee(address(token), 500);
        fresh.setPublicConversion(address(token), 1 ether, 1e6, 1 hours);
        fresh.sealAsset(address(token));
        vm.expectRevert();
        fresh.approveConversionFallback(address(token), address(secondary), address(0), 0);
        address safe = address(0x5678);
        fresh.setCompany(safe);
        fresh.setRescueSafe(safe);
        fresh.finalizePublicBootstrap(safe);
        vm.expectRevert();
        fresh.approveConversionFallback(address(token), address(secondary), address(0), 0);
        vm.prank(safe);
        fresh.approveConversionFallback(address(token), address(secondary), address(0), 0);
    }

    function testDifferentRouterSamePoolAndDifferentWrapperSameFeedRejected() public {
        ConversionTestRouterAlias aliasRouter = new ConversionTestRouterAlias(address(primary));
        vm.expectRevert();
        t.approveConversionFallback(address(token), address(0), address(aliasRouter), 500);
        address aliasFeed = address(new SequencerCheckedAggregator(address(raw), address(sequencer), 3600));
        vm.expectRevert();
        t.approveConversionFallback(address(token), aliasFeed, address(0), 0);
        secondary.setAnswer(1e8);
        vm.expectRevert();
        t.approveConversionFallback(address(token), address(secondary), address(0), 0);
    }

    function testUnreadableOrEmptyPoolUsesBackupAndRecoveryRestoresPrimary() public {
        _approve();
        vm.mockCallRevert(address(primary), abi.encodeWithSignature("factory()"), "read failure");
        (address selected,,) = t.conversionFallback().routeFor(address(token));
        assertEq(selected, address(reserve));
        vm.clearMockedCalls();
        (selected,,) = t.conversionFallback().routeFor(address(token));
        assertEq(selected, address(primary));
    }

    function testFirstApprovalRetriesPrimaryDiscoveryAfterSealingDuringOutage() public {
        Treasury fresh = new Treasury(address(usdc), address(primary), 1000e6, false, 0);
        fresh.setSwapFeed(address(token), wrapped, 100, 3600);
        fresh.setSwapPoolFee(address(token), 500);
        fresh.setPublicConversion(address(token), 1 ether, 1e6, 1 hours);
        vm.mockCallRevert(address(primary), abi.encodeWithSignature("factory()"), bytes("offline"));
        fresh.sealAsset(address(token));
        fresh.sealConfiguration();
        TreasuryConversionFallback guard = fresh.conversionFallback();
        assertEq(guard.primaryDirectMarket(address(token)),address(0));
        vm.expectRevert(); fresh.approveConversionFallback(address(token),address(0),address(reserve),100);
        vm.clearMockedCalls();
        fresh.approveConversionFallback(address(token),address(0),address(reserve),100);
        assertEq(guard.primaryDirectMarket(address(token)),address(primary));
        vm.prank(address(0xB017)); vm.expectRevert(); guard.recordPrimaryMarket(address(token));
    }

    function testFractionalConversionUsesIdenticalUsdFloorInBothTokenOrders() public pure {
        uint256 amount = uint256(1 ether) / 73;
        // Asset feed has no decimal places. Settlement feed has eight, settlement token six.
        uint256 expected = (amount * 1731 * 1e14 / (1e18 * 99_990_000)) * 9900 / 10_000;
        (uint256 forward,uint160 forwardLimit) = TreasuryPolicyLib.quoteConversionBounds(amount,1731,99_990_000,14,18,100,true);
        (uint256 reverse,uint160 reverseLimit) = TreasuryPolicyLib.quoteConversionBounds(amount,1731,99_990_000,14,18,100,false);
        assertEq(forward,expected);
        assertEq(reverse,expected);
        assertGt(forwardLimit,0);
        assertGt(reverseLimit,forwardLimit);
    }

    function testTwoHopRouteRequiresEnoughIntermediateAndSettlementForTheSource() public {
        _approve();
        TreasuryLimitMockToken middle = new TreasuryLimitMockToken(6);
        ConversionTestVenue last = new ConversionTestVenue(address(middle),address(usdc),100);
        bytes memory path = abi.encodePacked(address(token),uint24(500),address(middle),uint24(100),address(usdc));
        vm.mockCall(address(t),abi.encodeCall(t.conversionPath,(address(token))),abi.encode(path));
        vm.mockCall(address(primary),abi.encodeCall(primary.getPool,(address(token),address(middle),500)),abi.encode(address(primary)));
        vm.mockCall(address(primary),abi.encodeCall(primary.getPool,(address(middle),address(usdc),100)),abi.encode(address(last)));
        vm.mockCall(address(last),abi.encodeWithSignature("slot0()"),abi.encode(uint160(1) << 96,int24(0),uint16(0),uint16(2),uint16(2),uint8(0),true));
        middle.mint(address(primary),1e6-1);
        usdc.mint(address(last),1e6);
        (address chosen,,) = policy.routeForSource(address(t),address(token));
        assertEq(chosen,address(reserve));
        middle.mint(address(primary),1);
        (chosen,,) = policy.routeFor(address(token));
        assertEq(chosen,address(primary));
        vm.mockCall(address(usdc),abi.encodeCall(usdc.balanceOf,(address(last))),abi.encode(1e6-1));
        (chosen,,) = policy.routeFor(address(token));
        assertEq(chosen,address(reserve));
    }

    function testDelayedRotationKeepsBothBackupsLiveAndRestoresPrimary() public {
        _approve();
        ConversionTestVenue nextRoute = new ConversionTestVenue(address(token), address(usdc), 3000);
        usdc.mint(address(nextRoute), 10000e6);
        address nextFeed = address(new TreasuryLimitMockFeed(1995e8));
        policy.scheduleConversionFallbackRotation(address(token), nextFeed, address(nextRoute), 3000, address(0));
        TreasuryConversionFallback book = t.conversionFallback();
        (uint64 id, uint64 executableAt, address feed, address router, uint24 fee,) = book.pendingRotations(address(token));
        assertEq(executableAt, block.timestamp + 48 hours);
        assertEq(feed, nextFeed);
        assertEq(router, address(nextRoute));
        assertEq(fee, 3000);
        vm.warp(executableAt - 1);
        raw.setUpdatedAt(1);
        vm.mockCallRevert(address(primary), abi.encodeWithSignature("factory()"), "unavailable");
        assertEq(t.effectiveConversionFeed(address(token)), address(secondary));
        (router,,) = book.routeFor(address(token));
        assertEq(router, address(reserve));
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        raw.setUpdatedAt(0);
        vm.clearMockedCalls();
        vm.warp(executableAt);
        vm.prank(address(42));
        policy.executeConversionFallbackRotation(address(token), id);
        assertEq(t.effectiveConversionFeed(address(token)), wrapped);
        raw.setUpdatedAt(1);
        vm.mockCallRevert(address(primary), abi.encodeWithSignature("factory()"), "unavailable");
        assertEq(t.effectiveConversionFeed(address(token)), nextFeed);
        t.convertSourceFeeChunk(address(t), address(token), 0.25 ether);
        assertGt(nextRoute.lastMinimum(), 0);
        assertEq(reserve.lastMinimum(), 0);
        raw.setUpdatedAt(0);
        vm.clearMockedCalls();
        (router,,) = book.routeFor(address(token));
        assertEq(router, address(primary));
        assertEq(t.effectiveConversionFeed(address(token)), wrapped);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
    }

    function testOnlySafeCanScheduleAndCancelExactRotation() public {
        address next = address(new TreasuryLimitMockFeed(1995e8));
        vm.expectRevert();
        policy.scheduleConversionFallbackRotation(address(token), next, address(0), 0, address(0));
        _approve();
        vm.prank(address(42));
        vm.expectRevert();
        policy.scheduleConversionFallbackRotation(address(token), next, address(0), 0, address(0));
        policy.scheduleConversionFallbackRotation(address(token), next, address(0), 0, address(0));
        (uint64 id,,,,,) = t.conversionFallback().pendingRotations(address(token));
        vm.expectRevert();
        policy.scheduleConversionFallbackRotation(address(token), next, address(0), 0, address(0));
        vm.prank(address(42));
        vm.expectRevert();
        policy.cancelConversionFallbackRotation(address(token), id);
        policy.cancelConversionFallbackRotation(address(token), id);
        vm.warp(block.timestamp + 48 hours);
        policy.scheduleConversionFallbackRotation(address(token), next, address(0), 0, address(0));
        (uint64 newId,,,,,) = t.conversionFallback().pendingRotations(address(token));
        assertGt(newId, id);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        vm.expectRevert();
        policy.cancelConversionFallbackRotation(address(token), id);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), newId);
    }

    function testRotationRechecksOracleAndMarketBeforeChangingEitherComponent() public {
        _approve();
        TreasuryLimitMockFeed next = new TreasuryLimitMockFeed(2000e8);
        ConversionTestVenue route = new ConversionTestVenue(address(token), address(usdc), 100);
        usdc.mint(address(route), 100e6);
        policy.scheduleConversionFallbackRotation(address(token), address(next), address(route), 100, address(0));
        (uint64 id,uint64 executableAt,,,,) = t.conversionFallback().pendingRotations(address(token));
        vm.warp(executableAt);
        next.setAnswer(1900e8);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        next.setAnswer(2000e8);
        next.setUpdatedAt(1);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        next.setUpdatedAt(0);
        vm.mockCall(address(usdc), abi.encodeCall(usdc.balanceOf,(address(route))), abi.encode(0));
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        (address live,,,address liveRoute,) = t.conversionFallback().backups(address(token));
        assertEq(live, address(secondary));
        assertEq(liveRoute, address(reserve));
        vm.clearMockedCalls();
        policy.executeConversionFallbackRotation(address(token), id);
    }

    function testRotationRejectsPrimaryIdentityAndKeepsOmittedComponent() public {
        _approve();
        vm.expectRevert();
        policy.scheduleConversionFallbackRotation(address(token), address(raw), address(0), 0, address(0));
        vm.expectRevert();
        policy.scheduleConversionFallbackRotation(address(token), address(0), address(primary), 500, address(0));
        address next = address(new TreasuryLimitMockFeed(2000e8));
        vm.expectRevert();
        policy.scheduleConversionFallbackRotation(address(token), next, address(0), 0, address(secondary));
        policy.scheduleConversionFallbackRotation(address(token), next, address(0), 0, address(0));
        (uint64 id,uint64 executableAt,,,,) = t.conversionFallback().pendingRotations(address(token));
        vm.warp(executableAt);
        policy.executeConversionFallbackRotation(address(token), id);
        (address live,,,address liveRoute,) = t.conversionFallback().backups(address(token));
        assertEq(live, next);
        assertEq(liveRoute, address(reserve));
    }

    function testStalenessSequencerAndPriceFloorStayBinding() public {
        _approve();
        raw.setUpdatedAt(block.timestamp - 3601);
        secondary.setUpdatedAt(block.timestamp - 3601);
        vm.expectRevert();
        t.convertFeesToUSDC(address(token));
        secondary.setUpdatedAt(block.timestamp);
        sequencer.set(true, 1);
        vm.expectRevert();
        t.convertFeesToUSDC(address(token));
        sequencer.set(false, block.timestamp - 3599);
        vm.expectRevert();
        t.convertFeesToUSDC(address(token));
        sequencer.set(false, 1);
        raw.setUpdatedAt(block.timestamp);
        primary.setAmountOut(1);
        reserve.setAmountOut(1);
        vm.expectRevert();
        t.convertFeesToUSDC(address(token));
        (uint256 remaining,,) = t.previewFeeConversion(address(token));
        assertEq(remaining, 1 ether);
        assertEq(token.balanceOf(address(t)), 3 ether);
        assertEq(usdc.balanceOf(address(t)), 0);
        assertEq(t.cumulativeUsdcRevenue(address(t)), 0);
        assertEq(token.allowance(address(t), address(primary)), 0);
        assertEq(token.allowance(address(t), address(reserve)), 0);
    }

    function testExecutionFailoverCreditsOneReceiptAndConsumesOneTranche() public {
        _approve();
        primary.setAmountOut(1);
        reserve.setAmountOut(505e6);
        (address quoted,,) = policy.routeForSource(address(t), address(token));
        assertEq(quoted, address(primary));
        assertEq(t.convertSourceFeeChunk(address(t), address(token), 0.25 ether), 505e6);
        assertEq(primary.lastMinimum(), 0);
        assertEq(reserve.lastMinimum(), 495e6);
        assertGt(reserve.lastPriceLimit(), 0);
        assertEq(token.balanceOf(address(primary)), 0);
        assertEq(token.balanceOf(address(reserve)), 0.25 ether);
        assertEq(usdc.balanceOf(address(t)), 505e6);
        assertEq(t.pendingRevenue(address(t), address(token)), 2.75 ether);
        assertEq(t.cumulativeUsdcRevenue(address(t)), 505e6);
        assertEq(t.sourceBountyReserve(address(t)), 505e6 * 5 / 100);
        assertEq(token.allowance(address(t), address(primary)), 0);
        assertEq(token.allowance(address(t), address(reserve)), 0);
        (uint256 remaining,,) = t.previewFeeConversion(address(token));
        assertEq(remaining, 0.75 ether);
        primary.setAmountOut(510e6);
        assertEq(t.convertSourceFeeChunk(address(t), address(token), 0.25 ether), 510e6);
        assertEq(token.balanceOf(address(primary)), 0.25 ether);
        assertEq(token.balanceOf(address(reserve)), 0.25 ether);
        assertEq(t.cumulativeUsdcRevenue(address(t)), 1015e6);
    }

    function testPartialPrimaryExecutionRollsBackBeforeApprovedBackup() public {
        _approve();
        TreasuryPartialFillRouter partialRouter = new TreasuryPartialFillRouter();
        bytes memory selector = abi.encodePacked(TreasuryPartialFillRouter.exactInputSingle.selector);
        vm.etch(address(primary), address(partialRouter).code);
        vm.mockCall(address(primary), abi.encodeCall(primary.factory, ()), abi.encode(address(primary)));
        vm.mockCall(address(primary), abi.encodeCall(primary.getPool, (address(token), address(usdc), 500)), abi.encode(address(primary)));
        vm.expectCallMinGas(address(primary), 0, 600_000, selector);
        reserve.setAmountOut(501e6);
        assertEq(t.convertSourceFeeChunk(address(t), address(token), 0.25 ether), 501e6);
        assertEq(token.balanceOf(address(primary)), 0);
        assertEq(token.balanceOf(address(reserve)), 0.25 ether);
        assertEq(token.allowance(address(t), address(primary)), 0);
        assertEq(usdc.balanceOf(address(t)), 501e6);
        assertEq(t.cumulativeUsdcRevenue(address(t)), 501e6);
    }

    function testLowTransactionGasCannotSelectHealthyBackupAndFullGasCanSettle() public {
        _approve();
        primary.setAmountOut(1);
        (bool ok,) = address(t).call{gas: 750_000}(
            abi.encodeCall(t.convertSourceFeeChunk, (address(t), address(token), 0.25 ether))
        );
        assertFalse(ok);
        assertEq(token.balanceOf(address(reserve)), 0);
        assertEq(t.cumulativeUsdcRevenue(address(t)), 0);
        assertEq(t.convertSourceFeeChunk(address(t), address(token), 0.25 ether), 2000e6);
        assertEq(token.balanceOf(address(reserve)), 0.25 ether);
    }

    function testTwoHopExecutionFailureUsesApprovedDirectMarketAndOriginalFloor() public {
        _approve();
        TreasuryLimitMockToken middle = new TreasuryLimitMockToken(6);
        ConversionTestVenue last = new ConversionTestVenue(address(middle), address(usdc), 100);
        bytes memory path = abi.encodePacked(address(token), uint24(500), address(middle), uint24(100), address(usdc));
        vm.mockCall(address(t), abi.encodeCall(t.conversionPath, (address(token))), abi.encode(path));
        vm.mockCall(address(primary), abi.encodeCall(primary.getPool, (address(token), address(middle), 500)), abi.encode(address(primary)));
        vm.mockCall(address(primary), abi.encodeCall(primary.getPool, (address(middle), address(usdc), 100)), abi.encode(address(last)));
        vm.mockCall(address(last), abi.encodeWithSignature("slot0()"), abi.encode(uint160(1) << 96,int24(0),uint16(0),uint16(2),uint16(2),uint8(0),true));
        middle.mint(address(primary), 1000e6);
        usdc.mint(address(last), 1000e6);
        (address predicted,, bytes memory predictedPath) = policy.routeFor(address(token));
        assertEq(predicted, address(primary));
        assertEq(predictedPath, path);
        bytes memory selector = abi.encodePacked(IFeeSwapRouter.exactInput.selector);
        vm.mockCallRevert(address(primary), selector, bytes("route unavailable"));
        vm.expectCallMinGas(address(primary), 0, 600_000, selector);
        assertEq(t.convertSourceFeeChunk(address(t), address(token), 0.25 ether), 2000e6);
        assertEq(reserve.lastMinimum(), 495e6);
        assertGt(reserve.lastPriceLimit(), 0);
        assertEq(token.allowance(address(t), address(primary)), 0);
        assertEq(token.allowance(address(t), address(reserve)), 0);
    }

    function testArbitrumCompositeIsStillCreatedByItsOwnTreasuryPolicy() public {
        vm.chainId(42161);
        address canonicalUsdc = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
        vm.etch(canonicalUsdc, address(usdc).code);
        Treasury local = new Treasury(canonicalUsdc, address(primary), 1000e6, false, 0);
        TreasuryConversionFallback localPolicy = local.conversionFallback();
        address composite = localPolicy.stableMarketFeed();
        assertEq(composite, vm.computeCreateAddress(address(localPolicy), 1));
        assertGt(composite.code.length, 0);
        assertEq(AggregatorV3Interface(composite).decimals(), 8);
    }

    function testFirstEmergencyApprovalRequiresSustainedOutageAndPublicDelay() public {
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(2000e8);
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(secondary), address(witness));
        raw.setUpdatedAt(1);
        vm.prank(address(9));
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(secondary), address(witness));
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(raw), address(witness));
        address aliasFeed = address(new SequencerCheckedAggregator(address(secondary), address(sequencer), 3600));
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(secondary), aliasFeed);
        secondary.setAnswer(1990e8 - 1);
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(secondary), address(witness));
        secondary.setAnswer(1990e8);
        sequencer.set(true, 1);
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(secondary), address(witness));
        sequencer.set(false, 1);
        policy.scheduleOracleRecovery(address(token), address(secondary), address(witness));
        (uint64 id, uint64 ready,,,,) = policy.pendingRotations(address(token));
        assertEq(ready, block.timestamp + 7 days);
        vm.warp(ready - 1);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        vm.warp(ready);
        vm.prank(address(37));
        policy.executeConversionFallbackRotation(address(token), id);
        assertEq(t.effectiveConversionFeed(address(token)), address(secondary));
        assertEq(t.convertSourceFeeChunk(address(t), address(token), 0.25 ether), 2_000e6);
        assertEq(primary.lastMinimum(), 492525000);
        witness.setAnswer(2050e8);
        vm.expectRevert();
        t.effectiveConversionFeed(address(token));
        witness.setAnswer(2000e8);
        witness.setUpdatedAt(1);
        vm.expectRevert();
        t.effectiveConversionFeed(address(token));
        witness.setUpdatedAt(0);
        raw.setUpdatedAt(0);
        assertEq(t.effectiveConversionFeed(address(token)), wrapped);
    }

    function testRecoveryRechecksOriginFreshnessAndAllowsExactCancellation() public {
        _approve();
        TreasuryLimitMockFeed candidate = new TreasuryLimitMockFeed(2000e8);
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(2000e8);
        raw.setUpdatedAt(1);
        secondary.setUpdatedAt(1);
        policy.scheduleOracleRecovery(address(token), address(candidate), address(witness));
        (uint64 id, uint64 earliest,,,,) = policy.pendingRotations(address(token));
        vm.warp(earliest);
        witness.setUpdatedAt(1);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        witness.setUpdatedAt(0);
        vm.mockCall(address(witness), abi.encodeWithSignature("aggregator()"), abi.encode(address(candidate)));
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        vm.clearMockedCalls();
        vm.expectRevert();
        policy.cancelRecoveredOracle(address(token), id);
        // A new primary publication within the notice remains evidence after it has become stale.
        raw.setUpdatedAt(earliest - 2 hours);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        vm.prank(address(44));
        policy.cancelRecoveredOracle(address(token), id);
        (uint64 cancelled,,,,,) = policy.pendingRotations(address(token));
        assertEq(cancelled, 0);
        assertEq(policy.pendingRecoveryOrigins(address(token)), bytes32(0));
        policy.scheduleOracleRecovery(address(token), address(candidate), address(witness));
        (uint64 next,,,,,) = policy.pendingRotations(address(token));
        vm.prank(address(44));
        vm.expectRevert();
        policy.cancelConversionFallbackRotation(address(token), next);
        policy.cancelConversionFallbackRotation(address(token), next);
        (address unchanged,,,address unchangedRoute,) = policy.backups(address(token));
        assertEq(unchanged, address(secondary));
        assertEq(unchangedRoute, address(reserve));
    }

    function testAnUnusablePriorPairCannotVetoItsRecoveryUsingOnlyOnePrice() public {
        TreasuryLimitMockFeed first = new TreasuryLimitMockFeed(2000e8);
        TreasuryLimitMockFeed originalWitness = new TreasuryLimitMockFeed(2000e8);
        TreasuryLimitMockFeed next = new TreasuryLimitMockFeed(2100e8);
        TreasuryLimitMockFeed nextWitness = new TreasuryLimitMockFeed(2100e8);
        raw.setUpdatedAt(1);
        policy.scheduleOracleRecovery(address(token), address(first), address(originalWitness));
        (uint64 id, uint64 ready,,,,) = policy.pendingRotations(address(token));
        vm.warp(ready);
        policy.executeConversionFallbackRotation(address(token), id);
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(next), address(nextWitness));
        originalWitness.setUpdatedAt(1);
        policy.scheduleOracleRecovery(address(token), address(next), address(nextWitness));
        (id, ready,,,,) = policy.pendingRotations(address(token));
        vm.warp(ready);
        policy.executeConversionFallbackRotation(address(token), id);
        assertEq(t.effectiveConversionFeed(address(token)), address(next));
    }

    function testRecoveryOracleProxyChangeRequiresNewNoticeAndIndependentPricesAtUse() public {
        TreasuryLimitMockFeed candidate = new TreasuryLimitMockFeed(2000e8);
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(2000e8);
        TreasuryLimitMockFeed different = new TreasuryLimitMockFeed(2000e8);
        raw.setUpdatedAt(1);
        policy.scheduleOracleRecovery(address(token), address(candidate), address(witness));
        (uint64 id, uint64 earliest,,,,) = policy.pendingRotations(address(token));
        vm.warp(earliest);
        vm.mockCall(address(witness), abi.encodeWithSignature("aggregator()"), abi.encode(address(different)));
        vm.expectRevert();
        policy.executeConversionFallbackRotation(address(token), id);
        vm.clearMockedCalls();
        policy.executeConversionFallbackRotation(address(token), id);
        vm.mockCall(address(candidate), abi.encodeWithSignature("aggregator()"), abi.encode(address(witness)));
        vm.expectRevert();
        t.effectiveConversionFeed(address(token));
    }

    function testRecoveryAfterLossOfTheEntirePrimaryWrapperAndWithoutLiveBackup() public {
        _checkLostPrimary(false);
    }

    function testRecoveryAfterLossOfBothPrimaryWrapperAndOldBackup() public {
        _checkLostPrimary(true);
    }

    function _checkLostPrimary(bool installed) private {
        if (installed) {
            _approve();
            vm.etch(address(secondary), bytes(""));
        }
        TreasuryLimitMockFeed candidate = new TreasuryLimitMockFeed(2000e8);
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(2000e8);
        address aliasFeed = address(new SequencerCheckedAggregator(address(raw), address(sequencer), 3600));
        vm.etch(wrapped, bytes(""));
        assertEq(policy.sealedPrimaryOrigin(address(token)), address(raw));
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(candidate), aliasFeed);
        sequencer.set(true, 1);
        vm.expectRevert();
        policy.scheduleOracleRecovery(address(token), address(candidate), address(witness));
        sequencer.set(false, 1);
        policy.scheduleOracleRecovery(address(token), address(candidate), address(witness));
        (uint64 id, uint64 earliest,,,,) = policy.pendingRotations(address(token));
        vm.warp(earliest);
        policy.executeConversionFallbackRotation(address(token), id);
        assertEq(t.effectiveConversionFeed(address(token)), address(candidate));
        assertEq(t.convertSourceFeeChunk(address(t), address(token), 0.25 ether), 2_000e6);
        sequencer.set(true, 1);
        vm.expectRevert();
        t.effectiveConversionFeed(address(token));
    }

    function testArbitrumStableRecoverySettlesCappedTrancheWithCostlyHistoricalPrimary() public {
        vm.chainId(42161);
        address canonicalUsdc = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
        address usdt = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;
        vm.etch(canonicalUsdc, address(usdc).code);
        vm.etch(usdt, address(usdc).code);
        ConversionTestVenue venue = new ConversionTestVenue(usdt, canonicalUsdc, 500);
        venue.setAmountOut(100e6);
        Treasury local = new Treasury(canonicalUsdc, address(venue), 1000e6, false, 0);
        address anchor = address(new TreasuryLimitMockFeed(1e8));
        address rawStable = address(new TreasuryLimitMockFeed(1e8));
        address primaryStable = address(new SequencerCheckedAggregator(rawStable, address(sequencer), 3600));
        local.setSwapFeed(canonicalUsdc, address(new SequencerCheckedAggregator(anchor, address(sequencer), 3600)), 100, 3600);
        local.setSwapFeed(usdt, primaryStable, 100, 3600);
        local.setSwapPoolFee(usdt, 500);
        local.setPublicConversion(usdt, 400e6, 1e6, 1 hours);
        local.sealAsset(canonicalUsdc);
        local.sealAsset(usdt);
        local.sealConfiguration();
        vm.etch(primaryStable, address(new ConversionTestSlowHistoricalFeed()).code);
        address candidate = address(new TreasuryLimitMockFeed(1e8));
        address witness = address(new TreasuryLimitMockFeed(1e8));
        TreasuryConversionFallback localPolicy = local.conversionFallback();
        localPolicy.scheduleOracleRecovery(usdt, candidate, witness);
        (uint64 id, uint64 ready,,,,) = localPolicy.pendingRotations(usdt);
        vm.warp(ready);
        localPolicy.executeConversionFallbackRotation(usdt, id);
        TreasuryLimitMockToken(usdt).mint(address(local), 300e6);
        (uint256 available, uint256 minimum,) = local.previewFeeConversion(usdt);
        assertEq(available, 100e6);
        assertEq(minimum, 99e6);
        vm.expectRevert();
        local.convertSourceFeeChunk(address(local), usdt, 100e6 + 1);
        assertEq(local.convertFeesToUSDC(usdt), 100e6);
        assertEq(TreasuryLimitMockToken(usdt).balanceOf(address(local)), 200e6);
        assertEq(local.cumulativeUsdcRevenue(address(local)), 100e6);
    }

    function testSettlementRecoveryUsesTwentyFiveBpsAndKeepsSequencerGrace() public {
        Treasury local = new Treasury(address(usdc), address(primary), 1000e6, false, 0);
        TreasuryLimitMockFeed stableRaw = new TreasuryLimitMockFeed(1e8);
        address stableWrapped = address(new SequencerCheckedAggregator(address(stableRaw), address(sequencer), 3600));
        local.setSwapFeed(address(usdc), stableWrapped, 100, 3600);
        local.sealAsset(address(usdc));
        local.sealConfiguration();
        TreasuryConversionFallback localPolicy = local.conversionFallback();
        TreasuryLimitMockFeed candidate = new TreasuryLimitMockFeed(100250001);
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(1e8);
        stableRaw.setUpdatedAt(1);
        vm.expectRevert();
        localPolicy.scheduleOracleRecovery(address(usdc), address(candidate), address(witness));
        candidate.setAnswer(100250000);
        localPolicy.scheduleOracleRecovery(address(usdc), address(candidate), address(witness));
        (uint64 id, uint64 ready,,,,) = localPolicy.pendingRotations(address(usdc));
        vm.warp(ready);
        sequencer.set(false, ready - 3600);
        vm.expectRevert();
        localPolicy.executeConversionFallbackRotation(address(usdc), id);
        vm.warp(ready + 1);
        localPolicy.executeConversionFallbackRotation(address(usdc), id);
        assertEq(local.effectiveConversionFeed(address(usdc)), address(candidate));
        sequencer.set(true, block.timestamp);
        vm.expectRevert();
        local.effectiveConversionFeed(address(usdc));
    }
}

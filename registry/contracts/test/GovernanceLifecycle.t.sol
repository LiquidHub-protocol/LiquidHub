// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./LiquidHubVaultRegistry.t.sol";

contract LifecycleEngine {
    address public rangeManager;
    address public depositorVoting;
    uint8 public profile;
    constructor(address manager, address voting) { rangeManager=manager; depositorVoting=voting; }
}
contract LifecycleManager is RegistryMockManager {
    address public strategyEngine;
    constructor(address market,address a,address b) RegistryMockManager(market,a,b) {}
    function setEngine(address engine) external { strategyEngine=engine; }
}
contract CostlyFloorStatus {
    uint256 public constant minDepositUSD = 5e8;
    mapping(uint256 => uint256) private _entries;
    function minimumDepositQuote() external view returns (uint256,uint256,uint256,uint256,uint256) {
        uint256 total;
        for (uint256 i; i < 1024; ++i) total += _entries[i];
        return (total == 0 ? 5e18 : 0, 1, 1e8, 1e8, 50e8);
    }
}
contract LifecycleVault is RegistryMockVault {
    address public technicalGovernance;
    address public governanceRegistry;
    address public depositorVoting;
    address public governanceExposureJournal;
    bool public installationSealed=true;
    bool public initialPositionEstablished;
    uint8 public lifecycle;
    bool public activated;
    bool public emergencyDepositsBlocked;
    uint256 public availableUsd8 = 10e8;
    uint256 public minDepositUSD = 5e8;
    uint256 public marketHeadroom = type(uint256).max;
    uint64 public pausedUntil;
    constructor(address manager,address a,address b,address gov,address registry,address voting,address journal)
        RegistryMockVault(manager,a,b) {
        technicalGovernance=gov; governanceRegistry=registry; depositorVoting=voting; governanceExposureJournal=journal;
    }
    function start() external { initialPositionEstablished=true; }
    function setDepositPause(bool emergencyBlock, uint64 until) external {
        emergencyDepositsBlocked = emergencyBlock;
        pausedUntil = until;
    }
    function setMinimum(uint256 value) external { minDepositUSD = value; }
    function setAvailableUsd8(uint256 value) external { availableUsd8 = value; }
    function minimumDepositQuote() external view returns (uint256,uint256,uint256,uint256,uint256) {
        bool open = activated && lifecycle == 0 && !emergencyDepositsBlocked && block.timestamp >= pausedUntil
            && availableUsd8 >= minDepositUSD;
        return (open ? minDepositUSD * 1e10 : 0, 1, 1e8, 1e8, marketHeadroom);
    }
    function setMarketHeadroom(uint256 amount) external { marketHeadroom = amount; }
    function applyGovernanceLifecycle(uint8 action,bytes32) external {
        require(msg.sender==governanceRegistry);
        if(action==0) activated=true;
        else if(action==1) lifecycle=1;
        else { require(totalShares==0); lifecycle=2; }
    }
    function closeForSafety() external { lifecycle=1; LiquidHubVaultRegistry(governanceRegistry).notifySafetyClosure(); }
}

contract GovernanceLifecycleTest is Test {
    LiquidHubVaultRegistry registry;
    address voting;
    address journal;
    address catalogue;
    bytes32 constant MODEL=keccak256("received-exposed-model");
    LifecycleVault[] vaults;
    function setUp() public {
        registry=new LiquidHubVaultRegistry(address(this));
        voting=address(new RegistryMockToken()); journal=address(new RegistryMockToken()); catalogue=address(new RegistryMockToken());
        registry.configureProtocol(voting,catalogue,journal);
    }
    function add(bool start) internal returns (LifecycleVault v) {
        address a=address(new RegistryMockToken()); address b=address(new RegistryMockToken());
        address market=address(new RegistryMockPool(a,b));
        return addOnMarket(start, market, bytes32("UNISWAP_V3"));
    }
    function addOnMarket(bool start, address market, bytes32 venue) internal returns (LifecycleVault v) {
        address a = RegistryMockPool(market).token0();
        address b = RegistryMockPool(market).token1();
        LifecycleManager manager=new LifecycleManager(market,a,b);
        LifecycleEngine engine=new LifecycleEngine(address(manager),voting);
        manager.setEngine(address(engine));
        v=new LifecycleVault(address(manager),a,b,address(this),address(registry),voting,journal);
        manager.setVault(address(v));
        registry.registerBootstrapVault(address(v),address(engine),address(0),MODEL,0,venue,1);
        vaults.push(v);
        assertTrue(v.activated());
        if(start) { v.start(); registry.markPoolStarted(address(v)); }
    }
    function fill(uint256 n) internal { for(uint256 i;i<n;++i) add(true); }
    function testCapacityIntervalIsPerActiveVaultAndIncludesTheExactDeadline() public {
        address first = address(add(true));
        address second = address(add(true));
        address inactive = address(add(false));
        registry.sealProtocolBootstrap();
        vm.expectRevert(LiquidHubVaultRegistry.GovernancePoolState.selector);
        registry.recordCapacityChange(inactive);
        vm.prank(address(0xFACE)); vm.expectRevert(); registry.recordCapacityChange(first);
        assertEq(registry.nextCapacityChangeAt(first), 0);
        registry.recordCapacityChange(first);
        uint64 next = registry.nextCapacityChangeAt(first);
        assertEq(next, vm.getBlockTimestamp() + 30 days);
        vm.warp(next - 1);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.CapacityCooldown.selector, next));
        registry.recordCapacityChange(first);
        registry.recordCapacityChange(second);
        vm.warp(next);
        registry.recordCapacityChange(first);
        assertEq(registry.nextCapacityChangeAt(first), uint256(next) + 30 days);
        assertEq(registry.nextCapacityChangeAt(second), uint256(next) - 1 + 30 days);
    }
    function testBootstrapTwoPoolsAreUsableButCannotBeClosedByVote() public {
        fill(2);
        assertEq(registry.activeVaultCount(),2);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(address(vaults[0]),keccak256("first"));
        assertTrue(registry.isCanonicalActive(address(vaults[0])));
    }
    function testOnlyRealFirstMintCountsAndZeroTvlDoesNotRemoveIt() public {
        LifecycleVault v=add(false);
        assertEq(registry.activeVaultCount(),0);
        vm.expectRevert(LiquidHubVaultRegistry.GovernancePoolState.selector); registry.markPoolStarted(address(v));
        v.start(); registry.markPoolStarted(address(v)); registry.markPoolStarted(address(v));
        v.setTotalShares(0);
        assertEq(registry.activeVaultCount(),1);
    }
    function testReservationsPreventTwoAdoptedDecisionsCrossingFloor() public {
        fill(6);
        bytes32 first=keccak256("first"); bytes32 second=keccak256("second");
        registry.reserveClosure(address(vaults[0]),first);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(address(vaults[1]),second);
        vm.prank(address(0x123)); vm.expectRevert("Ownable: caller is not the owner");
        registry.governanceRetire(address(vaults[0]),first);
        registry.governanceRetire(address(vaults[0]),first);
        assertEq(registry.activeVaultCount(),5); assertEq(vaults[0].lifecycle(),1);
    }
    function testDepositFloorRechecksPermanentPauseAndSafeCanAlwaysReopen() public {
        fill(6);
        bytes32 decision = bytes32("retire");
        vaults[1].setDepositPause(true, 0);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(address(vaults[0]), decision);
        vaults[1].setDepositPause(false, 0);
        registry.reserveClosure(address(vaults[0]), decision);
        vaults[1].setDepositPause(true, 0);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.governanceRetire(address(vaults[0]), decision);
        assertEq(registry.reservedClosures(), 1);
        vaults[1].setDepositPause(false, 0);
        registry.governanceRetire(address(vaults[0]), decision);
        assertEq(registry.activeVaultCount(), 5);
    }

    function testDepositFloorRequiresFiveOtherPoolsWithAtLeastOneMinimumDeposit() public {
        fill(6);
        address target = address(vaults[0]);
        uint256 minimum = vaults[1].minDepositUSD();
        vaults[1].setAvailableUsd8(minimum - 1);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(target, bytes32("retire"));
        vaults[1].setAvailableUsd8(minimum);
        registry.reserveClosure(target, bytes32("retire"));
        vaults[1].setAvailableUsd8(0);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.governanceRetire(target, bytes32("retire"));
        vaults[1].setAvailableUsd8(minimum);
        registry.governanceRetire(target, bytes32("retire"));
        assertEq(registry.activeVaultCount(), 5);
    }

    function testSharedMarketFloorUsesFiveMinimumsAndTheTightestRouteInAnyOrder() public {
        address target = address(add(true));
        address market = address(new RegistryMockPool(address(new RegistryMockToken()), address(new RegistryMockToken())));
        address[5] memory peers;
        for (uint256 i; i < 5; ++i) peers[i] = address(addOnMarket(true, market, bytes32(i+1)));
        uint256 total = 5 * vaults[1].minDepositUSD();
        vaults[1].setMarketHeadroom(total - 1);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.provideClosureFloorPeers(target, peers);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
        vaults[1].setMarketHeadroom(total);
        registry.provideClosureFloorPeers(target, peers);
        registry.reserveClosure(target, bytes32("retire"));
        vaults[5].setMarketHeadroom(total - 1);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.governanceRetire(target, bytes32("retire"));
        // A sixth candidate on a different market provides an independent minimum.
        add(true).setMarketHeadroom(vaults[1].minDepositUSD());
        registry.governanceRetire(target, bytes32("retire"));
        assertEq(registry.activePoolsOnChain(block.chainid), 6);
    }

    function testHfFloorUsesCurrentQuoteOrFiveLocalPeersAndPreservesSafeClosure() public {
        fill(5);
        address target = address(vaults[0]);
        registry.requireHfDepositFloor(target);
        vaults[0].setAvailableUsd8(0);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireHfDepositFloor(target);
        add(true);
        registry.requireHfDepositFloor(target);
        vaults[5].closeForSafety();
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireHfDepositFloor(target);
        vaults[0].closeForSafety();
        assertFalse(registry.isCanonicalActive(target));
    }

    function testFloorCapsBothDeclaredAndPayableEntryTickets() public {
        fill(6);
        address target = address(vaults[0]);
        LifecycleVault peer = vaults[5];
        peer.setAvailableUsd8(50_000e8);
        peer.setMinimum(100e8);
        registry.requireDepositFloor(target);
        peer.setMinimum(100e8 + 1);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
        peer.setMinimum(50_000e8);
        assertTrue(registry.isCanonicalActive(address(peer)));
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
        peer.setMinimum(100e8);
        bytes memory query = abi.encodeCall(LifecycleVault.minimumDepositQuote, ());
        vm.mockCall(address(peer), query, abi.encode(100e18 + 1, 1, 1e8, 1e8, 1000e8));
        registry.requireDepositFloor(target);
        vm.mockCall(address(peer), query, abi.encode(100e18 + 1e16, 1, 1e8, 1e8, 1000e8));
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
    }

    function testSharedFloorPricesBothTokensAcrossDistinctFeedsAndRoundsEveryQueueUp() public {
        address target = address(add(true));
        address market = address(new RegistryMockPool(address(new RegistryMockToken()), address(new RegistryMockToken())));
        address[5] memory peers;
        for (uint256 i; i < 5; ++i) peers[i] = address(addOnMarket(true, market, bytes32(i+1)));
        bytes memory query = abi.encodeCall(LifecycleVault.minimumDepositQuote, ());
        // Each minimum is worth one whole USD8 plus a fraction. Two USD8 per queue must fit.
        for (uint256 i; i < 5; ++i)
            vm.mockCall(peers[i], query, abi.encode(1e10, i % 2, 1e8+1, 1e8+1, 10));
        registry.provideClosureFloorPeers(target, peers);
        vm.mockCall(peers[0], query, abi.encode(1e10, 0, 1e8, 1e8, 9));
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
        // A higher token0 valuation from the last peer also prices the earlier token0 minima.
        vm.mockCall(peers[0], query, abi.encode(1e10, 0, 1e8, 1e8, 10));
        vm.mockCall(peers[4], query, abi.encode(1e10, 1, 2e8+1, 1e8+1, 12));
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
        for (uint256 i; i < 4; ++i)
            vm.mockCall(peers[i], query, abi.encode(1e10, i % 2, 1e8+1, 1e8+1, 12));
        registry.requireDepositFloor(target);
    }

    function testDepositFloorTimedPauseExpiryAndUnopenedSourcesNeverCountEarly() public {
        fill(6);
        add(false);
        bytes32 decision = bytes32("retire");
        registry.reserveClosure(address(vaults[0]), decision);
        uint64 until = uint64(vm.getBlockTimestamp() + 1 hours);
        vaults[1].setDepositPause(false, until);
        vm.warp(until - 1);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.governanceRetire(address(vaults[0]), decision);
        vm.warp(until);
        registry.governanceRetire(address(vaults[0]), decision);
        assertEq(registry.activeVaultCount(), 5);
    }

    function testDepositFloorSkipsExpensivePeerWhenFiveOthersAreOpen() public {
        fill(7);
        address expensive = address(vaults[6]);
        vm.etch(expensive, type(CostlyFloorStatus).runtimeCode);
        (bool withinBudget,) = expensive.staticcall{gas: 2_000_000}(abi.encodeCall(CostlyFloorStatus.minimumDepositQuote, ()));
        assertFalse(withinBudget);
        address target = address(vaults[0]);
        registry.reserveClosure(target, bytes32("retire"));
        registry.governanceRetire(target, bytes32("retire"));
        assertEq(registry.activeVaultCount(), 6);
    }

    function testDepositFloorExplicitPeersCanProveACostlyButUsableMarket() public {
        fill(6);
        address target = address(vaults[0]);
        address[5] memory peers;
        for (uint256 i; i < peers.length; ++i) peers[i] = address(vaults[i + 1]);
        vm.etch(peers[4], type(CostlyFloorStatus).runtimeCode);
        // The automatic scanner cannot afford this cold read.
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
        vm.prank(address(0xCA11));
        registry.provideClosureFloorPeers(target, peers);
        vm.cool(peers[4]);
        registry.requireDepositFloor(target);
        // A subsequent real refusal by the expensive peer still stops the change.
        vm.mockCall(peers[4], abi.encodeCall(CostlyFloorStatus.minimumDepositQuote, ()), abi.encode(uint256(0),uint256(0),uint256(0),uint256(0),uint256(0)));
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(target, bytes32("retire"));
    }

    function testDepositFloorPublicPeersBeyondWindowRespectReservationsAndLiveReads() public {
        fill(6);
        for (uint256 i; i < 16; ++i) add(false);
        address target = address(vaults[0]);
        bytes32 decision = bytes32("retire");
        address[5] memory peers;
        for (uint256 i; i < peers.length; ++i) peers[i] = address(vaults[i + 1]);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(target, decision);
        peers[4] = peers[0];
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.provideClosureFloorPeers(target, peers);
        peers[4] = target;
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.provideClosureFloorPeers(target, peers);
        peers[4] = address(vaults[5]);
        vm.prank(address(0xCA11));
        registry.provideClosureFloorPeers(target, peers);
        vm.mockCallRevert(peers[1], abi.encodeCall(LifecycleVault.minimumDepositQuote, ()), "unavailable");
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(target, decision);
        vm.clearMockedCalls();
        registry.reserveClosure(target, decision);
        address secondTarget = address(add(true));
        peers[0] = target;
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.provideClosureFloorPeers(secondTarget, peers);
        peers[0] = address(vaults[1]);
        registry.provideClosureFloorPeers(secondTarget, peers);
        registry.reserveClosure(secondTarget, bytes32("second"));
        vaults[1].setDepositPause(true, 0);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.governanceRetire(target, decision);
        vaults[1].setDepositPause(false, 0);
        registry.governanceRetire(target, decision);
        registry.governanceRetire(secondTarget, bytes32("second"));
        assertEq(registry.activeVaultCount(), 5);
    }
    function testReleaseCannotReplayAnAdoptedDecision() public {
        fill(6); bytes32 id=keccak256("decision");
        registry.reserveClosure(address(vaults[0]),id); registry.releaseClosure(address(vaults[0]),id);
        vm.expectRevert(LiquidHubVaultRegistry.GovernancePoolState.selector);
        registry.reserveClosure(address(vaults[0]),id);
    }
    function testSafeClosureInvalidatesPendingPermitsWithoutWaitingForGovernance() public {
        fill(7); bytes32 id=keccak256("decision");
        registry.reserveClosure(address(vaults[0]),id);
        uint256 revision=registry.closureRevision();
        vaults[1].closeForSafety(); vaults[1].closeForSafety();
        assertEq(registry.activeVaultCount(),6); assertEq(registry.closureRevision(),revision+1);
        assertEq(registry.reservedClosures(),0);
        vm.expectRevert(LiquidHubVaultRegistry.GovernancePoolState.selector);
        registry.governanceRetire(address(vaults[0]),id);
        // A fresh reservation for the same still-pending decision revalidates
        // the new revision and current floor; the old permit alone failed.
        registry.reserveClosure(address(vaults[0]),id);
        registry.reserveClosure(address(vaults[0]),id);
        assertEq(registry.reservedClosures(),1);
        registry.governanceRetire(address(vaults[0]),id);
        assertEq(registry.activeVaultCount(),5);
    }
    function testConcurrentAdoptionsCanRetryAfterNewPoolWithoutStealingSlots() public {
        fill(6);bytes32 first=keccak256("first");bytes32 second=keccak256("second");
        registry.reserveClosure(address(vaults[0]),first);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(address(vaults[1]),second);
        add(true);assertEq(registry.activeVaultCount(),7);
        registry.reserveClosure(address(vaults[1]),second);
        assertEq(registry.reservedClosures(),2);
        registry.reserveClosure(address(vaults[0]),first);assertEq(registry.reservedClosures(),2);
        registry.governanceRetire(address(vaults[0]),first);
        registry.governanceRetire(address(vaults[1]),second);
        assertEq(registry.activeVaultCount(),5);assertEq(registry.reservedClosures(),0);
        add(true);
        vm.expectRevert(LiquidHubVaultRegistry.GovernancePoolState.selector);
        registry.reserveClosure(address(vaults[2]),first);
    }
    function testSafeInvalidationWaitsForCapacityThenRevalidatesExactDecision() public {
        fill(6);bytes32 first=keccak256("first");bytes32 second=keccak256("other");
        registry.reserveClosure(address(vaults[0]),first);
        vaults[1].closeForSafety();assertEq(registry.activeVaultCount(),5);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(address(vaults[0]),first);
        add(true);registry.reserveClosure(address(vaults[2]),second);
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(address(vaults[0]),first);
        add(true);registry.reserveClosure(address(vaults[0]),first);
        registry.governanceRetire(address(vaults[0]),first);assertEq(registry.reservedClosures(),1);
        registry.governanceRetire(address(vaults[2]),second);assertEq(registry.activeVaultCount(),5);
    }
    function testSafetyCloseWorksAtTwoAndFinalizationIsPublicOnlyAfterSharesExit() public {
        fill(2); vaults[0].setTotalShares(4); vaults[0].closeForSafety();
        assertEq(registry.activeVaultCount(),1);
        vm.expectRevert(); registry.governanceFinalizeRetired(address(vaults[0]));
        vaults[0].setTotalShares(0);
        vm.prank(address(0x123)); registry.governanceFinalizeRetired(address(vaults[0]));
        assertEq(vaults[0].lifecycle(),2);
        vaults[1].closeForSafety(); assertTrue(registry.noInvestableSources());
    }
    function testConfiguredRegistryRejectsLegacyBypassAndIdentityChanges() public {
        LifecycleVault v=add(true);
        vm.expectRevert(LiquidHubVaultRegistry.ProtocolConfiguration.selector);
        registry.setVaultActive(address(v),false);
        vm.expectRevert(LiquidHubVaultRegistry.ProtocolConfiguration.selector);
        registry.registerVault(address(v),bytes32("UNISWAP_V3"),bytes32("EXPOSED"),1);
        vm.expectRevert(LiquidHubVaultRegistry.ProtocolConfiguration.selector);
        registry.transferOwnership(address(0x123));
        vm.expectRevert(LiquidHubVaultRegistry.ProtocolConfiguration.selector);
        registry.updateVaultMetadata(address(v),bytes32("UNISWAP_V3"),bytes32("STABLE"),1);
    }
    function testFuzzReservationsNeverAdmitBelowFive(uint8 extra) public {
        uint256 count=5+bound(uint256(extra),0,5); fill(count);
        for(uint256 i;i<count-5;++i) registry.reserveClosure(address(vaults[i]),bytes32(i+1));
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveClosure(address(vaults[count-5]),keccak256("too-many"));
        for(uint256 i;i<count-5;++i) registry.governanceRetire(address(vaults[i]),bytes32(i+1));
        assertEq(registry.activeVaultCount(),5);
    }
}

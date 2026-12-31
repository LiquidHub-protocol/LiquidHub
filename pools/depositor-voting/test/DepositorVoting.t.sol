// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import "../src/DepositorVoting.sol";

contract VotingRegistryMock {
    mapping(bytes32 => bool) private entries;
    mapping(address => VotingTargetMock) private engines;

    function admit(address vault, address engine, address hedge, bytes32 model) external {
        entries[keccak256(abi.encode(vault, engine, hedge, model))] = true;
        engines[vault] = VotingTargetMock(engine);
    }

    function requireHfDepositFloor(address vault) external view {
        VotingTargetMock engine = engines[vault];
        require(engine.checkpointRevision() == engine.depositorConfigurationRevision(), "stale floor quote");
    }

    function isDepositorVotingPool(address vault, address engine, address hedge, bytes32 model)
        external
        view
        returns (bool)
    {
        return entries[keccak256(abi.encode(vault, engine, hedge, model))];
    }
}

contract VotingVaultMock {
    DepositorVoting public depositorVoting;
    uint256 public totalShares;
    address public treasuryAddress = address(0x31);
    address public botModule = address(0x32);
    address public feeRebate = address(0x33);
    mapping(address => uint256) public shares;

    constructor(DepositorVoting voting) {
        depositorVoting = voting;
    }

    function setShares(address wallet, uint256 balance) external {
        totalShares = totalShares - shares[wallet] + balance;
        shares[wallet] = balance;
        depositorVoting.recordShares(wallet, balance);
    }

    function setUntrackedShares(uint256 balance) external {
        totalShares = balance;
    }
}

contract VotingTargetMock {
    address public depositorVoting;
    address public owner;
    address public rangeManager = address(0x34);
    address public hedgeManager;
    uint8 public profile;
    uint256 public depositorConfigurationRevision = 1;
    uint256 public checkpointRevision;
    uint32[5] public values = [uint32(300), 14400, 2000, 4000, 5000];
    bool public failInvalidation;

    constructor(address voting, address vault, address hedge, bool dn) {
        depositorVoting = voting;
        owner = vault;
        hedgeManager = hedge;
        profile = dn ? 1 : 0;
    }

    function setFailInvalidation(bool value) external {
        failInvalidation = value;
    }

    function checkpointMarketState() external {
        require(msg.sender == depositorVoting, "unexpected caller");
        checkpointRevision = depositorConfigurationRevision;
    }

    function forceRevision() external {
        ++depositorConfigurationRevision;
    }

    function depositorHfTargetCompatible(uint32) external pure returns (bool) {
        return true;
    }

    function depositorParameter(uint8 parameter)
        external
        view
        returns (uint32 current, uint32 minimum, uint32 maximum, uint32 step)
    {
        require(parameter <= 4, "parameter");
        current = values[parameter];
        if (parameter == 0) return (current, 200, 500, 50);
        if (parameter == 1) return (current, 7200, 28800, 7200);
        if (parameter == 2) return (current, 1000, 2500, 500);
        if (parameter == 3) return (current, 2000, 4000, 500);
        return (current, 3000, 9000, 1000);
    }

    function applyDepositorParameter(uint8 parameter, uint32 value, uint256 revision) external {
        require(msg.sender == depositorVoting && revision == depositorConfigurationRevision, "authority/revision");
        if (parameter == 4) require(this.depositorHfTargetCompatible(value), "unsafe target");
        values[parameter] = value;
        ++depositorConfigurationRevision;
    }

    function invalidateDepositorDecision(uint256 revision) external {
        require(
            !failInvalidation && msg.sender == depositorVoting && revision == depositorConfigurationRevision,
            "invalidate"
        );
        ++depositorConfigurationRevision;
    }
}

abstract contract DepositorVotingFixture is Test {
    VotingRegistryMock internal registry;
    DepositorVoting internal voting;
    VotingVaultMock internal vault;
    VotingTargetMock internal engine;
    address internal alice = address(0xa11ce);
    address internal bob = address(0xb0b);
    address internal carol = address(0xca401);
    bytes32 internal model = keccak256("EXPOSED-V3-received-model");

    function setUp() public {
        vm.warp(1_000_000);
        registry = new VotingRegistryMock();
        voting = new DepositorVoting(address(registry));
        vault = new VotingVaultMock(voting);
        engine = new VotingTargetMock(address(voting), address(vault), address(0), false);
        registry.admit(address(vault), address(engine), address(0), model);
        voting.registerPool(address(vault), address(engine), address(0), model);
    }

}

contract DepositorVotingTest is DepositorVotingFixture {
    function _mature(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            vault.setShares(address(uint160(1000 + i)), 1);
        }
        vm.warp(vm.getBlockTimestamp() + 7 days);
        if (n != 0) voting.processMaturities(address(vault), n > 256 ? 256 : n);
    }

    function _three() internal {
        vault.setShares(alice, 1);
        vault.setShares(bob, 1e30);
        vault.setShares(carol, 100);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        voting.processMaturities(address(vault), 3);
    }

    function _propose() internal returns (uint256) {
        vm.prank(alice);
        return voting.propose(address(vault), 0, 350, keccak256("proposal"));
    }

    function _accepted() internal returns (uint256 id) {
        _three();
        id = _propose();
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.warp(p.endsAt);
        voting.finalize(id);
    }

    function testStrategyAndFloorFailuresLeaveAcceptedVoteRetryable() public {
        uint256 id = _accepted();
        vm.warp(voting.getProposal(id).executableAt);
        vm.mockCallRevert(address(engine), abi.encodeCall(engine.checkpointMarketState, ()), bytes("market unavailable"));
        vm.expectRevert(bytes("market unavailable"));
        voting.execute(id);
        vm.clearMockedCalls();
        vm.mockCallRevert(address(registry), abi.encodeCall(registry.requireHfDepositFloor, (address(vault))), bytes("floor unavailable"));
        vm.expectRevert(bytes("floor unavailable"));
        voting.execute(id);
        assertEq(engine.values(0), 300);
        assertEq(engine.depositorConfigurationRevision(), 1);
        assertEq(engine.checkpointRevision(), 0);
        assertEq(voting.lastParameterExecution(address(vault), 0), 0);
        assertEq(voting.pendingProposal(address(vault)), id);
        assertEq(uint8(voting.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Accepted));
        vm.clearMockedCalls();
        voting.execute(id);
        assertEq(engine.values(0), 350);
        assertEq(engine.checkpointRevision(), 2);
    }

    function testVotingDoesNotLockWithdrawalsOrGiveASecondVoteOnReentry() public {
        _three();
        uint256 id = _propose();
        vm.warp(voting.getProposal(id).startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vault.setShares(alice, 0);
        assertEq(voting.getProposal(id).forVotes, 1);
        vault.setShares(alice, 1);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.AlreadyVoted.selector);
        voting.vote(id, DepositorVoting.Choice.For);

        vault.setShares(bob, 0);
        vm.prank(bob);
        vm.expectRevert(DepositorVoting.NotEligible.selector);
        voting.vote(id, DepositorVoting.Choice.Against);
        vault.setShares(bob, 1);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.Against);
        assertEq(voting.getProposal(id).againstVotes, 1);
    }

    function testRegisterRequiresCanonicalRegistryAndExactModel() public {
        VotingVaultMock other = new VotingVaultMock(voting);
        VotingTargetMock otherEngine = new VotingTargetMock(address(voting), address(other), address(0), false);
        vm.expectRevert(DepositorVoting.InvalidPool.selector);
        voting.registerPool(address(other), address(otherEngine), address(0), model);
        registry.admit(address(other), address(otherEngine), address(0), model);
        vm.expectRevert(DepositorVoting.InvalidPool.selector);
        voting.registerPool(address(other), address(otherEngine), address(0), keccak256("alias"));
        voting.registerPool(address(other), address(otherEngine), address(0), model);
        vm.expectRevert(DepositorVoting.InvalidPool.selector);
        voting.registerPool(address(other), address(otherEngine), address(0), model);
    }

    function testRegisterCannotBackfillAlreadyInvestedPosition() public {
        VotingVaultMock other = new VotingVaultMock(voting);
        VotingTargetMock target = new VotingTargetMock(address(voting), address(other), address(0), false);
        registry.admit(address(other), address(target), address(0), model);
        other.setUntrackedShares(1);
        vm.expectRevert(DepositorVoting.InvalidPool.selector);
        voting.registerPool(address(other), address(target), address(0), model);
    }

    function testRegisterChecksVaultEngineBindingAndProfile() public {
        VotingVaultMock other = new VotingVaultMock(voting);
        VotingTargetMock target = new VotingTargetMock(address(voting), address(vault), address(0), false);
        registry.admit(address(other), address(target), address(0), model);
        vm.expectRevert(DepositorVoting.InvalidPool.selector);
        voting.registerPool(address(other), address(target), address(0), model);
    }

    function testOnlyAuthenticatedVaultWritesJournal() public {
        vm.expectRevert(DepositorVoting.Unauthorized.selector);
        voting.recordShares(alice, 1);
        vm.expectRevert(DepositorVoting.InvalidPool.selector);
        vault.setShares(address(0xdead), 1);
        vm.expectRevert(DepositorVoting.InvalidPool.selector);
        vault.setShares(address(vault), 1);
    }

    function testPendingDepositAndZeroSharesHaveNoVoice() public {
        vm.expectRevert(DepositorVoting.InvalidPool.selector);
        voting.propose(address(vault), 0, 350, bytes32(0));
        vault.setShares(alice, 1);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.NotEligible.selector);
        voting.propose(address(vault), 0, 350, bytes32(0));
    }

    function testSevenDaysExactAndDueQueueCatchupMandatory() public {
        vault.setShares(alice, 1);
        vault.setShares(bob, 1);
        vault.setShares(carol, 1);
        vm.warp(vm.getBlockTimestamp() + 7 days - 1);
        assertEq(voting.processMaturities(address(vault), 1), 0);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.NotEligible.selector);
        voting.propose(address(vault), 0, 350, bytes32(0));
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.MaturitiesPending.selector, 0));
        voting.propose(address(vault), 0, 350, bytes32(0));
        voting.processMaturities(address(vault), 3);
        uint256 id = _propose();
        assertEq(voting.getProposal(id).electorate, 3);
    }

    function testWithdrawalAndRedepositInvalidateOldQueueGeneration() public {
        vault.setShares(alice, 1);
        vault.setShares(bob, 1);
        vault.setShares(carol, 1);
        vm.warp(vm.getBlockTimestamp() + 6 days);
        vault.setShares(alice, 0);
        vault.setShares(alice, 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(voting.processMaturities(address(vault), 10), 3);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.NotEligible.selector);
        voting.propose(address(vault), 0, 350, bytes32(0));
        vm.warp(vm.getBlockTimestamp() + 6 days);
        voting.processMaturities(address(vault), 10);
        _propose();
    }

    function testPositiveBalanceChangesDoNotResetMaturity() public {
        vault.setShares(alice, 1);
        vault.setShares(bob, 1);
        vault.setShares(carol, 1);
        vm.warp(vm.getBlockTimestamp() + 6 days);
        vault.setShares(alice, 1e30);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        voting.processMaturities(address(vault), 10);
        _propose();
    }

    function testQueueIsPaginatedAndCanceledEntriesNeverBlockNext() public {
        _mature(257);
        (uint256 cursor, uint256 length,) = voting.maturityQueue(address(vault));
        assertEq(cursor, 256);
        assertEq(length, 257);
        vm.prank(address(1000));
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.MaturitiesPending.selector, 256));
        voting.propose(address(vault), 0, 350, bytes32(0));
        voting.processMaturities(address(vault), 1);
        vm.prank(address(1000));
        uint256 id = voting.propose(address(vault), 0, 350, bytes32(0));
        assertEq(voting.getProposal(id).electorate, 257);
    }

    function testBatchBoundRejectsZeroAndExcess() public {
        vm.expectRevert(DepositorVoting.InvalidBatch.selector);
        voting.processMaturities(address(vault), 0);
        vm.expectRevert(DepositorVoting.InvalidBatch.selector);
        voting.processMaturities(address(vault), 257);
    }

    function testSnapshotDoesNotChangeAfterNewDepositsAndWithdrawals() public {
        _three();
        uint256 id = _propose();
        uint64 snapshot = voting.getProposal(id).snapshot;
        vault.setShares(alice, 0);
        vault.setShares(address(0xd00d), 999);
        assertTrue(voting.eligibleAt(id, alice));
        assertFalse(voting.eligibleAt(id, address(0xd00d)));
        (uint256 oldBalance,) = voting.historicalShares(address(vault), alice, snapshot);
        assertEq(oldBalance, 1);
        assertEq(voting.getProposal(id).electorate, 3);
        vm.warp(voting.getProposal(id).startsAt);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.NotEligible.selector);
        voting.vote(id, DepositorVoting.Choice.For);
    }

    function testOneVoteIndependentOfBalanceAndNoDoubleVote() public {
        _three();
        uint256 id = _propose();
        vm.warp(voting.getProposal(id).startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.Against);
        assertEq(voting.getProposal(id).forVotes, 1);
        assertEq(voting.getProposal(id).againstVotes, 1);
        vm.prank(bob);
        vm.expectRevert(DepositorVoting.AlreadyVoted.selector);
        voting.vote(id, DepositorVoting.Choice.For);
        vault.setShares(alice, 0);
        assertEq(voting.getProposal(id).forVotes, 1);
    }

    function testVotingCalendarUsesFixedBoundaries() public {
        _three();
        uint256 id = _propose();
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        assertEq(p.startsAt, vm.getBlockTimestamp() + 1 days);
        assertEq(p.endsAt, p.startsAt + 7 days);
        assertEq(p.executableAt, p.endsAt + 3 days);
        assertEq(p.expiresAt, p.executableAt + 14 days);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.NotVoting.selector);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.warp(p.endsAt);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.NotVoting.selector);
        voting.vote(id, DepositorVoting.Choice.For);
    }

    function testAbstentionsDoNotFillQuorum() public {
        _three();
        uint256 id = _propose();
        vm.warp(voting.getProposal(id).startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.Abstain);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.Abstain);
        vm.warp(voting.getProposal(id).endsAt);
        assertEq(uint8(voting.finalize(id)), uint8(DepositorVoting.Outcome.NoQuorum));
        assertEq(voting.pendingProposal(address(vault)), 0);
    }

    function testTieRequiresSevenDayReproposalDelay() public {
        vault.setShares(address(4000), 1);
        _three();
        voting.processMaturities(address(vault), 1);
        uint256 id = _propose();
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(address(4000));
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.warp(p.endsAt);
        assertEq(uint8(voting.finalize(id)), uint8(DepositorVoting.Outcome.Tie));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector, p.endsAt + 7 days));
        voting.propose(address(vault), 0, 350, bytes32(0));
        vm.warp(p.endsAt + 7 days);
        _propose();
    }

    function testRejectedValueCannotUseTextAliasToBypassCooldown() public {
        _three();
        uint256 id = _propose();
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.warp(p.endsAt);
        voting.finalize(id);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector, p.endsAt + 7 days));
        voting.propose(address(vault), 0, 350, keccak256("another text"));
        vm.prank(alice);
        voting.propose(address(vault), 0, 400, bytes32(0));
    }

    function testPendingValueCannotReserveWaitingSlotAcrossAuthorsOrDossiers() public {
        _three();
        uint256 active = _propose();
        vm.startPrank(bob);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.PendingProposal.selector, active));
        voting.propose(address(vault), 0, 350, keccak256("different dossier"));
        assertEq(voting.queuedSetting(address(vault), 0), 0);
        uint256 alternative = voting.propose(address(vault), 0, 400, bytes32(0));
        vm.stopPrank();

        DepositorVoting.Proposal memory p = voting.getProposal(active);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(active, DepositorVoting.Choice.Against);
        vm.prank(bob);
        voting.vote(active, DepositorVoting.Choice.Against);
        vm.prank(carol);
        voting.vote(active, DepositorVoting.Choice.For);
        vm.warp(p.endsAt);
        voting.release(address(vault));
        assertEq(voting.pendingProposal(address(vault)), alternative);
    }

    function testAdoptedValueCannotBeDuplicatedWhileAwaitingExecution() public {
        uint256 active = _accepted();
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.PendingProposal.selector, active));
        voting.propose(address(vault), 0, 350, bytes32(0));
        assertEq(voting.queuedAuthor(address(vault), carol), 0);
    }

    function testReadyRequestsOpenInOrderWithFreshSnapshotsAndOneActiveVote() public {
        _three();
        uint256 first = _propose();
        vm.prank(bob);
        uint256 second = voting.propose(address(vault), 2, 2500, bytes32(0));
        vm.prank(carol);
        uint256 third = voting.propose(address(vault), 3, 3500, bytes32(0));
        assertEq(voting.getProposal(second).startsAt, 0);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.PendingProposal.selector,second));
        voting.propose(address(vault), 1, 7200, bytes32(0));
        vm.warp(voting.getProposal(first).endsAt);
        voting.finalize(first);
        // A new arrival cannot jump ahead of already waiting settings.
        vm.prank(alice);
        voting.propose(address(vault), 1, 7200, bytes32(0));
        assertEq(voting.pendingProposal(address(vault)), second);
        assertEq(voting.getProposal(second).startsAt, block.timestamp + 1 days);
        assertGt(voting.getProposal(second).snapshot, voting.getProposal(first).snapshot);
        vm.warp(voting.getProposal(second).endsAt);
        voting.release(address(vault));
        assertEq(voting.pendingProposal(address(vault)), third);
    }

    function testWaitingRequestReleasedByAuthorWithdrawalOrExit() public {
        _three();
        _propose();
        vm.prank(bob);
        uint256 second = voting.propose(address(vault), 2, 2500, bytes32(0));
        vm.prank(carol);
        vm.expectRevert(DepositorVoting.Unauthorized.selector);
        voting.withdrawQueued(second);
        vm.prank(bob);
        voting.withdrawQueued(second);
        assertEq(voting.queuedSetting(address(vault), 2), 0);
        vm.prank(bob);
        second = voting.propose(address(vault), 2, 2500, bytes32(0));
        vault.setShares(bob, 0);
        assertEq(uint8(voting.getProposal(second).outcome), uint8(DepositorVoting.Outcome.Invalidated));
        assertEq(voting.queuedAuthor(address(vault), bob), 0);
    }

    function testInvalidGridAndNoChangeAndStandardHfRejected() public {
        _three();
        uint32[4] memory invalid = [uint32(199), 501, 225, 300];
        for (uint256 i; i < invalid.length; ++i) {
            vm.prank(alice);
            vm.expectRevert(DepositorVoting.InvalidValue.selector);
            voting.propose(address(vault), 0, invalid[i], bytes32(0));
        }
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.InvalidParameter.selector);
        voting.propose(address(vault), 4, 3000, bytes32(0));
    }

    function testPublicExecutionNeedsNoFounderOrSafe() public {
        uint256 id = _accepted();
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector, p.executableAt));
        voting.execute(id);
        vm.warp(p.executableAt);
        vm.prank(address(0xbad));
        voting.execute(id);
        assertEq(engine.values(0), 350);
        assertEq(engine.depositorConfigurationRevision(), 2);
        assertEq(voting.lastParameterExecution(address(vault), 0), block.timestamp);
        assertEq(uint8(voting.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Executed));
        vm.expectRevert(DepositorVoting.InvalidState.selector);
        voting.execute(id);
    }

    function testDelayedFinalizationDoesNotExtendNoticeOrExpiry() public {
        _three();
        uint256 id = _propose();
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.warp(p.executableAt + 1 days);
        voting.execute(id);
        assertEq(voting.getProposal(id).expiresAt, p.expiresAt);
    }

    function testExpiryExclusiveBoundaryReleasesWithoutBot() public {
        uint256 id = _accepted();
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.expiresAt);
        vm.expectRevert(DepositorVoting.InvalidState.selector);
        voting.execute(id);
        uint256 next = _propose();
        assertEq(next, id + 1);
        assertEq(uint8(voting.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Expired));
        assertEq(engine.values(0), 300);
        assertEq(voting.lastParameterExecution(address(vault), 0), 0);
    }

    function testStaleRevisionCanBePubliclyInvalidatedWithoutDifferentExecution() public {
        uint256 id = _accepted();
        engine.forceRevision();
        vm.warp(voting.getProposal(id).executableAt);
        vm.expectRevert(DepositorVoting.StaleRevision.selector);
        voting.execute(id);
        voting.invalidate(id);
        assertEq(voting.pendingProposal(address(vault)), 0);
        assertEq(engine.values(0), 300);
        assertEq(voting.lastParameterExecution(address(vault), 0), 0);
    }

    function testValidVoteCannotBeCanceledByCompanyOrKeeper() public {
        uint256 id = _accepted();
        vm.expectRevert(DepositorVoting.InvalidState.selector);
        voting.invalidate(id);
    }

    function testLastUserExitInvalidatesRatherThanReconfiguresEmptyPool() public {
        uint256 id = _accepted();
        vault.setShares(alice, 0);
        vault.setShares(bob, 0);
        vault.setShares(carol, 0);
        vault.setShares(address(0x4242), 10);
        assertEq(voting.pendingProposal(address(vault)), 0);
        vm.warp(voting.getProposal(id).executableAt);
        vm.expectRevert(DepositorVoting.InvalidState.selector);
        voting.execute(id);
        assertEq(uint8(voting.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Invalidated));
    }

    function testSingleEligibleWalletCannotOpenVote() public {
        vault.setShares(alice, 1);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        voting.processMaturities(address(vault), 1);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.NotEligible.selector);
        voting.propose(address(vault), 0, 350, bytes32(0));
        assertEq(voting.pendingProposal(address(vault)), 0);
    }

    function testDnHfExecutionInvalidatesEngineAndIsAtomic() public {
        VotingVaultMock dnVault = new VotingVaultMock(voting);
        VotingTargetMock hedge = new VotingTargetMock(address(voting), address(dnVault), address(0), true);
        VotingTargetMock dnEngine = new VotingTargetMock(address(voting), address(dnVault), address(hedge), true);
        registry.admit(address(dnVault), address(dnEngine), address(hedge), model);
        voting.registerPool(address(dnVault), address(dnEngine), address(hedge), model);
        dnVault.setShares(alice, 1);
        dnVault.setShares(bob, 1);
        dnVault.setShares(carol, 1);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        voting.processMaturities(address(dnVault), 3);
        vm.prank(alice);
        uint256 id = voting.propose(address(dnVault), 4, 3000, bytes32(0));
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.warp(p.executableAt);
        dnEngine.setFailInvalidation(true);
        vm.expectRevert(bytes("invalidate"));
        voting.execute(id);
        assertEq(hedge.values(4), 5000);
        assertEq(voting.lastParameterExecution(address(dnVault), 4), 0);
        assertEq(hedge.depositorConfigurationRevision(), 1);
        assertEq(voting.pendingProposal(address(dnVault)), id);
        dnEngine.setFailInvalidation(false);
        voting.execute(id);
        assertEq(hedge.values(4), 3000);
        assertEq(hedge.depositorConfigurationRevision(), 2);
        assertEq(dnEngine.depositorConfigurationRevision(), 2);
        assertEq(voting.lastParameterExecution(address(dnVault), 4), block.timestamp);
    }

    function _applyFirstParameter() internal returns (uint64 appliedAt) {
        uint256 id = _accepted();
        vm.warp(voting.getProposal(id).executableAt);
        voting.execute(id);
        return uint64(block.timestamp);
    }

    function testParameterCooldownAllowsProposalAtDay19AndApplicationAtDay30() public {
        uint64 appliedAt = _applyFirstParameter();
        (uint64 last, uint64 proposeAt, uint64 applyAt) = voting.parameterCooldown(address(vault), 0);
        assertEq(last, appliedAt);
        assertEq(proposeAt, appliedAt + 19 days);
        assertEq(applyAt, appliedAt + 30 days);
        vm.warp(proposeAt - 1);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector, proposeAt));
        vm.prank(bob);
        voting.propose(address(vault), 0, 400, keccak256("different author and value"));
        vm.warp(proposeAt);
        vm.prank(alice);
        uint256 id = voting.propose(address(vault), 0, 400, bytes32(0));
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        assertEq(p.executableAt, applyAt);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.warp(p.endsAt);
        voting.finalize(id);
        vm.warp(applyAt - 1);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector, applyAt));
        voting.execute(id);
        vm.warp(applyAt);
        voting.execute(id);
        assertEq(engine.values(0), 400);
        assertEq(voting.lastParameterExecution(address(vault), 0), applyAt);
        (, proposeAt, applyAt) = voting.parameterCooldown(address(vault), 0);
        assertEq(proposeAt, block.timestamp + 19 days);
        assertEq(applyAt, block.timestamp + 30 days);
    }

    function testCooldownStartsAtActualDelayedExecutionAndOtherSettingsStayAvailable() public {
        uint256 id = _accepted();
        uint64 appliedAt = voting.getProposal(id).executableAt + 5 days;
        vm.warp(appliedAt);
        voting.execute(id);
        (uint64 last, uint64 proposeAt, uint64 applyAt) = voting.parameterCooldown(address(vault), 0);
        assertEq(last, appliedAt);
        assertEq(proposeAt, appliedAt + 19 days);
        assertEq(applyAt, appliedAt + 30 days);
        (last, proposeAt, applyAt) = voting.parameterCooldown(address(vault), 1);
        assertEq(last, 0);
        assertEq(proposeAt, 0);
        assertEq(applyAt, 0);
        vm.prank(alice);
        voting.propose(address(vault), 1, 7200, bytes32(0));
    }

    function testOtherPoolHasIndependentParameterCooldown() public {
        _applyFirstParameter();
        VotingVaultMock other = new VotingVaultMock(voting);
        VotingTargetMock target = new VotingTargetMock(address(voting), address(other), address(0), false);
        registry.admit(address(other), address(target), address(0), model);
        voting.registerPool(address(other), address(target), address(0), model);
        other.setShares(alice, 1);
        other.setShares(bob, 1);
        other.setShares(carol, 1);
        vm.warp(block.timestamp + 7 days);
        voting.processMaturities(address(other), 3);
        vm.prank(alice);
        voting.propose(address(other), 0, 350, bytes32(0));
        assertEq(voting.lastParameterExecution(address(other), 0), 0);
    }

    function testFuzzEveryAttemptBeforeDay19IsRejected(uint32 elapsed) public {
        uint64 appliedAt = _applyFirstParameter();
        elapsed = uint32(bound(elapsed, 0, 19 days - 1));
        vm.warp(appliedAt + elapsed);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector, appliedAt + 19 days));
        vm.prank(alice);
        voting.propose(address(vault), 0, 400, bytes32(0));
    }

    function testRejectedVoteDoesNotRestartSuccessfulExecutionClock() public {
        uint64 appliedAt = _applyFirstParameter();
        vm.warp(appliedAt + 19 days);
        vm.prank(alice);
        uint256 id = voting.propose(address(vault), 0, 400, bytes32(0));
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.warp(p.endsAt);
        voting.finalize(id);
        assertEq(voting.lastParameterExecution(address(vault), 0), appliedAt);
        // A different value is eligible now; a failed vote cannot start a new 19-day lock.
        vm.prank(alice);
        voting.propose(address(vault), 0, 450, bytes32(0));
    }

    function testExpiredVoteDoesNotRestartSuccessfulExecutionClock() public {
        uint64 appliedAt = _applyFirstParameter();
        vm.warp(appliedAt + 19 days);
        vm.prank(alice);
        uint256 id = voting.propose(address(vault), 0, 400, bytes32(0));
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.warp(p.expiresAt);
        vm.prank(alice);
        voting.propose(address(vault), 0, 450, bytes32(0));
        assertEq(uint8(voting.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Expired));
        assertEq(voting.lastParameterExecution(address(vault), 0), appliedAt);
    }

    function testFuzzQuorum(uint64 n) public view {
        uint256 q = voting.quorum(n);
        assertGe(q, 3);
        assertGe(q * 100, uint256(n) * 30);
        if (q > 3) assertLt((q - 1) * 100, uint256(n) * 30);
    }

    function testFuzzAFullWithdrawalAlwaysRestartsAge(uint32 elapsed) public {
        elapsed = uint32(bound(elapsed, 0, 90 days));
        vault.setShares(alice, 1);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        voting.processMaturities(address(vault), 1);
        vault.setShares(alice, 0);
        vm.warp(vm.getBlockTimestamp() + elapsed);
        vault.setShares(alice, 1);
        vm.prank(alice);
        vm.expectRevert(DepositorVoting.NotEligible.selector);
        voting.propose(address(vault), 0, 350, bytes32(0));
    }

    function testTechnicalAddressesNeverAcquireVotesOrElectorateWeight() public {
        address[9] memory excluded = [
            address(vault),
            address(engine),
            address(voting),
            address(registry),
            address(0xdead),
            engine.rangeManager(),
            vault.treasuryAddress(),
            vault.botModule(),
            vault.feeRebate()
        ];
        for (uint256 i; i < excluded.length; ++i) {
            vm.expectRevert();
            vault.setShares(excluded[i], 100);
            assertEq(vault.shares(excluded[i]), 0);
        }
    }
}

contract DepositorHfQueueTest is DepositorVotingFixture {
    function _acceptedDnWithQueuedEngineVote()
        internal returns (VotingVaultMock dnVault, VotingTargetMock hedge, VotingTargetMock dnEngine, uint256 hf, uint256 queued)
    {
        dnVault = new VotingVaultMock(voting);
        hedge = new VotingTargetMock(address(voting), address(dnVault), address(0), true);
        dnEngine = new VotingTargetMock(address(voting), address(dnVault), address(hedge), true);
        registry.admit(address(dnVault), address(dnEngine), address(hedge), model);
        voting.registerPool(address(dnVault), address(dnEngine), address(hedge), model);
        dnVault.setShares(alice, 1);
        dnVault.setShares(bob, 1);
        dnVault.setShares(carol, 1);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        voting.processMaturities(address(dnVault), 3);
        vm.prank(alice);
        hf = voting.propose(address(dnVault), 4, 3000, bytes32(0));
        vm.prank(bob);
        queued = voting.propose(address(dnVault), 0, 350, bytes32(0));
        _approveDnVote(hf);
    }

    function _approveDnVote(uint256 id) internal {
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(carol);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.warp(p.endsAt);
        assertEq(uint8(voting.finalize(id)), uint8(DepositorVoting.Outcome.Accepted));
    }

    function testExecuteIncompatibleHfKeepsCurrentRiskAndAllowsNextEngineVote() public {
        (VotingVaultMock dnVault, VotingTargetMock hedge, VotingTargetMock dnEngine, uint256 hf, uint256 queued)
            = _acceptedDnWithQueuedEngineVote();
        vm.mockCall(address(hedge), abi.encodeCall(hedge.depositorHfTargetCompatible, (3000)), abi.encode(false));
        uint64 eta = voting.getProposal(hf).executableAt;
        vm.warp(eta - 1);
        assertFalse(voting.release(address(dnVault)));
        assertEq(voting.pendingProposal(address(dnVault)), hf);
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector, eta));
        voting.execute(hf);
        vm.warp(eta);
        voting.execute(hf);
        assertEq(uint8(voting.getProposal(hf).outcome), uint8(DepositorVoting.Outcome.Invalidated));
        assertEq(voting.lastParameterExecution(address(dnVault), 4), 0);
        assertEq(hedge.values(4), 5000);
        assertEq(hedge.depositorConfigurationRevision(), 1);
        assertEq(dnEngine.depositorConfigurationRevision(), 1);
        voting.release(address(dnVault));
        assertEq(voting.pendingProposal(address(dnVault)), queued);
        _approveDnVote(queued);
        vm.warp(voting.getProposal(queued).executableAt);
        voting.execute(queued);
        assertEq(dnEngine.values(0), 350);
    }

    function testHfFloorFailureRollsBackBothRevisionsAndCooldownThenAllowsRetry() public {
        (VotingVaultMock dnVault, VotingTargetMock hedge, VotingTargetMock dnEngine, uint256 id,) =
            _acceptedDnWithQueuedEngineVote();
        vm.warp(voting.getProposal(id).executableAt);
        bytes memory callData = abi.encodeCall(registry.requireHfDepositFloor, (address(dnVault)));
        bytes memory floorError = abi.encodeWithSignature("ActivePoolFloor()");
        vm.mockCallRevert(address(registry), callData, floorError);
        vm.expectRevert(floorError); voting.execute(id);
        assertEq(hedge.values(4), 5000);
        assertEq(hedge.depositorConfigurationRevision(), 1);
        assertEq(dnEngine.depositorConfigurationRevision(), 1);
        assertEq(voting.lastParameterExecution(address(dnVault), 4), 0);
        assertEq(voting.pendingProposal(address(dnVault)), id);
        vm.clearMockedCalls();
        voting.execute(id);
        assertEq(hedge.values(4), 3000);
        assertEq(uint8(voting.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Executed));
    }

    function testReleaseIncompatibleHfOpensWaitingEngineBallotImmediately() public {
        (VotingVaultMock dnVault, VotingTargetMock hedge,, uint256 hf, uint256 queued)
            = _acceptedDnWithQueuedEngineVote();
        vm.warp(voting.getProposal(hf).executableAt);
        assertFalse(voting.release(address(dnVault)));
        vm.mockCall(address(hedge), abi.encodeCall(hedge.depositorHfTargetCompatible, (3000)), abi.encode(false));
        assertTrue(voting.release(address(dnVault)));
        assertEq(uint8(voting.getProposal(hf).outcome), uint8(DepositorVoting.Outcome.Invalidated));
        assertEq(voting.pendingProposal(address(dnVault)), queued);
        assertEq(voting.lastParameterExecution(address(dnVault), 4), 0);
    }

    function testHfReadFailurePreservesAcceptedBallotAndAllowsRetry() public {
        (VotingVaultMock dnVault, VotingTargetMock hedge,, uint256 hf, uint256 queued)
            = _acceptedDnWithQueuedEngineVote();
        vm.warp(voting.getProposal(hf).executableAt);
        vm.mockCallRevert(address(hedge), abi.encodeCall(hedge.depositorHfTargetCompatible, (3000)), bytes("unavailable"));
        assertFalse(voting.release(address(dnVault)));
        vm.expectRevert();
        voting.execute(hf);
        assertEq(uint8(voting.getProposal(hf).outcome), uint8(DepositorVoting.Outcome.Accepted));
        assertEq(voting.pendingProposal(address(dnVault)), hf);
        vm.clearMockedCalls();
        voting.execute(hf);
        assertEq(hedge.values(4), 3000);
        voting.release(address(dnVault));
        assertEq(voting.pendingProposal(address(dnVault)), queued);
    }

    function testHfReadOutageCannotPreventOrdinaryExpiry() public {
        (VotingVaultMock dnVault, VotingTargetMock hedge,, uint256 hf, uint256 queued)
            = _acceptedDnWithQueuedEngineVote();
        vm.mockCallRevert(address(hedge), abi.encodeCall(hedge.depositorHfTargetCompatible, (3000)), bytes("unavailable"));
        vm.warp(voting.getProposal(hf).expiresAt);
        assertTrue(voting.release(address(dnVault)));
        assertEq(uint8(voting.getProposal(hf).outcome), uint8(DepositorVoting.Outcome.Expired));
        assertEq(voting.pendingProposal(address(dnVault)), queued);
    }

    function testMalformedHfReadCannotInvalidateAnAcceptedBallot() public {
        (VotingVaultMock dnVault, VotingTargetMock hedge,, uint256 hf,) = _acceptedDnWithQueuedEngineVote();
        vm.warp(voting.getProposal(hf).executableAt);
        bytes memory selector = abi.encodeCall(hedge.depositorHfTargetCompatible, (3000));
        vm.mockCall(address(hedge), selector, hex"00");
        assertFalse(voting.release(address(dnVault)));
        vm.mockCall(address(hedge), selector, abi.encode(uint256(2)));
        assertFalse(voting.release(address(dnVault)));
        assertEq(voting.pendingProposal(address(dnVault)), hf);
        assertEq(uint8(voting.getProposal(hf).outcome), uint8(DepositorVoting.Outcome.Accepted));
    }
}

contract DepositorHfParticipationTest is DepositorVotingFixture {
    VotingTargetMock private hedge;

    function _dn(uint256 count) internal {
        vault = new VotingVaultMock(voting);
        hedge = new VotingTargetMock(address(voting), address(vault), address(0), true);
        engine = new VotingTargetMock(address(voting), address(vault), address(hedge), true);
        registry.admit(address(vault), address(engine), address(hedge), model);
        voting.registerPool(address(vault), address(engine), address(hedge), model);
        for (uint256 i; i < count; ++i) vault.setShares(address(uint160(1000+i)), 1);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        voting.processMaturities(address(vault), count);
    }

    function _cast(uint256 id, uint256 i, DepositorVoting.Choice choice) internal {
        vm.prank(address(uint160(1000+i)));
        voting.vote(id, choice);
    }

    function testTwoMatureWalletsCannotOpenAnySetting() public {
        _dn(2);
        assertEq(voting.quorum(2), 3);
        vm.startPrank(address(1000));
        for (uint8 parameter; parameter < 5; ++parameter) {
            (,uint32 minimum,,,,) = voting.parameterBounds(address(vault), parameter);
            vm.expectRevert(DepositorVoting.NotEligible.selector);
            voting.propose(address(vault), parameter, minimum, bytes32(0));
            assertEq(voting.queuedSetting(address(vault), parameter), 0);
        }
        vm.stopPrank();
    }

    function testEverySettingNeedsThreeExpressedVotesAndNeverReducesThirtyPercent() public {
        _dn(3);
        for (uint8 parameter; parameter < 5; ++parameter) {
            (,uint32 minimum,,,,) = voting.parameterBounds(address(vault), parameter);
            vm.prank(address(1000));
            uint256 id = voting.propose(address(vault), parameter, minimum, bytes32(0));
            DepositorVoting.Proposal memory p = voting.getProposal(id);
            vm.warp(p.startsAt);
            _cast(id,0,DepositorVoting.Choice.For);
            _cast(id,1,DepositorVoting.Choice.For);
            _cast(id,2,DepositorVoting.Choice.Abstain);
            vm.warp(p.endsAt);
            assertEq(uint8(voting.finalize(id)),uint8(DepositorVoting.Outcome.NoQuorum));
        }
        assertEq(hedge.values(4),5000);
        assertEq(voting.quorum(10),3);
        assertEq(voting.quorum(11),4);
        assertEq(voting.quorum(20),6);
    }

    function testQueuedOrdinarySettingLosingThirdWalletIsReleased() public {
        _dn(3);
        vm.prank(address(1000));
        uint256 id = voting.propose(address(vault), 0, 350, bytes32(0));
        vm.prank(address(1001));
        uint256 waiting = voting.propose(address(vault), 2, 2500, bytes32(0));
        vault.setShares(address(1002), 0);
        vm.warp(voting.getProposal(id).endsAt);
        voting.finalize(id);
        assertTrue(voting.release(address(vault)));
        assertFalse(voting.release(address(vault)));
        assertEq(uint8(voting.getProposal(waiting).outcome),uint8(DepositorVoting.Outcome.Invalidated));
        assertEq(voting.queuedAuthor(address(vault), address(1001)),0);
        assertEq(voting.queuedSetting(address(vault),2),0);
        assertEq(voting.pendingProposal(address(vault)),0);
    }

    function testQueuedHfLosingThirdWalletDoesNotBlockOtherSettings() public {
        _dn(3);
        vm.prank(address(1000));
        uint256 id = voting.propose(address(vault), 0, 350, bytes32(0));
        vm.prank(address(1001));
        uint256 hf = voting.propose(address(vault), 4, 3000, bytes32(0));
        vault.setShares(address(1002), 0);
        vm.warp(voting.getProposal(id).endsAt);
        voting.release(address(vault));
        assertEq(uint8(voting.getProposal(hf).outcome),uint8(DepositorVoting.Outcome.Invalidated));
        assertEq(voting.pendingProposal(address(vault)),0);
        assertEq(voting.queuedSetting(address(vault),4),0);
    }
}

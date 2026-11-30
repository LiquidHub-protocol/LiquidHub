// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {GovernanceExposureJournal, IMultichainExposureHub} from "../../src/GovernanceExposureJournal.sol";
import {GovernanceMembership} from "../../src/GovernanceMembership.sol";
import {ElectorateSnapshots} from "../../src/ElectorateSnapshots.sol";
import {IGovernanceExposureJournal, IPoolCatalogue} from "../../src/interfaces/IGovernanceIntegration.sol";
import {
    GovernanceCrossChainTypes as C,
    ICanonicalExposureHistory
} from "../../src/multichain/GovernanceCrossChainTypes.sol";
import {MultichainExposureHub} from "../../src/multichain/MultichainExposureHub.sol";
import {CanonicalFinalityStore} from "../../src/multichain/CanonicalFinalityStore.sol";
import {FinalizedCheckpointReceiver} from "../../src/multichain/FinalizedCheckpointReceiver.sol";
import {FinalizedStateProofVerifier} from "../../src/FinalizedStateProofVerifier.sol";
import {RollupStateOracle} from "../../src/multichain/RollupStateOracle.sol";
import {RootDeliveryBoundary} from "./MultichainExposure.t.sol";
import {ZeroExposurePositionSource} from "./ZeroExposureHistory.t.sol";

/// @dev Remote consensus/account proof boundary ONLY. These tests isolate the
/// native migration using the real local Journal, Membership and Hub. Actual
/// MPT/EOA/absence proof coverage is in MultichainExposure.t.sol.
contract NativeMigrationReceiverBoundary {
    FinalizedStateProofVerifier public immutable verifier;
    uint256 public constant sourceChain = 8453;
    bytes32 public constant sourceNetwork = bytes32("native migration network");
    uint64 public constant maxLag = 10 days;
    bytes32 public constant HASH = keccak256("native migration block");

    constructor(FinalizedStateProofVerifier v) {
        verifier = v;
    }

    function assertExposure(
        address,
        C.Exposure calldata,
        FinalizedCheckpointReceiver.Proof calldata,
        FinalizedStateProofVerifier.State calldata
    ) external pure returns (bytes32) {
        return HASH;
    }
}

contract NativeExposureMigrationTest is Test {
    GovernanceExposureJournal private journal;
    GovernanceMembership public membership;
    ZeroExposurePositionSource private position;
    MultichainExposureHub private hub;
    CanonicalFinalityStore private store;
    RootDeliveryBoundary private router;
    NativeMigrationReceiverBoundary private receiver;
    RollupStateOracle.Source private source;
    uint64 private t0;
    uint64 private activation;
    address private constant WALLET = address(0xB0B);
    address private constant FOUNDER = address(0xF0);

    function setUp() public {
        vm.chainId(42161);
        t0 = uint64(100 days / 900 * 900);
        vm.warp(t0);
        vm.roll(1000);
        journal = new GovernanceExposureJournal(address(this));
        journal.configureCatalogue(IPoolCatalogue(address(this)));
        position = new ZeroExposurePositionSource(journal);
        journal.addSource(address(position), 0);
        membership = new GovernanceMembership(FOUNDER, address(0xF002), address(this), IGovernanceExposureJournal(address(journal)));
        membership.configureGovernance(address(this));
        hub = new MultichainExposureHub(address(this), ICanonicalExposureHistory(address(journal)));
        hub.configure(address(this));
        // This unit fixture exercises bootstrap additions directly. Governed
        // additions after sealing use the staged activation gate.
        journal.configureMultichainHub(IMultichainExposureHub(address(hub)));
        router = new RootDeliveryBoundary();
        store = new CanonicalFinalityStore(address(this), address(0xE1), address(router));
        store.configureExposureHub(address(hub));
        store.configureAdmissions(address(this));
        source = RollupStateOracle.Source(
            8453, bytes32("native migration network"), 1, address(this), address(this).codehash
        );
        store.installPolicy(source);
        receiver = new NativeMigrationReceiverBoundary(new FinalizedStateProofVerifier(store));
    }

    function missedVotesForSeat(uint256) external pure returns (uint256) {
        return 0;
    }

    function missedVotesForEpoch(uint256, uint64, uint64) external pure returns (uint256) {
        return 0;
    }

    function fifthMissedAt(uint256) external pure returns (uint64) {
        return 0;
    }
    function onMembershipExcluded(uint256, uint8) external {}

    function registry() external pure returns (address) {
        return address(0);
    }

    function closedTechnicalCount() external pure returns (uint64) {
        return 0;
    }

    function technicalOpenedCount() external pure returns (uint64) {
        return 0;
    }

    function _admitNative(bool contractAccount) private {
        if (contractAccount) vm.etch(WALLET, hex"60006000f3");
        position.record(WALLET, 1e18, 500e8, false);
        membership.observe(WALLET);
        vm.warp(t0 + 7 days);
        vm.roll(1100);
        membership.observe(WALLET);
        vm.warp(t0 + 14 days);
        vm.roll(1200);
        membership.observe(WALLET);
        assertTrue(membership.qualified(WALLET));
        membership.admit(WALLET);
        assertTrue(membership.isEligibleMember(WALLET));
    }

    function _activate() private {
        activation = uint64(block.timestamp);
        hub.addChain(8453, FinalizedCheckpointReceiver(address(receiver)));
        RollupStateOracle.Root memory root = RollupStateOracle.Root(
            source, receiver.HASH(), keccak256("migration state"), 1, activation, activation, address(0), false
        );
        router.deliver(store, address(0xE1), root);
    }

    function _epoch(uint64 checkpointTime, uint256 remoteValue, uint64 zeroCounter) private {
        C.Exposure memory x = C.Exposure(checkpointTime, 1, 0, remoteValue, remoteValue, remoteValue, true, zeroCounter);
        FinalizedCheckpointReceiver.Proof memory p;
        FinalizedStateProofVerifier.State memory account;
        hub.submitExposure(8453, WALLET, x, p, account);
        assertTrue(hub.sealEpoch(checkpointTime, 16));
    }

    function testActivatedChainCannotOpenPartiallyPreparedNativeBallotButPreservesOpenedVote() public {
        _admitNative(false);
        ElectorateSnapshots snapshots = new ElectorateSnapshots(membership);
        uint256 openedId = snapshots.create(0, 1);
        snapshots.process(openedId, 32);
        snapshots.markOpened(openedId, 1, false);
        assertTrue(snapshots.financialValid(openedId));
        uint256 pendingId = snapshots.create(0, 2);

        _activate();
        assertTrue(snapshots.financialValid(openedId));
        assertFalse(snapshots.financialValid(pendingId));
        vm.expectRevert();
        snapshots.markOpened(pendingId, 2, false);
    }

    function testExistingNativeContractMemberKeepsSeatAndGetsFrozenNativeWeight() public {
        _admitNative(true);
        _activate();
        (uint256 value, bool valid,,) = hub.snapshot(WALLET);
        assertTrue(valid);
        assertEq(value, 500e8);
        assertTrue(journal.applicationFunded(WALLET), "application threshold uses the authenticated multichain snapshot");
        vm.warp(t0 + 14 days + 901);
        _epoch(t0 + 14 days, 1000e8, 0);
        // No remote address identity is used, even if the fixture supplies one.
        assertTrue(hub.refreshAt(WALLET, t0 + 14 days, 16));
        (bool scoped,,,,,) = hub.nativeScopes(WALLET);
        assertTrue(scoped);
        (uint256 weight, bool known) = hub.votingCapitalAt(WALLET, hub.votingRevision(), t0 + 14 days);
        assertTrue(known);
        assertEq(weight, 500e8);
        assertTrue(membership.isEligibleMember(WALLET));
        position.record(WALLET, 0, 0, true);
        (weight, known) = hub.votingCapitalAt(WALLET, hub.votingRevision(), t0 + 14 days);
        assertTrue(known);
        assertEq(weight, 500e8);
    }

    function testNativeContractMaintenanceDoesNotWaitForARemoteWalletProof() public {
        _admitNative(true);
        _activate();
        assertEq(hub.snapshotTime(), 0);
        vm.warp(t0 + 14 days + 901);
        position.record(WALLET, 0, 0, true);
        membership.observe(WALLET);
        (bool scoped,,,,,) = hub.nativeScopes(WALLET);
        assertTrue(scoped);
        vm.warp(t0 + 21 days + 901);
        membership.observe(WALLET);
        assertFalse(membership.isEligibleMember(WALLET));
        assertTrue(membership.isEligibleMember(FOUNDER));
        // A missing common checkpoint still prevents new global ballots.
        assertEq(hub.snapshotTime(), 0);
    }

    function testFirstRemoteActivationPreservesConsumedNativeToleranceAndCounter() public {
        _admitNative(false);
        position.record(WALLET, 0, 0, true);
        vm.warp(t0 + 17 days);
        membership.observe(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 3 days);
        (,,, uint64 before) = journal.nativeSnapshot(WALLET);
        _activate();
        (,, uint64 generation, uint64 afterActivation) = hub.snapshot(WALLET);
        assertEq(afterActivation, before);
        assertEq(generation, membership.account(WALLET).generation);
        assertEq(membership.toleranceUsed(WALLET), 3 days);
        // An old finalized common reference must not re-charge preactivation.
        _epoch(t0 + 16 days, 0, t0 + 16 days);
        assertTrue(hub.refreshAt(WALLET, t0 + 16 days, 16));
        assertEq(membership.toleranceUsed(WALLET), 3 days);
        vm.warp(t0 + 17 days + 901);
        _epoch(t0 + 17 days, 0, t0 + 17 days);
        assertTrue(hub.refreshAt(WALLET, t0 + 17 days, 16));
        assertEq(membership.toleranceUsed(WALLET), 3 days);
        vm.warp(t0 + 21 days + 1);
        _epoch(t0 + 21 days, 0, t0 + 21 days);
        assertTrue(hub.refreshAt(WALLET, t0 + 21 days, 16));
        assertEq(membership.toleranceUsed(WALLET), 7 days);
        membership.observe(WALLET);
        assertFalse(membership.isEligibleMember(WALLET));
    }

    function testEOATo7702AndCodeRemovalCannotResetGlobalDebtOrGeneration() public {
        _admitNative(false);
        _activate();
        vm.warp(t0 + 14 days + 1);
        _epoch(t0 + 14 days, 0, 0);
        assertTrue(hub.refreshAt(WALLET, t0 + 14 days, 16));
        position.record(WALLET, 0, 0, true);
        vm.warp(t0 + 14 days + 901);
        _epoch(t0 + 14 days + 900, 0, 900);
        assertTrue(hub.refreshAt(WALLET, t0 + 14 days + 900, 16));
        vm.warp(t0 + 17 days + 901);
        _epoch(t0 + 17 days + 900, 0, 3 days + 900);
        assertTrue(hub.refreshAt(WALLET, t0 + 17 days + 900, 16));
        (,, uint64 oldGen, uint64 oldCounter) = hub.snapshot(WALLET);
        assertGe(oldCounter, 3 days);
        uint64 used = membership.toleranceUsed(WALLET);
        assertGe(used, 3 days);
        vm.etch(WALLET, hex"ef0100000000000000000000000000000000000000beef");
        // refresh pins native scope even when no new common epoch is ready.
        journal.refresh(WALLET);
        (,, uint64 newGen, uint64 newCounter) = hub.snapshot(WALLET);
        assertGe(newCounter, oldCounter);
        assertGe(newGen, oldGen);
        assertGe(membership.toleranceUsed(WALLET), used);
        vm.etch(WALLET, hex"");
        vm.warp(t0 + 18 days + 901);
        journal.refresh(WALLET);
        (,, newGen, newCounter) = hub.snapshot(WALLET);
        assertGe(newCounter, oldCounter + 1 days);
        assertGe(newGen, oldGen);
        (bool scoped,,,,,) = hub.nativeScopes(WALLET);
        assertTrue(scoped);
        vm.warp(t0 + 22 days);
        membership.observe(WALLET);
        assertFalse(membership.isEligibleMember(WALLET));
    }

    function testRemoteBackedEOACodeTransitionDoesNotRetroactivelyChargeNativeEmptyDays() public {
        _admitNative(false);
        position.record(WALLET, 0, 0, true);
        _activate();
        vm.warp(t0 + 14 days + 1);
        _epoch(t0 + 14 days, 500e8, 0);
        assertTrue(hub.refreshAt(WALLET, t0 + 14 days, 16));
        assertEq(membership.toleranceUsed(WALLET), 0);
        vm.warp(t0 + 20 days + 1);
        vm.etch(WALLET, hex"ef0100000000000000000000000000000000000000beef");
        journal.refresh(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 0);
        vm.etch(WALLET, hex"");
        vm.warp(t0 + 21 days + 1);
        journal.refresh(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 1 days);
        assertTrue(membership.isEligibleMember(WALLET));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {
    GovernanceCrossChainTypes as C,
    ICanonicalExposureHistory
} from "../../src/multichain/GovernanceCrossChainTypes.sol";
import {GovernanceMultichainFactory} from "../../src/multichain/GovernanceMultichainFactory.sol";
import {MultichainExposureHub} from "../../src/multichain/MultichainExposureHub.sol";
import {GovernanceChainActivationGate, IActivationMembership} from "../../src/multichain/GovernanceChainActivationGate.sol";
import {GovernanceCheckpointJournal} from "../../src/multichain/GovernanceCheckpointJournal.sol";
import {GovernanceEligibilityMirror} from "../../src/multichain/GovernanceEligibilityMirror.sol";
import {FinalizedCheckpointReceiver} from "../../src/multichain/FinalizedCheckpointReceiver.sol";
import {CanonicalFinalityStore} from "../../src/multichain/CanonicalFinalityStore.sol";
import {RollupStateOracle} from "../../src/multichain/RollupStateOracle.sol";
import {FinalizedStateProofVerifier} from "../../src/FinalizedStateProofVerifier.sol";
import {LPPrincipalWitness, IIncidentArbSys} from "../../src/LPPrincipalWitness.sol";
import {GovernanceCCIPMessage} from "../../src/GovernanceChainReceiver.sol";
import {GovernanceMembership} from "../../src/GovernanceMembership.sol";
import {GovernanceFeeRebate} from "../../src/GovernanceFeeRebate.sol";
import {GovernanceTimeHistory} from "../../src/multichain/GovernanceTimeHistory.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {GovernanceRegistryMock} from "../Governance.t.sol";
import {IGovernanceExposureJournal, IGovernanceLifecycleRegistry} from "../../src/interfaces/IGovernanceIntegration.sol";
import {ReceivedFinalityClientBoundary} from "./FinalityTransport.t.sol";

/// @dev Consensus/transport fixtures are explicit. Checkpoint publication, MPT
/// account/storage/absence verification, the receiver, aggregate and Membership
/// are real sources. Ethereum finality has its separate live EIP-4788 fork test.
contract RebateTestToken is ERC20 {
    constructor() ERC20("Rebate test asset","RTA") { _mint(msg.sender, 1_000_000); }
}

contract RootDeliveryBoundary {
    uint64 private nonce;

    function deliver(CanonicalFinalityStore target, address oracle, RollupStateOracle.Root memory r) external {
        GovernanceCCIPMessage.TokenAmount[] memory tokens = new GovernanceCCIPMessage.TokenAmount[](0);
        target.ccipReceive(
            GovernanceCCIPMessage.Inbound(
                bytes32(uint256(++nonce)),
                5009297550715157269,
                abi.encode(oracle),
                abi.encode(block.chainid, address(target), r),
                tokens
            )
        );
    }
}

contract ExposureHistoryBoundary {
    mapping(address => mapping(uint64 => C.Exposure)) private values;
    mapping(address => uint64) public exposureRevision;
    mapping(address => C.Exposure) private current;
    MultichainExposureHub public hub;
    function multichainHub() external view returns (MultichainExposureHub) { return hub; }

    function bind(MultichainExposureHub h) external {
        require(address(hub) == address(0));
        hub = h;
    }

    function set(address wallet, C.Exposure memory x) external {
        values[wallet][x.checkpointTime] = x;
        current[wallet] = x;
        exposureRevision[wallet] = x.revision;
    }

    function historicalExposure(address wallet, uint64 checkpointTime) external view returns (C.Exposure memory x) {
        x = values[wallet][checkpointTime];
        if (x.checkpointTime == 0) x = C.Exposure(checkpointTime, 0, 0, 0, 0, 0, true, checkpointTime);
    }

    function refresh(address wallet) external {
        if (address(hub) != address(0) && hub.snapshotTime() != 0) hub.refreshAt(wallet, hub.snapshotTime(), 16);
    }

    function snapshot(address wallet) external view returns (uint256, bool, uint64, uint64) {
        if (address(hub) != address(0)) return hub.snapshot(wallet);
        return nativeSnapshot(wallet);
    }

    function nativeSnapshot(address wallet) public view returns (uint256, bool, uint64, uint64) {
        C.Exposure memory x = current[wallet];
        return (x.value, x.valid, x.generation, 0);
    }

    function nativeVotingRevision() external pure returns (uint64) {
        return 1;
    }

    function nativeVotingCapitalAt(address, uint64, uint64) external pure returns (uint256, bool) {
        return (500e8, true);
    }

    function nativeInsufficiencyReachedAt(address, uint64) external pure returns (uint64) {
        return 0;
    }

    function nativeInsufficientAtTime(address, uint64) external pure returns (uint64) {
        return 0;
    }

    function votingRevision() external view returns (uint64) {
        return hub.votingRevision();
    }

    function votingCapitalAt(address wallet, uint64 revision, uint64 checkpointTime) external view returns (uint256, bool) {
        return hub.votingCapitalAt(wallet, revision, checkpointTime);
    }

    function insufficiencyReachedAt(address wallet, uint64 target) external view returns (uint64) {
        return hub.insufficiencyReachedAt(wallet, target);
    }

    function insufficientAtTime(address wallet, uint64 checkpointTime) external view returns (uint64) {
        return hub.insufficientAtTime(wallet, checkpointTime);
    }

    function observationTimestamp(address wallet) external view returns (uint64) {
        return hub.observationTimestamp(wallet);
    }

    function financialHorizon(address wallet) external view returns (uint64) {
        return hub.financialHorizon(wallet);
    }
}

contract ActivationMembershipBoundary {
    address public immutable exposure;
    uint64 public revision = 1;
    uint256 public seatCount = 3;
    address public immutable first;
    address public immutable second;

    constructor(address exposure_, address first_, address second_) {
        exposure = exposure_;
        first = first_;
        second = second_;
    }

    function changeRevision() external { ++revision; }

    function seats(uint256 seat) external view returns (
        address wallet, uint64 epoch, uint64 admittedAt, uint64 admittedBlock,
        uint64 excludedAt, uint64 excludedBlock, uint8 exclusionReason, bool active
    ) {
        wallet = seat == 2 ? first : seat == 3 ? second : address(0xF0);
        return (wallet, 1, 1, 1, 0, 0, 0, true);
    }
}

contract MultichainExposureTest is Test {
    bytes32 constant NETWORK = bytes32("canonical Base fixture");
    address constant WALLET = address(0xA11CE);
    address constant SECOND = address(0xB0B);
    address constant FOUNDER = address(0xF0);
    address constant ORACLE = address(0xE1);
    uint64 private t0;
    uint64 private nonce;
    uint256 public missed;
    ExposureHistoryBoundary private local;
    ExposureHistoryBoundary private remote;
    GovernanceCheckpointJournal private exporter;
    RootDeliveryBoundary private router;
    CanonicalFinalityStore private finality;
    FinalizedStateProofVerifier private verifier;
    FinalizedCheckpointReceiver private receiver;
    MultichainExposureHub private hub;
    GovernanceMembership public membership;
    LPPrincipalWitness public principalWitness;
    uint256 public collectedCommission;
    RollupStateOracle.Source private source;
    mapping(bytes32 => RollupStateOracle.Root) private rootInfo;

    function setUp() public {
        vm.chainId(42161);
        t0 = uint64(100 days / 900 * 900);
        vm.warp(t0 + 1);
        // Keep the selected fork height. Rewinding to genesis would request unrelated archive headers.
        if (vm.getBlockNumber() < 1000) vm.roll(1000);
        local = new ExposureHistoryBoundary();
        remote = new ExposureHistoryBoundary();
        exporter = new GovernanceCheckpointJournal(address(remote), address(0), NETWORK);
        router = new RootDeliveryBoundary();
        finality = new CanonicalFinalityStore(address(this), ORACLE, address(router));
        source = RollupStateOracle.Source(8453, NETWORK, 1, address(this), address(this).codehash);
        verifier = new FinalizedStateProofVerifier(finality);
        receiver = new FinalizedCheckpointReceiver(
            8453, NETWORK, address(exporter), address(exporter).codehash, verifier, 10 days
        );
        hub = new MultichainExposureHub(address(this), ICanonicalExposureHistory(address(local)));
        hub.configure(address(this));
        finality.configureExposureHub(address(hub));
        finality.configureAdmissions(address(this));
        finality.installPolicy(source);
        // Direct additions in this fixture are bootstrap-only; production
        // governed additions are staged after installation is sealed.
        hub.addChain(8453, receiver);
        local.bind(hub);
        membership = new GovernanceMembership(FOUNDER, address(0xF002), address(this), IGovernanceExposureJournal(address(local)));
        membership.configureGovernance(address(this));
        principalWitness = new LPPrincipalWitness();
    }

    function missedVotesForSeat(uint256) external view returns (uint256) {
        return missed;
    }

    function safetyVerifier() external view returns (address) { return address(this); }
    function commissionRate() external pure returns (uint256) { return 1000; }
    function recordRevenue(address token, uint256 amount) external {
        ERC20(token).transferFrom(msg.sender, address(this), amount);
        collectedCommission += amount;
    }

    function missedVotesForEpoch(uint256, uint64, uint64) external view returns (uint256) {
        return missed;
    }

    function fifthMissedAt(uint256) external view returns (uint64) {
        return uint64(block.timestamp);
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

    function _x(uint64 checkpointTime, uint256 value, uint256 credited, uint64 generation) private returns (C.Exposure memory) {
        return C.Exposure(checkpointTime, ++nonce, generation, credited, value, credited, true, _zeroSeconds(checkpointTime, value));
    }

    function _zeroSeconds(uint64 checkpointTime, uint256 value) private view returns (uint64) {
        if (value != 0 || checkpointTime <= t0 + 14 days + 900) return t0;
        return t0 + checkpointTime - (t0 + 14 days + 900);
    }

    function _rlp(bytes memory value) private pure returns (bytes memory) {
        uint256 n = value.length;
        if (n == 1 && uint8(value[0]) < 128) return value;
        if (n <= 55) return bytes.concat(bytes1(uint8(0x80 + n)), value);
        if (n <= 255) return bytes.concat(hex"b8", bytes1(uint8(n)), value);
        return bytes.concat(hex"b9", bytes2(uint16(n)), value);
    }

    function _list(bytes memory value) private pure returns (bytes memory) {
        uint256 n = value.length;
        if (n <= 55) return bytes.concat(bytes1(uint8(0xc0 + n)), value);
        if (n <= 255) return bytes.concat(hex"f8", bytes1(uint8(n)), value);
        return bytes.concat(hex"f9", bytes2(uint16(n)), value);
    }

    function _proof(bytes32 key, bytes32 value, address journal, bytes32 hash, uint64 checkpointTime)
        private
        returns (FinalizedCheckpointReceiver.Proof memory p, FinalizedStateProofVerifier.State memory account)
    {
        bytes32 slot = keccak256(abi.encode(key, uint256(0)));
        bytes memory scalar = abi.encodePacked(value);
        uint256 first;
        while (first < scalar.length && scalar[first] == 0) ++first;
        bytes memory trimmed = new bytes(scalar.length - first);
        for (uint256 i; i < trimmed.length; ++i) {
            trimmed[i] = scalar[i + first];
        }
        bytes memory storageLeaf =
            _list(bytes.concat(_rlp(bytes.concat(hex"20", keccak256(abi.encode(slot)))), _rlp(_rlp(trimmed))));
        bytes memory accountRlp = _list(
            bytes.concat(
                hex"0180", _rlp(abi.encodePacked(keccak256(storageLeaf))), _rlp(abi.encodePacked(journal.codehash))
            )
        );
        bytes memory leaf =
            _list(bytes.concat(_rlp(bytes.concat(hex"20", keccak256(abi.encodePacked(journal)))), _rlp(accountRlp)));
        bytes[] memory nodes = new bytes[](1);
        nodes[0] = leaf;
        bytes[] memory storageNodes = new bytes[](1);
        storageNodes[0] = storageLeaf;
        RollupStateOracle.Root memory root =
            RollupStateOracle.Root(source, hash, keccak256(leaf), 123, checkpointTime, checkpointTime, address(0x99), false);
        router.deliver(finality, ORACLE, root);
        rootInfo[hash] = root;
        p = FinalizedCheckpointReceiver.Proof(
            FinalizedStateProofVerifier.State(source.chain, source.network, hash, journal, journal.codehash, nodes),
            storageNodes
        );
        // A proof of absence for this key in the same real MPT leaf, not a
        // missing RPC response, proves the destination-independent EOA domain.
        account = FinalizedStateProofVerifier.State(source.chain, source.network, hash, WALLET, keccak256(""), nodes);
    }

    function _uintRlp(uint256 value) private pure returns (bytes memory) {
        bytes memory raw;
        while (value != 0) { raw = bytes.concat(bytes1(uint8(value)), raw); value >>= 8; }
        return _rlp(raw);
    }

    function _identityHeader(bytes32 parent, bytes32 state, uint64 height, uint64 timestamp) private pure returns (bytes memory) {
        return _list(bytes.concat(_rlp(abi.encodePacked(parent)), hex"8080", _rlp(abi.encodePacked(state)),
            hex"80808080", _uintRlp(height), hex"8080", _uintRlp(timestamp), hex"808080"));
    }

    function _anchorIdentity(bytes memory raw, uint64 height) private {
        vm.mockCall(address(100), abi.encodeCall(IIncidentArbSys.arbBlockHash, (uint256(height))), abi.encode(keccak256(raw)));
        principalWitness.anchor(raw);
    }

    function _identity(address wallet, uint64 until, uint64 height, bool portable)
        private returns (bytes memory header, bytes memory child, bytes[] memory nodes)
    {
        bytes memory account = _list(bytes.concat(hex"0180", _rlp(abi.encodePacked(keccak256(hex"80"))),
            _rlp(abi.encodePacked(portable ? keccak256("") : keccak256(hex"6000")))));
        nodes = new bytes[](1);
        nodes[0] = _list(bytes.concat(_rlp(bytes.concat(hex"20", keccak256(abi.encodePacked(wallet)))), _rlp(account)));
        header = _identityHeader(bytes32(0), keccak256(nodes[0]), height, until);
        child = _identityHeader(keccak256(header), keccak256(nodes[0]), height + 1, until + 1);
        _anchorIdentity(header, height);
        _anchorIdentity(child, height + 1);
    }

    function _rebateProof(GovernanceCheckpointJournal journal, C.Eligibility memory x, bool portable, bytes32 receipt)
        private returns (FinalizedCheckpointReceiver.Proof memory p, GovernanceEligibilityMirror.SourceIdentity memory identity)
    {
        // The account trie authenticates the common exporter storage root for both inclusions.
        bytes32[2] memory ids = [C.eligibilityKey(x.wallet, x.from, x.until), C.rebateIdentityKey(x)];
        bytes32[2] memory paths;
        bytes[2] memory leaves;
        for (uint256 i; i < 2; ++i) paths[i] = keccak256(abi.encode(keccak256(abi.encode(ids[i], uint256(0)))));
        uint256 prefix;
        while (_nibble(paths[0], prefix) == _nibble(paths[1], prefix)) ++prefix;
        bytes memory branch;
        for (uint256 i; i < 2; ++i) {
            leaves[i] = _list(bytes.concat(_rlp(_compact(paths[i], prefix + 1, 64, true)),
                _rlp(_uintRlp(uint256(journal.commitments(ids[i]))))));
        }
        for (uint256 i; i < 16; ++i) {
            if (i == _nibble(paths[0], prefix)) branch = bytes.concat(branch, _rlp(abi.encodePacked(keccak256(leaves[0]))));
            else if (i == _nibble(paths[1], prefix)) branch = bytes.concat(branch, _rlp(abi.encodePacked(keccak256(leaves[1]))));
            else branch = bytes.concat(branch, hex"80");
        }
        branch = _list(bytes.concat(branch, hex"80"));
        bytes memory top = prefix == 0 ? branch : _list(bytes.concat(_rlp(_compact(paths[0], 0, prefix, false)), _rlp(abi.encodePacked(keccak256(branch)))));
        bytes[] memory memberNodes = new bytes[](prefix == 0 ? 2 : 3);
        bytes[] memory identityNodes = new bytes[](memberNodes.length);
        memberNodes[0] = top; identityNodes[0] = top;
        memberNodes[memberNodes.length - 2] = branch; identityNodes[identityNodes.length - 2] = branch;
        memberNodes[memberNodes.length - 1] = leaves[0]; identityNodes[identityNodes.length - 1] = leaves[1];
        bytes memory raw = _list(bytes.concat(hex"0180", _rlp(abi.encodePacked(keccak256(top))), _rlp(abi.encodePacked(address(journal).codehash))));
        bytes[] memory nodes = new bytes[](1);
        nodes[0] = _list(bytes.concat(_rlp(bytes.concat(hex"20", keccak256(abi.encodePacked(address(journal))))), _rlp(raw)));
        uint64 timestamp = uint64(block.timestamp);
        RollupStateOracle.Root memory root = RollupStateOracle.Root(source, receipt, keccak256(nodes[0]), 123, timestamp, timestamp, address(0x99), false);
        router.deliver(finality, ORACLE, root);
        rootInfo[receipt] = root;
        p = FinalizedCheckpointReceiver.Proof(FinalizedStateProofVerifier.State(source.chain, source.network, receipt, address(journal), address(journal).codehash, nodes), memberNodes);
        identity = GovernanceEligibilityMirror.SourceIdentity(portable ? GovernanceEligibilityMirror.Identity.EOA : GovernanceEligibilityMirror.Identity.Native, identityNodes);
    }

    function _nibble(bytes32 path, uint256 index) private pure returns (uint8) {
        uint8 value = uint8(path[index / 2]);
        return index % 2 == 0 ? value >> 4 : value & 15;
    }

    function _compact(bytes32 path, uint256 start, uint256 end, bool leaf) private pure returns (bytes memory out) {
        uint256 length = end - start;
        out = new bytes(length / 2 + 1);
        bool odd = length % 2 != 0;
        out[0] = bytes1(uint8((leaf ? 32 : 0) + (odd ? 16 + _nibble(path, start) : 0)));
        if (odd) ++start;
        for (uint256 i = 1; start < end; ++i) {
            out[i] = bytes1((_nibble(path, start) << 4) | _nibble(path, start + 1));
            start += 2;
        }
    }

    function _remote(uint64 checkpointTime, uint256 value, uint256 credited, uint64 generation) private returns (bytes32 hash) {
        C.Exposure memory x = _x(checkpointTime, value, credited, generation);
        return _remoteValue(x);
    }

    function _remoteValue(C.Exposure memory x) private returns (bytes32 hash) {
        uint64 checkpointTime = x.checkpointTime;
        remote.set(WALLET, x);
        vm.chainId(8453);
        (bytes32 key, C.Exposure memory emitted) = exporter.publishExposure(WALLET, checkpointTime);
        vm.chainId(42161);
        assertEq(keccak256(abi.encode(emitted)), keccak256(abi.encode(x)));
        hash = keccak256(abi.encode(checkpointTime, x.revision));
        (FinalizedCheckpointReceiver.Proof memory p, FinalizedStateProofVerifier.State memory account) =
            _proof(key, exporter.commitments(key), address(exporter), hash, uint64(block.timestamp));
        assertTrue(hub.submitExposure(8453, WALLET, x, p, account));
        assertFalse(hub.submitExposure(8453, WALLET, x, p, account));
    }

    function _staged() private returns (MultichainExposureHub staged, GovernanceChainActivationGate gate) {
        staged = new MultichainExposureHub(address(this), ICanonicalExposureHistory(address(local)));
        // Each independent hub fixture has its own canonical finality store.
        finality = new CanonicalFinalityStore(address(this), ORACLE, address(router));
        finality.configureExposureHub(address(staged));
        finality.configureAdmissions(address(this));
        finality.installPolicy(source);
        verifier = new FinalizedStateProofVerifier(finality);
        receiver = new FinalizedCheckpointReceiver(
            8453, NETWORK, address(exporter), address(exporter).codehash, verifier, 10 days
        );
        staged.configure(address(this));
        ActivationMembershipBoundary members = new ActivationMembershipBoundary(address(local), WALLET, SECOND);
        gate = new GovernanceChainActivationGate(staged, IActivationMembership(address(members)));
        staged.configureActivationGate(address(gate));
        staged.sealInstallation();
        vm.prank(address(this));
        staged.stageChain(8453, receiver);
    }

    function _stagedProof(MultichainExposureHub staged, address wallet, C.Exposure memory x) private returns (bytes32 hash) {
        return _stagedProofFor(staged, exporter, 8453, wallet, x);
    }

    function _stagedProofFor(
        MultichainExposureHub staged, GovernanceCheckpointJournal journal, uint256 chain,
        address wallet, C.Exposure memory x
    ) private returns (bytes32 hash) {
        remote.set(wallet, x);
        vm.chainId(chain);
        (bytes32 key,) = journal.publishExposure(wallet, x.checkpointTime);
        vm.chainId(42161);
        hash = keccak256(abi.encode("activation", chain, wallet, x.checkpointTime));
        (FinalizedCheckpointReceiver.Proof memory proof, FinalizedStateProofVerifier.State memory account) =
            _proof(key, journal.commitments(key), address(journal), hash, uint64(block.timestamp));
        account.account = wallet;
        assertTrue(staged.submitExposure(chain, wallet, x, proof, account));
    }

    function testStagedChainDoesNotFreezeVotingAndRequiresEveryMemberProof() public {
        (MultichainExposureHub staged, GovernanceChainActivationGate gate) = _staged();
        assertEq(staged.chainCount(), 0);
        assertEq(staged.snapshotTime(), uint64(block.timestamp));
        vm.expectRevert();
        gate.prepare(8453, t0, 1);
        local.set(WALLET, _x(t0, 250e8, 250e8, 0));
        _stagedProof(staged, WALLET, _x(t0, 250e8, 250e8, 0));
        vm.expectRevert();
        gate.prepare(8453, t0, 16); // SECOND is still unknown, never assumed zero.
        assertEq(staged.snapshotTime(), uint64(block.timestamp));
        _stagedProof(staged, SECOND, _x(t0, 0, 0, 0));
        assertFalse(gate.prepare(8453, t0, 1));
        assertFalse(gate.prepare(8453, t0, 1));
        assertTrue(gate.prepare(8453, t0, 1));
        assertEq(staged.chainCount(), 1);
        assertTrue(staged.sealEpoch(t0, 16));
        assertTrue(staged.refreshAt(WALLET, t0, 16));
        assertTrue(staged.refreshAt(SECOND, t0, 16));
        assertEq(staged.snapshotTime(), t0);
        (uint256 capital, bool valid) = staged.votingCapitalAt(WALLET, staged.votingRevision(), t0);
        assertTrue(valid);
        assertEq(capital, 500e8);
    }

    function testAlternateEpochCannotResetAnInProgressActivation() public {
        (MultichainExposureHub staged, GovernanceChainActivationGate gate) = _staged();
        _stagedProof(staged, WALLET, _x(t0, 500e8, 500e8, 0));
        _stagedProof(staged, SECOND, _x(t0, 0, 0, 0));
        uint64 alternate = t0 + 900;
        vm.warp(alternate + 1);
        _stagedProof(staged, WALLET, _x(alternate, 500e8, 500e8, 0));
        assertFalse(gate.prepare(8453, t0, 1));
        assertFalse(gate.prepare(8453, alternate, 1));
        assertFalse(gate.prepare(8453, t0, 1));
        assertTrue(gate.prepare(8453, t0, 1));
        assertEq(staged.chainCount(), 1);
    }

    function testRevokedOrStalePendingProofCannotActivate() public {
        (MultichainExposureHub staged, GovernanceChainActivationGate gate) = _staged();
        bytes32 hash = _stagedProof(staged, WALLET, _x(t0, 500e8, 500e8, 0));
        _stagedProof(staged, SECOND, _x(t0, 0, 0, 0));
        RollupStateOracle.Root memory r = rootInfo[hash];
        r.revoked = true;
        router.deliver(finality, ORACLE, r);
        vm.expectRevert();
        gate.prepare(8453, t0, 16);
        assertEq(staged.chainCount(), 0);
        vm.warp(t0 + 10 days + 1);
        vm.expectRevert();
        gate.prepare(8453, t0, 16);
        assertEq(staged.chainCount(), 0);
    }

    function testSevenDayFinalityLagCanActivateWithinReceiverWindow() public {
        (MultichainExposureHub staged, GovernanceChainActivationGate gate) = _staged();
        vm.warp(t0 + 7 days + 1);
        _stagedProof(staged, WALLET, _x(t0, 500e8, 500e8, 0));
        _stagedProof(staged, SECOND, _x(t0, 0, 0, 0));
        assertTrue(gate.prepare(8453, t0, 16));
        assertTrue(staged.sealEpoch(t0, 16));
    }

    function testMembershipChangeAndProofRevocationRestartPagedActivation() public {
        (MultichainExposureHub staged, GovernanceChainActivationGate gate) = _staged();
        bytes32 hash = _stagedProof(staged, WALLET, _x(t0, 500e8, 500e8, 0));
        _stagedProof(staged, SECOND, _x(t0, 0, 0, 0));
        assertFalse(gate.prepare(8453, t0, 2)); // Horizon and first member checked.

        ActivationMembershipBoundary(address(gate.membership())).changeRevision();
        assertFalse(gate.prepare(8453, t0, 1)); // Membership change resets the cursor.

        RollupStateOracle.Root memory r = rootInfo[hash];
        r.revoked = true;
        router.deliver(finality, ORACLE, r);
        assertFalse(gate.prepare(8453, t0, 1)); // Revocation resets the cursor again.
        vm.expectRevert();
        gate.prepare(8453, t0, 1); // Revoked proof cannot be reused from the earlier page.
        assertEq(staged.chainCount(), 0);
    }

    function testContractMemberNeedsNoRemoteEoaProofAndStaysNativeAfterCodeRemoval() public {
        (MultichainExposureHub staged, GovernanceChainActivationGate gate) = _staged();
        vm.etch(SECOND, hex"60006000f3");
        _stagedProof(staged, WALLET, _x(t0, 500e8, 500e8, 0));
        assertTrue(gate.prepare(8453, t0, 16));
        (bool pinned,,,,,) = staged.nativeScopes(SECOND);
        assertTrue(pinned);
        vm.etch(SECOND, hex"");
        assertTrue(staged.sealEpoch(t0, 16));
        assertTrue(staged.refreshAt(SECOND, t0, 16));
        (pinned,,,,,) = staged.nativeScopes(SECOND);
        assertTrue(pinned);
    }

    function testSecondChainRequiresNewEpochAndAllExistingChainProofs() public {
        (MultichainExposureHub staged, GovernanceChainActivationGate gate) = _staged();
        local.set(WALLET, _x(t0, 250e8, 250e8, 0));
        _stagedProof(staged, WALLET, _x(t0, 250e8, 250e8, 0));
        _stagedProof(staged, SECOND, _x(t0, 0, 0, 0));
        assertTrue(gate.prepare(8453, t0, 16));
        assertTrue(staged.sealEpoch(t0, 16));
        assertTrue(staged.refreshAt(WALLET, t0, 16));
        (uint256 oldWeight, bool oldValid) = staged.votingCapitalAt(WALLET, staged.votingRevision(), t0);
        assertTrue(oldValid);
        assertEq(oldWeight, 500e8);

        bytes32 otherNetwork = bytes32("second network fixture");
        GovernanceCheckpointJournal otherJournal =
            new GovernanceCheckpointJournal(address(remote), address(0), otherNetwork);
        RollupStateOracle.Source memory firstSource = source;
        source = RollupStateOracle.Source(10, otherNetwork, 1, address(this), address(this).codehash);
        finality.installPolicy(source);
        FinalizedCheckpointReceiver otherReceiver = new FinalizedCheckpointReceiver(
            10, otherNetwork, address(otherJournal), address(otherJournal).codehash, verifier, 10 days
        );
        staged.stageChain(10, otherReceiver);
        assertEq(staged.chainCount(), 1);
        vm.expectRevert();
        gate.prepare(10, t0, 16); // The old aggregate at t0 cannot be extended in place.

        uint64 next = t0 + 900;
        vm.warp(next + 1);
        local.set(WALLET, _x(next, 250e8, 250e8, 0));
        source = firstSource;
        _stagedProof(staged, WALLET, _x(next, 250e8, 250e8, 0));
        _stagedProof(staged, SECOND, _x(next, 0, 0, 0));
        vm.expectRevert();
        gate.prepare(10, next, 16); // No pending-chain observations yet.
        source = RollupStateOracle.Source(10, otherNetwork, 1, address(this), address(this).codehash);
        _stagedProofFor(staged, otherJournal, 10, WALLET, _x(next, 100e8, 100e8, 0));
        vm.expectRevert();
        gate.prepare(10, next, 16); // SECOND is still missing on the new chain.
        _stagedProofFor(staged, otherJournal, 10, SECOND, _x(next, 0, 0, 0));
        assertTrue(gate.prepare(10, next, 16));
        assertTrue(staged.sealEpoch(next, 16));
        assertTrue(staged.refreshAt(WALLET, next, 16));
        (uint256 newWeight, bool newValid) = staged.votingCapitalAt(WALLET, staged.votingRevision(), next);
        assertTrue(newValid);
        assertEq(newWeight, 600e8);
        (oldWeight, oldValid) = staged.votingCapitalAt(WALLET, staged.votingRevision(), t0);
        assertTrue(oldValid);
        assertEq(oldWeight, 500e8);
    }

    function _observe(
        uint64 checkpointTime,
        uint256 localValue,
        uint256 remoteValue,
        uint256 localCredit,
        uint256 remoteCredit,
        uint64 generation
    ) private {
        vm.warp(checkpointTime + 1);
        vm.roll(block.number + 1);
        local.set(WALLET, _x(checkpointTime, localValue, localCredit, generation));
        _remote(checkpointTime, remoteValue, remoteCredit, generation);
        assertTrue(hub.sealEpoch(checkpointTime, 16));
        assertTrue(hub.refreshAt(WALLET, checkpointTime, 16));
    }

    function testActualMptAndAbsentEOAAggregateOnceAtCommonTime() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        (uint256 value, bool known,,) = hub.snapshot(WALLET);
        assertEq(value, 500e8);
        assertTrue(known);
        uint64 revision = hub.votingRevision();
        assertFalse(hub.refreshAt(WALLET, t0, 16));
        assertEq(hub.votingRevision(), revision);
        (uint256 weight, bool valid) = hub.votingCapitalAt(WALLET, revision, t0);
        assertEq(weight, 500e8);
        assertTrue(valid);
        (, valid) = hub.votingCapitalAt(WALLET, revision - 1, t0);
        assertFalse(valid);
    }

    function testRealMembershipThreeObservationsAndSevenDayEmptyGrace() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 14 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        assertTrue(membership.qualified(WALLET));
        assertEq(membership.admit(WALLET), 2);
        assertTrue(membership.isEligibleMember(WALLET));
        _observe(t0 + 14 days + 900, 0, 0, 0, 0, 1);
        membership.observe(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 0);
        _observe(t0 + 21 days + 900, 0, 0, 0, 0, 1);
        assertEq(membership.toleranceUsed(WALLET), 7 days);
        membership.observe(WALLET);
        assertFalse(membership.isEligibleMember(WALLET));
        assertTrue(membership.isEligibleMember(FOUNDER));
    }

    function testReplayedOldReferenceCannotManufactureFourteenDayQualification() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        vm.warp(t0 + 7 days + 1);
        membership.observe(WALLET);
        assertFalse(membership.qualified(WALLET));
        GovernanceMembership.Qualification memory q = membership.account(WALLET);
        assertEq(q.stage, 1);
        assertEq(q.milestoneAt, t0);
    }

    function testMissingRemoteCheckpointNeverBecomesZeroOrStartsNewReference() public {
        local.set(WALLET, _x(t0, 500e8, 500e8, 0));
        assertFalse(hub.sealEpoch(t0, 16));
        assertFalse(hub.refreshAt(WALLET, t0, 16));
        (, bool known,, uint64 insufficient) = hub.snapshot(WALLET);
        assertFalse(known);
        assertEq(insufficient, 0);
        assertEq(hub.snapshotTime(), 0);
        vm.warp(t0 + 9 days);
        assertFalse(hub.sealEpoch(t0, 16));
        assertEq(hub.snapshotTime(), 0);
    }

    function testLocalWithdrawalInvalidatesCurrentObservationNotFrozenHistoricalWeight() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        uint64 revision = hub.votingRevision();
        local.set(WALLET, _x(t0 + 900, 0, 0, 1));
        (, bool known,,) = hub.snapshot(WALLET);
        assertFalse(known);
        (uint256 weight, bool valid) = hub.votingCapitalAt(WALLET, revision, t0);
        assertTrue(valid);
        assertEq(weight, 500e8);
    }

    function testWithdrawalRestartCannotBorrowAgeFromFreshCapital() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days, 250e8, 250e8, 250e8, 250e8, 1);
        membership.observe(WALLET);
        GovernanceMembership.Qualification memory q = membership.account(WALLET);
        assertEq(q.stage, 1);
        assertEq(q.milestoneAt, t0 + 7 days);
        _observe(t0 + 14 days, 250e8, 250e8, 250e8, 250e8, 1);
        membership.observe(WALLET);
        assertFalse(membership.qualified(WALLET));
    }

    function testReorganizationInvalidatesSnapshotButPositiveRootsDoNot() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        assertTrue(hub.snapshotValid(t0));
        _observe(t0 + 900, 250e8, 250e8, 250e8, 250e8, 0);
        assertTrue(hub.snapshotValid(t0));
        RollupStateOracle.Root memory r = rootInfo[keccak256(abi.encode(t0, uint64(2)))];
        assertTrue(r.blockHash != 0);
        r.revoked = true;
        router.deliver(finality, ORACLE, r);
        assertFalse(hub.snapshotValid(t0));
        assertEq(finality.invalidationRevision(), 1);
        r.revoked = false;
        router.deliver(finality, ORACLE, r);
        assertFalse(hub.snapshotValid(t0));
        assertEq(finality.invalidationRevision(), 1);
    }

    function testChainAdditionFreezesNewBoundaryAndKeepsOpenedEpoch() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        FinalizedCheckpointReceiver second = new FinalizedCheckpointReceiver(
            10, bytes32("canonical OP"), address(exporter), address(exporter).codehash, verifier, 10 days
        );
        hub.addChain(10, second);
        assertTrue(hub.snapshotValid(t0));
        assertEq(hub.snapshotTime(), 0);
        (, bool known,,) = hub.snapshot(WALLET);
        assertFalse(known);
        vm.expectRevert();
        hub.addChain(10, second);
    }

    function testVerifierAdmittedLaterCannotInvalidatePreviouslyOpenedEpoch() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        bytes32 hash = keccak256("future chain block");
        bytes32 root = keccak256("future chain root");
        bytes32 witness = keccak256("received proof boundary");
        uint64 checkpointTime = uint64(block.timestamp);
        bytes32 network = keccak256("future chain identity");
        ReceivedFinalityClientBoundary client =
            new ReceivedFinalityClientBoundary(finality, 999, network, keccak256(abi.encode(hash, root, checkpointTime, witness)));
        finality.pinVerifierPolicy(
            999, network, address(client), address(client).codehash, finality.CLIENT_INTERFACE_VERSION()
        );
        finality.installVerifierPolicy(
            999, network, address(client), address(client).codehash, finality.CLIENT_INTERFACE_VERSION()
        );
        assertTrue(hub.snapshotValid(t0));
        _observe(t0 + 900, 250e8, 250e8, 250e8, 250e8, 0);
        client.prove(hash, root, checkpointTime, true, witness);
        assertTrue(hub.snapshotValid(t0));
        assertTrue(hub.snapshotValid(t0 + 900)); // The new policy has never supplied this electorate.
    }

    function testContractAccountsAreNotAssumedSameControllerAcrossChains() public {
        vm.etch(WALLET, hex"60006000f3");
        local.set(WALLET, _x(t0, 250e8, 250e8, 0));
        C.Exposure memory x = _x(t0, 250e8, 250e8, 0);
        remote.set(WALLET, x);
        vm.chainId(8453);
        (bytes32 key,) = exporter.publishExposure(WALLET, t0);
        vm.chainId(42161);
        (FinalizedCheckpointReceiver.Proof memory p, FinalizedStateProofVerifier.State memory account) = _proof(
            key, exporter.commitments(key), address(exporter), bytes32("contract account"), uint64(block.timestamp)
        );
        vm.expectRevert();
        hub.submitExposure(8453, WALLET, x, p, account);
    }

    function testThresholdCrossChainSixHourEvidenceConsumesExactlyOneWeek() public {
        uint64 first = t0 + 900; // first full common epoch after chain activation at t0 + 1
        for (uint64 i; i <= 28; ++i) {
            _observe(first + i * 6 hours, 200e8, 249e8, 250e8, 250e8, 0);
            (,,, uint64 used) = hub.snapshot(WALLET);
            assertEq(used, i * 6 hours);
        }
        _observe(first + 7 days + 6 hours, 200e8, 250e8, 250e8, 250e8, 0);
        (,,, uint64 finalUsed) = hub.snapshot(WALLET);
        assertEq(finalUsed, 7 days);
    }

    function testThresholdCrossChainChangesAndGapsRequireNewPair() public {
        _observe(t0, 100e8, 200e8, 250e8, 250e8, 0);
        _observe(t0 + 6 hours, 100e8, 200e8, 250e8, 250e8, 1);
        _observe(t0 + 12 hours, 100e8, 200e8, 240e8, 250e8, 1);
        _observe(t0 + 20 hours, 100e8, 200e8, 240e8, 250e8, 1);
        (,,, uint64 used) = hub.snapshot(WALLET);
        assertEq(used, 0);
        _observe(t0 + 26 hours, 100e8, 200e8, 240e8, 250e8, 1);
        (,,, used) = hub.snapshot(WALLET);
        assertEq(used, 6 hours);
    }

    function testPriceBearingGapDoesNotConsumeUnobservedSevenDays() public {
        _observe(t0, 100e8, 100e8, 250e8, 250e8, 0);
        _observe(t0 + 7 days, 100e8, 100e8, 250e8, 250e8, 0);
        (,,, uint64 used) = hub.snapshot(WALLET);
        assertEq(used, 0);
        _observe(t0 + 7 days + 900, 100e8, 100e8, 250e8, 250e8, 0);
        (,,, used) = hub.snapshot(WALLET);
        assertEq(used, 900);
    }

    function testFinancialBoundaryErrorsPropagateAsUnknownNotFalseFraud() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        vm.mockCallRevert(
            address(finality),
            abi.encodeWithSelector(finality.exposureInvalidationRevisionThrough.selector, hub.epochPolicyCount(t0)),
            abi.encodeWithSignature("TransportUnavailable()")
        );
        vm.expectRevert();
        hub.snapshotValid(t0);
    }

    function testExpiredCommonReferenceStopsNewBallotsWithoutRewritingOpenedSnapshot() public {
        vm.mockCall(address(receiver), abi.encodeWithSelector(receiver.maxLag.selector), abi.encode(uint64(30 minutes)));
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        assertEq(hub.snapshotTime(), t0);
        assertEq(hub.epochFreshUntil(t0), t0 + 30 minutes);
        vm.warp(t0 + 30 minutes + 1);
        assertEq(hub.snapshotTime(), 0);
        assertTrue(hub.snapshotValid(t0));
        (uint256 weight, bool known) = hub.votingCapitalAt(WALLET, hub.votingRevision(), t0);
        assertTrue(known);
        assertEq(weight, 500e8);
    }

    function testSeventeenChainsUseBoundedSumAndAgeingPages() public {
        local.set(WALLET, _x(t0, 250e8, 250e8, 0));
        _remote(t0, 250e8, 250e8, 0);
        RollupStateOracle.Source memory baseSource = source;
        for (uint256 i; i < 16; ++i) {
            uint256 chain = 10000 + i;
            bytes32 network = keccak256(abi.encode("network identity", chain));
            source = RollupStateOracle.Source(chain, network, 1, address(this), address(this).codehash);
            finality.installPolicy(source);
            GovernanceCheckpointJournal journal = new GovernanceCheckpointJournal(address(remote), address(0), network);
            FinalizedCheckpointReceiver target = new FinalizedCheckpointReceiver(
                chain, network, address(journal), address(journal).codehash, verifier, 10 days
            );
            hub.addChain(chain, target);
            C.Exposure memory x = _x(t0, 0, 0, 0);
            remote.set(WALLET, x);
            vm.chainId(chain);
            (bytes32 key,) = journal.publishExposure(WALLET, t0);
            vm.chainId(42161);
            (FinalizedCheckpointReceiver.Proof memory p, FinalizedStateProofVerifier.State memory account) = _proof(
                key,
                journal.commitments(key),
                address(journal),
                keccak256(abi.encode("page", chain)),
                uint64(block.timestamp)
            );
            hub.submitExposure(chain, WALLET, x, p, account);
        }
        source = baseSource;
        assertFalse(hub.sealEpoch(t0, 16));
        assertTrue(hub.sealEpoch(t0, 16));
        uint256 before = gasleft();
        assertFalse(hub.refreshAt(WALLET, t0, 16));
        assertLt(before - gasleft(), 4500000);
        (, bool known,,) = hub.snapshot(WALLET);
        assertFalse(known);
        before = gasleft();
        assertFalse(hub.refreshAt(WALLET, t0, 16));
        assertLt(before - gasleft(), 4500000);
        before = gasleft();
        assertTrue(hub.refreshAt(WALLET, t0, 16));
        assertLt(before - gasleft(), 4500000);
        (uint256 value, bool valid,,) = hub.snapshot(WALLET);
        assertEq(value, 500e8);
        assertTrue(valid);
    }

    address private constant THIRD_ROTATION_WALLET = address(0xC0FFEE);

    function _rotationRound(uint64 timestamp, uint256 oldValue, uint256 newValue) private {
        _rotationRoundAt(timestamp, timestamp + 1, oldValue, newValue);
    }

    function _rotationRoundAt(uint64 timestamp, uint64 arrival, uint256 oldValue, uint256 newValue) private {
        _rotationRoundWithHolders(timestamp, arrival, oldValue, newValue, true);
    }

    function _rotationRoundWithHolders(
        uint64 timestamp, uint64 arrival, uint256 oldValue, uint256 newValue, bool refreshPredecessor
    ) private {
        vm.warp(arrival);
        vm.roll(block.number + 1);
        local.set(WALLET, _x(timestamp, oldValue, oldValue == 0 ? 0 : 500e8, 0));
        local.set(SECOND, _x(timestamp, newValue, 500e8, 0));
        local.set(THIRD_ROTATION_WALLET, _x(timestamp, 300e8, 500e8, 0));
        _stagedProof(hub, WALLET, _x(timestamp, oldValue, oldValue == 0 ? 0 : 500e8, 0));
        _stagedProof(hub, SECOND, _x(timestamp, newValue, 500e8, 0));
        _stagedProof(hub, THIRD_ROTATION_WALLET, _x(timestamp, 300e8, 500e8, 0));
        assertTrue(hub.sealEpoch(timestamp, 16));
        if (refreshPredecessor) assertTrue(hub.refreshAt(WALLET, timestamp, 16));
        assertTrue(hub.refreshAt(SECOND, timestamp, 16));
        assertTrue(hub.refreshAt(THIRD_ROTATION_WALLET, timestamp, 16));
    }

    function _rotationPair() private returns (uint256 seat, uint64 last) {
        for (uint64 i; i < 3; ++i) {
            last = t0 + i * 7 days;
            _rotationRound(last, 300e8, 300e8);
            membership.observe(THIRD_ROTATION_WALLET);
            membership.observe(WALLET);
            membership.observe(SECOND);
        }
        seat = membership.admit(WALLET);
        assertTrue(membership.qualified(SECOND));
    }

    function testFundedRemoteRotationNeedsNoSameSecondCheckpointAndChargesNothing() public {
        (uint256 seat, uint64 latest) = _rotationPair();
        assertEq(membership.openingHorizon(WALLET), latest);
        vm.warp(latest + 600);
        membership.rotate(seat, SECOND);
        assertEq(membership.openingHorizon(SECOND), 0);
        assertEq(membership.toleranceUsed(SECOND), 0);
        _rotationRound(latest + 900, 300e8, 300e8);
        assertEq(membership.toleranceUsed(SECOND), 0);
        assertTrue(membership.isEligibleMember(SECOND));
    }

    function testLateConfirmedOldWalletDebtIsCarriedExactlyOnceAndRechargeClearsIt() public {
        (uint256 seat, uint64 latest) = _rotationPair();
        uint64 low = latest + 900;
        _rotationRound(low, 100e8, 300e8);
        membership.observe(WALLET);
        membership.observe(SECOND);
        vm.warp(low + 600);
        membership.rotate(seat, SECOND);
        assertEq(membership.toleranceUsed(SECOND), 0);
        _rotationRound(low + 900, 100e8, 300e8);
        assertEq(membership.toleranceUsed(SECOND), 600);
        membership.observe(SECOND);
        assertEq(membership.toleranceUsed(SECOND), 600);
        _rotationRound(low + 1800, 300e8, 300e8);
        membership.observe(SECOND);
        for (uint64 i = 1; i <= 2; ++i) {
            _rotationRound(low + 1800 + 7 days * i, 300e8, 300e8);
            membership.observe(SECOND);
        }
        assertEq(membership.toleranceUsed(SECOND), 0);
        assertTrue(membership.isEligibleMember(SECOND));
    }

    function testLatePredecessorProofPreservesNewlyRechargedBudget() public {
        (uint256 seat, uint64 ref) = _rotationPair();
        ref += 900;
        _rotationRound(ref, 0, 300e8);
        membership.observe(SECOND);
        vm.warp(ref + 600);
        membership.rotate(seat, SECOND);
        uint64 handoff = ref + 600;
        for (uint64 i; i < 5; ++i) {
            ref += i < 3 ? 900 : uint64(7 days);
            _rotationRoundWithHolders(ref, ref + 1, 0, i < 2 ? 100e8 : 300e8, false);
            membership.observe(SECOND);
            if (i == 1) assertEq(membership.toleranceUsed(SECOND), 900);
        }
        // The most the predecessor could still owe was 600 seconds, below one week.
        assertEq(membership.toleranceUsed(SECOND), 0);
        assertTrue(hub.refreshAt(WALLET, ref, 16));
        assertEq(hub.insufficientAtTime(WALLET, handoff), 600);
        assertEq(membership.toleranceUsed(SECOND), 0);
    }

    function testDelayedLossesAcrossHandoffHonorRegistryPauseAtEconomicTime() public {
        (uint256 seat, uint64 ref) = _rotationPair();
        GovernanceRegistryMock pauseRegistry = new GovernanceRegistryMock(address(this));
        membership.installRegistry(IGovernanceLifecycleRegistry(address(pauseRegistry)));
        ref += 900;
        _rotationRound(ref, 100e8, 300e8);
        membership.observe(SECOND);
        pauseRegistry.setNoSources(true); // One second after the predecessor became underfunded.
        vm.warp(ref + 600);
        membership.rotate(seat, SECOND);
        _rotationRoundAt(ref + 900, ref + 1800, 100e8, 100e8);
        membership.observe(SECOND);
        assertEq(membership.toleranceUsed(SECOND), 1);
        _rotationRoundAt(ref + 1800, ref + 2700, 100e8, 100e8);
        assertEq(membership.toleranceUsed(SECOND), 1);
        membership.observe(SECOND);
        assertEq(membership.toleranceUsed(SECOND), 1);
    }

    function testSevenDayAsyncHandoffAndFixedRechargeMilestone() public {
        uint64 lag = 7 days + 1;
        uint64 ref;
        for (uint64 i; i < 3; ++i) {
            ref = t0 + 7 days * i;
            _rotationRoundAt(ref, ref + lag, 300e8, 300e8);
            membership.observe(WALLET);
            membership.observe(SECOND);
        }
        uint256 seat = membership.admit(WALLET);
        ref += 7 days + 900;
        _rotationRoundAt(ref, ref + lag, 300e8, 300e8);
        membership.observe(SECOND);
        membership.rotate(seat, SECOND);
        assertEq(membership.toleranceUsed(SECOND), 0);
        uint64 handoff = uint64(block.timestamp);
        uint64 clock = membership.financialClock(SECOND);
        (, uint64 segment,) = membership.timeHistory().walletClocks(clock);
        (address predecessor,, uint64 through) = membership.timeHistory().handoffSegments(segment);
        assertEq(predecessor, WALLET);
        assertEq(through, handoff);
        vm.warp(handoff + 1);
        uint64 revision_ = membership.revisionAtTime(handoff);
        vm.expectRevert(abi.encodeWithSelector(GovernanceTimeHistory.FinancialHistoryNeeded.selector, WALLET, handoff));
        membership.attendanceGroupAtClose(seat, 1, revision_, handoff, 0);
        // Both funded until the transfer. A later proof releases all uncertainty.
        ref += 8 days;
        _rotationRoundAt(ref, ref + lag, 300e8, 100e8);
        assertEq(membership.attendanceGroupAtClose(seat, 1, revision_, handoff, 0), 1);
        membership.observe(SECOND);
        ref += 900;
        _rotationRoundAt(ref, ref + lag, 300e8, 100e8);
        membership.observe(SECOND);
        assertEq(membership.toleranceUsed(SECOND), 900);
        for (uint64 i; i < 3; ++i) {
            ref += i == 0 ? 900 : uint64(7 days);
            _rotationRoundAt(ref, ref + lag, 300e8, 300e8);
            membership.observe(SECOND);
        }
        assertEq(membership.toleranceUsed(SECOND), 0);
        (uint64 cutoff,,) = membership.timeHistory().walletClocks(membership.financialClock(SECOND));
        assertEq(cutoff, ref, "recharge starts at the attested third milestone");
    }

    function testSecondUnprovedHandoffWaitsForPredecessorAndReturnUsesFreshBinding() public {
        (uint256 seat, uint64 ref) = _rotationPair();
        vm.warp(ref + 600);
        membership.rotate(seat, SECOND);
        vm.warp(ref + 601);
        vm.expectRevert(abi.encodeWithSelector(GovernanceTimeHistory.FinancialHistoryNeeded.selector, WALLET, ref + 600));
        membership.rotate(seat, THIRD_ROTATION_WALLET);
        // The old wallet must qualify again before it can take the seat back.
        for (uint64 i; i < 3; ++i) {
            ref += i == 0 ? 900 : uint64(7 days);
            _rotationRound(ref, 300e8, 300e8);
            membership.observe(WALLET);
        }
        assertTrue(membership.qualified(WALLET));
        vm.warp(ref + 600);
        uint64 before = membership.revision();
        membership.rotate(seat, WALLET);
        assertEq(membership.memberSeat(WALLET), seat);
        assertEq(membership.revision(), before + 3, "close, rebind and write a fresh budget");
        assertEq(membership.toleranceUsed(WALLET), 0);
        assertTrue(membership.isEligibleMember(WALLET));
    }

    function testFourHundredFiftyDoesNotStartAdmissionButDoesNotConsumeMemberGrace() public {
        _observe(t0, 225e8, 225e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        GovernanceMembership.Qualification memory q = membership.account(WALLET);
        assertEq(q.stage, 0);
        _observe(t0 + 900, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days + 900, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 14 days + 900, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        membership.admit(WALLET);
        _observe(t0 + 14 days + 1800, 225e8, 225e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 21 days + 1800, 225e8, 225e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        assertTrue(membership.isEligibleMember(WALLET));
        assertEq(membership.toleranceUsed(WALLET), 0);
    }

    function testFiveCumulativeMissesExcludeExteriorAndFounderRemainsExempt() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 14 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        membership.admit(WALLET);
        missed = 4;
        assertTrue(membership.isEligibleMember(WALLET));
        missed = 5;
        membership.observe(WALLET);
        assertFalse(membership.isEligibleMember(WALLET));
        assertTrue(membership.isEligibleMember(FOUNDER));
        assertFalse(membership.observe(FOUNDER));
        vm.expectRevert();
        membership.admit(FOUNDER);
    }

    function testPartialPriceLowGraceIsRechargedOnlyAfterThreeNewQualifiedMilestones() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 14 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        membership.admit(WALLET);
        uint64 checkpointTime = t0 + 14 days + 900;
        _observe(checkpointTime, 100e8, 100e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(checkpointTime + 900, 100e8, 100e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 900);
        _observe(checkpointTime + 1800, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 900);
        _observe(checkpointTime + 7 days + 1800, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 900);
        _observe(checkpointTime + 14 days + 1800, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 0);
    }

    function testActualMembershipUnixPeriodExportAndRemoteRebateProof() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 14 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        membership.admit(WALLET);
        uint64 from = uint64(block.timestamp + 1);
        uint64 until = t0 + 14 days + 900;
        _observe(until, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        bytes32 arbNetwork = bytes32("Arbitrum canonical identity");
        GovernanceCheckpointJournal membershipExport =
            new GovernanceCheckpointJournal(address(local), address(membership), arbNetwork);
        // The export existed before this claim: it reads actual historical
        // membership periods, not deployment or block numbers on the remote chain.
        (bytes32 key, C.Eligibility memory x) = membershipExport.publishEligibility(WALLET, from, until);
        assertTrue(x.eligible);
        assertEq(x.epoch, 1);
        // Exercise revocation with a revocable-policy fixture; a confirmed
        // Nitro policy is intentionally irrevocable at the receipt boundary.
        source = RollupStateOracle.Source(42161, arbNetwork, 1, address(this), address(this).codehash);
        finality.installPolicy(source);
        FinalizedCheckpointReceiver arbReceiver = new FinalizedCheckpointReceiver(
            42161, arbNetwork, address(membershipExport), address(membershipExport).codehash, verifier, 10 days
        );
        GovernanceEligibilityMirror mirror = new GovernanceEligibilityMirror(arbReceiver, principalWitness);
        vm.expectRevert();
        mirror.eligibleThroughoutPeriod(WALLET, 900000, 900001, from, until);
        assertTrue(membershipExport.commitments(key) != 0);
        (bytes memory header, bytes memory child, bytes[] memory nodes) = _identity(WALLET, until, 900001, true);
        (, bool portable) = membershipExport.publishRebateIdentity(WALLET, from, until, header, child, nodes);
        assertTrue(portable);
        (FinalizedCheckpointReceiver.Proof memory p, GovernanceEligibilityMirror.SourceIdentity memory identity) =
            _rebateProof(membershipExport, x, true, keccak256("eligibility checkpoint"));
        GovernanceEligibilityMirror.SourceIdentity memory unknown;
        assertTrue(mirror.submit(x, p, unknown));
        vm.expectRevert();
        mirror.eligibleThroughoutPeriod(WALLET, 900000, 900001, from, until);
        assertTrue(mirror.submit(x, p, identity));
        assertFalse(mirror.submit(x, p, identity));
        vm.expectRevert();
        mirror.eligibleThroughoutPeriod(WALLET, 900000, 900001, from, until);
        assertTrue(mirror.submitLocalIdentity(WALLET, header, nodes));
        assertFalse(mirror.submitLocalIdentity(WALLET, header, nodes));
        assertTrue(mirror.eligibleThroughoutPeriod(WALLET, 900000, 900001, from, until));
        RollupStateOracle.Root memory revoked = rootInfo[p.state.blockHash];
        revoked.revoked = true;
        router.deliver(finality, ORACLE, revoked);
        vm.expectRevert();
        mirror.eligibleThroughoutPeriod(WALLET, 900000, 900001, from, until);
        (FinalizedCheckpointReceiver.Proof memory fresh, GovernanceEligibilityMirror.SourceIdentity memory replacement) =
            _rebateProof(membershipExport, x, true, keccak256("replacement finalized checkpoint"));
        assertTrue(mirror.submit(x, fresh, replacement));
        vm.expectRevert();
        mirror.eligibleThroughoutPeriod(WALLET, 1, 2, from, until);
        assertTrue(mirror.eligibleThroughoutPeriod(WALLET, 900000, 900001, from, until));
        C.Eligibility memory lie = x;
        lie.eligible = false;
        vm.expectRevert();
        mirror.submit(lie, fresh, replacement);
        // A code change after closing cannot revoke an acquired share.
        vm.etch(WALLET, hex"60006000f3");
        assertTrue(mirror.eligibleThroughoutPeriod(WALLET, 900000, 900001, from, until));
    }

    function testNewerReferenceCannotGriefAnInProgressBoundedRound() public {
        local.set(WALLET, _x(t0, 250e8, 250e8, 0));
        _remote(t0, 250e8, 250e8, 0);
        assertTrue(hub.sealEpoch(t0, 16));
        assertFalse(hub.refreshAt(WALLET, t0, 1));
        uint64 next = t0 + 900;
        vm.warp(next + 1);
        local.set(WALLET, _x(next, 250e8, 250e8, 0));
        _remote(next, 250e8, 250e8, 0);
        assertTrue(hub.sealEpoch(next, 16));
        assertFalse(hub.refreshAt(WALLET, next, 16));
        assertTrue(hub.refreshAt(WALLET, t0, 1));
        assertTrue(hub.refreshAt(WALLET, next, 16));
        assertEq(hub.observationTimestamp(WALLET), next);
    }

    function testRemoteExposureCanBeReprovedAfterRevocationAndNotBefore() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        C.Exposure memory x = remote.historicalExposure(WALLET, t0);
        bytes32 key = C.exposureKey(WALLET, t0);
        (FinalizedCheckpointReceiver.Proof memory fresh, FinalizedStateProofVerifier.State memory account) = _proof(
            key,
            exporter.commitments(key),
            address(exporter),
            keccak256("new finalized root same exposure"),
            uint64(block.timestamp)
        );
        assertFalse(hub.submitExposure(8453, WALLET, x, fresh, account));
        RollupStateOracle.Root memory revoked = rootInfo[keccak256(abi.encode(t0, uint64(2)))];
        revoked.revoked = true;
        router.deliver(finality, ORACLE, revoked);
        assertTrue(hub.submitExposure(8453, WALLET, x, fresh, account));
        assertFalse(hub.submitExposure(8453, WALLET, x, fresh, account));
        assertFalse(hub.snapshotValid(t0)); // A replacement cannot resurrect a frozen ballot.
    }

    function testReceiverFactoryBuildsActualVerifierWithIndependentProvenance() public {
        GovernanceMultichainFactory factory = new GovernanceMultichainFactory(address(this), finality);
        vm.prank(address(0xB0B));
        FinalizedCheckpointReceiver built =
            factory.createCheckpointReceiver(8453, NETWORK, address(exporter), address(exporter).codehash, 10 days);
        assertTrue(factory.isReceiver(address(built)));
        assertEq(address(built.verifier()), address(factory.verifier()));
        assertEq(address(factory.verifier().roots()), address(finality));
        assertEq(built.sourceJournal(), address(exporter));
        assertEq(
            address(
                factory.createCheckpointReceiver(8453, NETWORK, address(exporter), address(exporter).codehash, 10 days)
            ),
            address(built)
        );
        address proofReceiver = address(
            factory.createProofReceiver(address(this), 8453, NETWORK, address(exporter), address(exporter).codehash)
        );
        assertTrue(factory.isProofReceiver(proofReceiver));
        assertEq(
            address(
                factory.createProofReceiver(address(this), 8453, NETWORK, address(exporter), address(exporter).codehash)
            ),
            proofReceiver
        );
        assertFalse(factory.isReceiver(address(receiver))); // Even matching getters confer no deployment provenance.
        vm.expectRevert();
        factory.createCheckpointReceiver(42161, NETWORK, address(exporter), address(exporter).codehash, 10 days);
        vm.expectRevert();
        factory.createCheckpointReceiver(8453, NETWORK, address(exporter), address(exporter).codehash, 11 days);
        assertLe(address(factory).code.length, 24_576);
    }

    function testUnixCheckpointRemainsIdempotentAfterMemberReadmission() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 14 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        membership.admit(WALLET);
        uint64 from = uint64(block.timestamp + 1);
        uint64 until = t0 + 14 days + 900;
        _observe(until, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        GovernanceCheckpointJournal membershipExport = new GovernanceCheckpointJournal(
            address(local), address(membership), bytes32("Arbitrum canonical identity")
        );
        (bytes32 key, C.Eligibility memory original) = membershipExport.publishEligibility(WALLET, from, until);
        assertEq(original.epoch, 1);
        vm.prank(WALLET);
        membership.resign();
        _observe(until + 900, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(until + 7 days + 900, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(until + 14 days + 900, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        membership.admit(WALLET);
        assertEq(membership.membershipEpoch(2), 2);
        (bytes32 same, C.Eligibility memory replay) = membershipExport.publishEligibility(WALLET, from, until);
        assertEq(same, key);
        assertEq(keccak256(abi.encode(original)), keccak256(abi.encode(replay)));
    }

    function testFuzzAggregationDoesNotDependOnHowFiveHundredIsSplit(uint256 amount) public {
        amount = bound(amount, 0, 500e8);
        _observe(t0, amount, 500e8 - amount, amount, 500e8 - amount, 0);
        (uint256 value, bool valid,,) = hub.snapshot(WALLET);
        assertTrue(valid);
        assertEq(value, 500e8);
        membership.observe(WALLET);
        GovernanceMembership.Qualification memory q = membership.account(WALLET);
        assertEq(q.stage, 1);
    }

    function testChangedChainsCannotMaskEachOthersFullWithdrawalAndRedeposit() public {
        _observe(t0, 500e8, 500e8, 500e8, 500e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days, 500e8, 500e8, 500e8, 500e8, 1);
        membership.observe(WALLET);
        GovernanceMembership.Qualification memory q = membership.account(WALLET);
        assertEq(q.stage, 1);
        assertEq(q.milestoneAt, t0 + 7 days);
    }

    function testStableOtherChainFiveHundredPreservesQualificationDuringExtraCapitalMove() public {
        _observe(t0, 100e8, 500e8, 100e8, 500e8, 0);
        membership.observe(WALLET);
        uint64 checkpointTime = t0 + 7 days;
        vm.warp(checkpointTime + 1);
        vm.roll(block.number + 1);
        local.set(WALLET, _x(checkpointTime, 100e8, 100e8, 1));
        _remote(checkpointTime, 500e8, 500e8, 0);
        hub.sealEpoch(checkpointTime, 16);
        hub.refreshAt(WALLET, checkpointTime, 16);
        membership.observe(WALLET);
        GovernanceMembership.Qualification memory q = membership.account(WALLET);
        assertEq(q.stage, 2);
    }

    function testDustCyclesCannotEraseSevenDaysOfProvenEmptyCapital() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 7 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        _observe(t0 + 14 days, 250e8, 250e8, 250e8, 250e8, 0);
        membership.observe(WALLET);
        membership.admit(WALLET);
        uint64 empty = t0 + 14 days + 900;
        _observe(empty, 0, 0, 0, 0, 1);
        membership.observe(WALLET);
        uint64 next = empty + 7 days;
        vm.warp(next + 1);
        vm.roll(block.number + 1);
        C.Exposure memory l = _x(next, 0, 0, 2);
        l.zeroSeconds = t0 + 7 days - 10;
        local.set(WALLET, l);
        C.Exposure memory r = _x(next, 0, 0, 2);
        r.zeroSeconds = t0 + 7 days - 10;
        _remoteValue(r);
        hub.sealEpoch(next, 16);
        hub.refreshAt(WALLET, next, 16);
        membership.observe(WALLET);
        assertEq(membership.toleranceUsed(WALLET), 7 days - 20);
        assertTrue(membership.isEligibleMember(WALLET));
        next += 900;
        vm.warp(next + 1);
        vm.roll(block.number + 1);
        l = _x(next, 0, 0, 3);
        l.zeroSeconds = t0 + 7 days + 900 - 20;
        local.set(WALLET, l);
        r = _x(next, 0, 0, 3);
        r.zeroSeconds = t0 + 7 days + 900 - 20;
        _remoteValue(r);
        hub.sealEpoch(next, 16);
        hub.refreshAt(WALLET, next, 16);
        membership.observe(WALLET);
        assertFalse(membership.isEligibleMember(WALLET));
        assertTrue(membership.isEligibleMember(FOUNDER));
    }

    function testNewChainCannotBreakZeroCounterBaselineOrRewriteOldSnapshot() public {
        _observe(t0, 250e8, 250e8, 250e8, 250e8, 0);
        uint64 checkpointTime = t0 + 900;
        vm.warp(checkpointTime + 1);
        vm.roll(block.number + 1);
        local.set(WALLET, _x(checkpointTime, 250e8, 250e8, 0));
        _remote(checkpointTime, 250e8, 250e8, 0);
        bytes32 network = bytes32("new OP network");
        source = RollupStateOracle.Source(10, network, 1, address(this), address(this).codehash);
        finality.installPolicy(source);
        GovernanceCheckpointJournal journal = new GovernanceCheckpointJournal(address(remote), address(0), network);
        FinalizedCheckpointReceiver target = new FinalizedCheckpointReceiver(
            10, network, address(journal), address(journal).codehash, verifier, 10 days
        );
        hub.addChain(10, target);
        C.Exposure memory x = _x(checkpointTime, 0, 0, 0);
        x.zeroSeconds = checkpointTime;
        remote.set(WALLET, x);
        vm.chainId(10);
        (bytes32 key,) = journal.publishExposure(WALLET, checkpointTime);
        vm.chainId(42161);
        (FinalizedCheckpointReceiver.Proof memory p, FinalizedStateProofVerifier.State memory account) = _proof(
            key,
            journal.commitments(key),
            address(journal),
            keccak256("new OP finalized state"),
            uint64(block.timestamp)
        );
        hub.submitExposure(10, WALLET, x, p, account);
        assertTrue(hub.sealEpoch(checkpointTime, 16));
        assertTrue(hub.refreshWork(WALLET, checkpointTime, 16));
        assertTrue(hub.refreshAt(WALLET, checkpointTime, 16));
        (uint256 value, bool valid,, uint64 low) = hub.snapshot(WALLET);
        assertEq(value, 500e8);
        assertTrue(valid);
        assertEq(low, 0);
        assertTrue(hub.snapshotValid(t0));
    }

    function testCanonicalNonmemberProofReleasesContractWalletFractionWithoutIdentityInference() public {
        bytes32 arbNetwork = bytes32("Arbitrum canonical identity");
        GovernanceCheckpointJournal membershipExport =
            new GovernanceCheckpointJournal(address(local), address(membership), arbNetwork);
        vm.etch(WALLET, hex"60006000f3");
        (bytes32 key, C.Eligibility memory x) = membershipExport.publishEligibility(WALLET, t0 - 900, t0);
        assertFalse(x.eligible);
        source = RollupStateOracle.Source(42161, arbNetwork, 2, address(this), address(this).codehash);
        finality.installPolicy(source);
        FinalizedCheckpointReceiver arbReceiver = new FinalizedCheckpointReceiver(
            42161, arbNetwork, address(membershipExport), address(membershipExport).codehash, verifier, 10 days
        );
        GovernanceEligibilityMirror mirror = new GovernanceEligibilityMirror(arbReceiver, principalWitness);
        (FinalizedCheckpointReceiver.Proof memory p,) = _proof(
            key,
            membershipExport.commitments(key),
            address(membershipExport),
            keccak256("known nonmember contract"),
            uint64(block.timestamp)
        );
        GovernanceEligibilityMirror.SourceIdentity memory unknown;
        assertTrue(mirror.submit(x, p, unknown));
        assertFalse(mirror.eligibleThroughoutPeriod(WALLET, 1, 2, t0 - 900, t0));
        x.eligible = true;
        vm.expectRevert();
        mirror.submit(x, p, unknown);
    }

    function _membershipMirror(GovernanceCheckpointJournal journal) private returns (GovernanceEligibilityMirror) {
        bytes32 network = journal.network();
        source = RollupStateOracle.Source(42161, network, 1, address(this), address(this).codehash);
        finality.installPolicy(source);
        return new GovernanceEligibilityMirror(new FinalizedCheckpointReceiver(
            42161, network, address(journal), address(journal).codehash, verifier, 10 days), principalWitness);
    }

    function _fundRebate(GovernanceEligibilityMirror mirror, address wallet, uint64 from, uint64 until)
        private returns (GovernanceFeeRebate escrow, RebateTestToken token, uint64 closingBlock)
    {
        vm.warp(from);
        token = new RebateTestToken();
        escrow = new GovernanceFeeRebate(address(this), address(this), address(mirror), address(this), token, new RebateTestToken(), 1000, address(0), address(0));
        escrow.setShares(wallet, 100);
        vm.warp(until);
        closingBlock = uint64(vm.getBlockNumber() + 1);
        vm.roll(closingBlock);
        token.approve(address(escrow), 10_000);
        escrow.recordRevenue(address(token), 10_000);
        escrow.recordFees(100_000, 0, 10_000, 0);
        vm.roll(closingBlock + 1);
        vm.warp(until + 1);
    }

    function testRemoteFundedContractMemberReleasesOnlyItsCommissionAfterIdentityProof() public {
        vm.etch(WALLET, hex"6000");
        GovernanceMembership nativeMember = new GovernanceMembership(WALLET, address(0xF002), address(this), IGovernanceExposureJournal(address(local)));
        membership = nativeMember;
        nativeMember.configureGovernance(address(this));
        GovernanceCheckpointJournal journal = new GovernanceCheckpointJournal(address(local), address(nativeMember), bytes32("rebate source"));
        GovernanceEligibilityMirror mirror = _membershipMirror(journal);
        uint64 from = uint64(block.timestamp + 1);
        uint64 until = from + 60;
        (GovernanceFeeRebate escrow,,) = _fundRebate(mirror, WALLET, from, until);
        vm.etch(WALLET, hex""); // The source admission was native for this entire epoch.
        (, C.Eligibility memory x) = journal.publishEligibility(WALLET, from, until);
        assertTrue(x.eligible);
        assertEq(x.epoch, 1);
        (, bool portable) = journal.publishRebateIdentity(WALLET, from, until, "", "", new bytes[](0));
        assertFalse(portable);
        (FinalizedCheckpointReceiver.Proof memory p, GovernanceEligibilityMirror.SourceIdentity memory identity) =
            _rebateProof(journal, x, false, keccak256("native founder period"));
        GovernanceEligibilityMirror.SourceIdentity memory unknown;
        assertTrue(mirror.submit(x, p, unknown));
        assertEq(escrow.settle(WALLET, 1), 0);
        assertEq(escrow.reserved0(), 2000);
        assertEq(escrow.nextLot(WALLET), 1);
        assertEq(collectedCommission, 8000);
        assertTrue(mirror.submit(x, p, identity));
        assertEq(escrow.settle(WALLET, 1), 1);
        assertEq(collectedCommission, 10000);
        assertEq(escrow.claimable0(WALLET), 0);
        assertEq(escrow.reserved0(), 0);
        assertEq(escrow.settle(WALLET, 1), 0);
    }

    function testRemoteEligibleLotPaysFixedBeneficiaryAfterCodeChanges() public {
        GovernanceCheckpointJournal journal = new GovernanceCheckpointJournal(address(local), address(membership), bytes32("rebate source"));
        GovernanceEligibilityMirror mirror = _membershipMirror(journal);
        uint64 from = uint64(block.timestamp + 1);
        uint64 until = from + 60;
        (GovernanceFeeRebate escrow, RebateTestToken token, uint64 height) = _fundRebate(mirror, FOUNDER, from, until);
        (, C.Eligibility memory x) = journal.publishEligibility(FOUNDER, from, until);
        (bytes memory header, bytes memory child, bytes[] memory nodes) = _identity(FOUNDER, until, height, true);
        vm.etch(FOUNDER, hex"6000");
        (, bool portable) = journal.publishRebateIdentity(FOUNDER, from, until, header, child, nodes);
        assertTrue(portable);
        (FinalizedCheckpointReceiver.Proof memory p, GovernanceEligibilityMirror.SourceIdentity memory identity) =
            _rebateProof(journal, x, true, keccak256("portable founder period"));
        mirror.submit(x, p, identity);
        assertEq(escrow.settle(FOUNDER, 1), 0);
        mirror.submitLocalIdentity(FOUNDER, header, nodes);
        assertEq(escrow.settle(FOUNDER, 1), 1);
        assertEq(escrow.claimable0(FOUNDER), 2000);
        assertEq(collectedCommission, 8000);
        vm.prank(SECOND);
        escrow.claimFor(FOUNDER);
        assertEq(token.balanceOf(FOUNDER), 2000);
        assertEq(token.balanceOf(SECOND), 0);
        assertEq(escrow.reserved0(), 0);
    }

    function testDestinationNativeAtExactLotBlockIsDecisiveAfterMembershipReceipt() public {
        GovernanceCheckpointJournal journal = new GovernanceCheckpointJournal(address(local), address(membership), bytes32("rebate source"));
        GovernanceEligibilityMirror mirror = _membershipMirror(journal);
        uint64 from = uint64(block.timestamp + 1);
        uint64 until = from + 60;
        vm.warp(until + 2);
        (bytes32 key, C.Eligibility memory x) = journal.publishEligibility(FOUNDER, from, until);
        assertTrue(x.eligible);
        (FinalizedCheckpointReceiver.Proof memory p,) = _proof(key, journal.commitments(key), address(journal), keccak256("source member"), uint64(block.timestamp));
        GovernanceEligibilityMirror.SourceIdentity memory unknown;
        mirror.submit(x, p, unknown);
        (bytes memory header,, bytes[] memory nodes) = _identity(FOUNDER, until, 41, false);
        assertTrue(mirror.submitLocalIdentity(FOUNDER, header, nodes));
        assertFalse(mirror.eligibleThroughoutPeriod(FOUNDER, 39, 41, from, until));
        vm.expectRevert();
        mirror.eligibleThroughoutPeriod(FOUNDER, 39, 42, from, until);
        // A legitimately empty state at the historical block is a portable local identity;
        // the source identity still needs its own finalized proof.
        assertTrue(mirror.submitLocalIdentity(SECOND, header, nodes));
        vm.expectRevert();
        mirror.eligibleThroughoutPeriod(SECOND, 39, 41, from, until);
    }

    function testSourceCodeAtClosingBoundaryIsIndependentOfCurrentCode() public {
        GovernanceCheckpointJournal journal = new GovernanceCheckpointJournal(address(local), address(membership), bytes32("rebate source"));
        uint64 from = uint64(block.timestamp + 1);
        uint64 until = from + 60;
        vm.warp(until + 3);
        assertEq(FOUNDER.code.length, 0);
        (bytes memory later, bytes memory afterLater, bytes[] memory nodes) = _identity(FOUNDER, until + 1, 43, false);
        vm.expectRevert();
        journal.publishRebateIdentity(FOUNDER, from, until, later, afterLater, nodes);
        (bytes memory header, bytes memory child, bytes[] memory closing) = _identity(FOUNDER, until, 41, false);
        (,bool portable) = journal.publishRebateIdentity(FOUNDER, from, until, header, child, closing);
        assertFalse(portable);
    }

    function testIdentityPeriodSurvivesWalletReuseWithSameNumericEpoch() public {
        GovernanceTimeHistory history = new GovernanceTimeHistory(address(local));
        vm.etch(WALLET, hex"6000");
        history.openPeriod(WALLET, 1);
        uint64 first = uint64(block.timestamp + 1);
        vm.warp(first + 1);
        history.closePeriod(WALLET, uint64(block.timestamp));
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(first + 2);
        vm.etch(WALLET, hex"");
        history.openPeriod(WALLET, 1);
        assertTrue(history.nativeIdentityAtTime(WALLET, first));
        assertFalse(history.nativeIdentityAtTime(WALLET, first + 3));
    }

    function testRuntimesFitEvmLimit() public view {
        assertLe(address(hub).code.length, 24_576);
        assertLe(address(finality).code.length, 24_576);
        assertLe(address(receiver).code.length, 24_576);
    }
}

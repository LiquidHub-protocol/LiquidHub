// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {EthereumFinalityOracle} from "../../src/multichain/EthereumFinalityOracle.sol";
import {RollupStateOracle} from "../../src/multichain/RollupStateOracle.sol";
import {CanonicalFinalityStore} from "../../src/multichain/CanonicalFinalityStore.sol";
import {FinalizedStateProofVerifier} from "../../src/FinalizedStateProofVerifier.sol";
import {GovernanceCCIPMessage} from "../../src/GovernanceChainReceiver.sol";

contract RouterFinalityBoundary {
    uint256 public constant FEE = 100000000000;
    bytes public lastData;

    function isChainSupported(uint64 selector) external pure returns (bool) {
        return selector == 4949039107694359620;
    }

    function getFee(uint64, GovernanceCCIPMessage.Outbound calldata) external pure returns (uint256) {
        return FEE;
    }

    function ccipSend(uint64, GovernanceCCIPMessage.Outbound calldata m) external payable returns (bytes32) {
        require(msg.value == FEE);
        lastData = m.data;
        return keccak256(m.data);
    }

    function deliver(CanonicalFinalityStore s, GovernanceCCIPMessage.Inbound calldata m) external {
        s.ccipReceive(m);
    }
}

contract OpAnchorBoundary {
    bool public valid = true;
    address public anchorGame = address(0xBEEF);
    bytes32 private claim;
    uint256 private number;

    function set(bytes32 c, uint256 n, bool v) external {
        claim = c;
        number = n;
        valid = v;
    }

    function isGameClaimValid(address game) external view returns (bool) {
        return game == anchorGame && valid;
    }

    function getAnchorRoot() external view returns (bytes32, uint256) {
        return (claim, number);
    }
}

contract NitroAnchorBoundary {
    bytes32 public latestConfirmed;

    function set(bytes32 h) external {
        latestConfirmed = h;
    }
}

/// @dev Explicit proof boundary for a future consensus implementation. Its
/// received code accepts only a fixed fixture commitment; this test exercises
/// the Store port, not a claim to implement an arbitrary chain's consensus.
contract ReceivedFinalityClientBoundary {
    CanonicalFinalityStore public immutable rootStore;
    uint256 public immutable sourceChainId;
    bytes32 public immutable sourceNetwork;
    bytes32 public constant interfaceVersion = keccak256("LIQUIDHUB_FINALITY_PROOF_CLIENT_V1");
    bytes32 private immutable commitment;

    constructor(CanonicalFinalityStore store, uint256 chain, bytes32 network, bytes32 claim) {
        rootStore = store;
        sourceChainId = chain;
        sourceNetwork = network;
        commitment = claim;
    }

    function prove(bytes32 blockHash, bytes32 root, uint64 checkpointTime, bool revoked, bytes32 witness) external {
        require(keccak256(abi.encode(blockHash, root, checkpointTime, witness)) == commitment);
        rootStore.acceptVerifiedRoot(sourceChainId, sourceNetwork, blockHash, root, checkpointTime, revoked);
    }
}

contract IrrevocableFinalityClientBoundary {
    CanonicalFinalityStore public immutable rootStore;
    uint256 public immutable sourceChainId;
    bytes32 public immutable sourceNetwork;
    bytes32 public constant interfaceVersion = keccak256("LIQUIDHUB_FINALITY_PROOF_CLIENT_IRREVOCABLE_V2");
    bytes32 private immutable commitment;

    constructor(CanonicalFinalityStore store, uint256 chain, bytes32 network, bytes32 claim) {
        rootStore = store;
        sourceChainId = chain;
        sourceNetwork = network;
        commitment = claim;
    }

    function prove(bytes32 blockHash, bytes32 root, uint64 checkpointTime, bool revoked, bytes32 witness) external {
        require(keccak256(abi.encode(blockHash, root, checkpointTime, witness)) == commitment);
        rootStore.acceptVerifiedRoot(sourceChainId, sourceNetwork, blockHash, root, checkpointTime, revoked);
    }
}

/// @dev Only consensus anchors/CCIP delivery are fixtures. Source observation,
/// MPT relay gate and destination state machine are the production contracts.
contract FinalityTransportTest is Test {
    EthereumFinalityOracle private ethereum;
    RollupStateOracle private observer;
    CanonicalFinalityStore private store;
    RouterFinalityBoundary private router;
    OpAnchorBoundary private op;
    NitroAnchorBoundary private nitro;
    RollupStateOracle.Source private source;
    bytes32 private constant NETWORK = bytes32("Base consensus identity");

    function setUp() public {
        vm.chainId(1);
        vm.warp(100 days);
        router = new RouterFinalityBoundary();
        ethereum = new EthereumFinalityOracle();
        observer = new RollupStateOracle(ethereum, address(router));
        op = new OpAnchorBoundary();
        nitro = new NitroAnchorBoundary();
        source = RollupStateOracle.Source(8453, NETWORK, 1, address(op), address(op).codehash);
        vm.chainId(42161);
        store = new CanonicalFinalityStore(address(this), address(observer), address(router));
        store.configureAdmissions(address(this));
        store.installPolicy(source);
    }

    function testRemoteBootstrapBindsExactCallOnceWithTheExistingBuilderHandoff() public {
        CanonicalFinalityStore remote = new CanonicalFinalityStore(address(this), address(observer), address(router));
        bytes32 commitment = keccak256("complete initialization calldata");
        vm.expectRevert(CanonicalFinalityStore.Unauthorized.selector);
        vm.prank(address(0xBEEF));
        remote.configureRemoteAdmissions(address(this), commitment);
        vm.expectRevert(CanonicalFinalityStore.InvalidPublication.selector);
        remote.configureRemoteAdmissions(address(this), bytes32(0));
        assertEq(remote.admissions(), address(0));
        remote.configureRemoteAdmissions(address(this), commitment);
        assertEq(remote.remoteBootstrapCallHash(), commitment);
        assertEq(remote.admissions(), address(this));
        vm.expectRevert(CanonicalFinalityStore.Unauthorized.selector);
        remote.configureRemoteAdmissions(address(this), keccak256("other call"));
        vm.expectRevert(CanonicalFinalityStore.Unauthorized.selector);
        remote.configureAdmissions(address(this));
    }

    function _rlp(bytes memory b) private pure returns (bytes memory) {
        uint256 n = b.length;
        if (n == 1 && uint8(b[0]) < 128) return b;
        if (n <= 55) return bytes.concat(bytes1(uint8(n + 128)), b);
        if (n <= 255) return bytes.concat(hex"b8", bytes1(uint8(n)), b);
        return bytes.concat(hex"b9", bytes2(uint16(n)), b);
    }

    function _list(bytes memory b) private pure returns (bytes memory) {
        uint256 n = b.length;
        if (n <= 55) return bytes.concat(bytes1(uint8(n + 192)), b);
        if (n <= 255) return bytes.concat(hex"f8", bytes1(uint8(n)), b);
        return bytes.concat(hex"f9", bytes2(uint16(n)), b);
    }

    function _header() private view returns (bytes memory) {
        bytes memory fields;
        for (uint256 i; i < 16; ++i) {
            if (i == 3) fields = bytes.concat(fields, _rlp(abi.encodePacked(keccak256("real state root input"))));
            else if (i == 8) fields = bytes.concat(fields, hex"7b");
            else if (i == 11) fields = bytes.concat(fields, _rlp(abi.encodePacked(uint32(block.timestamp - 1))));
            else fields = bytes.concat(fields, hex"80");
        }
        return _list(fields);
    }

    function _opObservation() private returns (RollupStateOracle.Root memory r) {
        bytes memory header = _header();
        bytes32 state = keccak256("real state root input");
        op.set(keccak256(abi.encode(bytes32(0), state, bytes32("message passer root"), keccak256(header))), 123, true);
        vm.chainId(1);
        r = observer.observeOpStack(source, header, bytes32("message passer root"));
        vm.chainId(42161);
    }

    function _message(RollupStateOracle.Root memory r, uint256 nonce)
        private
        view
        returns (GovernanceCCIPMessage.Inbound memory)
    {
        return GovernanceCCIPMessage.Inbound(
            bytes32(nonce),
            5009297550715157269,
            abi.encode(address(observer)),
            abi.encode(block.chainid, address(store), r),
            new GovernanceCCIPMessage.TokenAmount[](0)
        );
    }

    function testRealObserverIdempotencePreservesFirstTimestampAndProofPreimage() public {
        bytes memory header = _header();
        RollupStateOracle.Root memory first = _opObservation();
        vm.warp(block.timestamp + 2 days);
        vm.chainId(1);
        RollupStateOracle.Root memory second = observer.observeOpStack(source, header, bytes32("message passer root"));
        assertEq(keccak256(abi.encode(first)), keccak256(abi.encode(second)));
        assertEq(observer.commitments(observer.rootKey(first)), keccak256(abi.encode(first)));
    }

    function testOpAnchorRequiresFinalGameAndExactOutputCommitment() public {
        bytes memory header = _header();
        vm.chainId(1);
        op.set(bytes32("made up output"), 123, true);
        vm.expectRevert();
        observer.observeOpStack(source, header, bytes32("message passer root"));
        op.set(
            keccak256(
                abi.encode(
                    bytes32(0), keccak256("real state root input"), bytes32("message passer root"), keccak256(header)
                )
            ),
            123,
            false
        );
        vm.expectRevert();
        observer.observeOpStack(source, header, bytes32("message passer root"));
        op.set(
            keccak256(
                abi.encode(
                    bytes32(0), keccak256("real state root input"), bytes32("message passer root"), keccak256(header)
                )
            ),
            124,
            true
        );
        vm.expectRevert();
        observer.observeOpStack(source, header, bytes32("message passer root"));
    }

    function testNitroRequiresConfirmedAssertionAndFinishedExecution() public {
        vm.chainId(1);
        bytes memory header = _header();
        RollupStateOracle.Source memory s =
            RollupStateOracle.Source(42161, bytes32("Arbitrum identity"), 2, address(nitro), address(nitro).codehash);
        RollupStateOracle.NitroState memory state = RollupStateOracle.NitroState(
            [keccak256(header), bytes32("send root")], [uint64(1), uint64(0)], 1, bytes32("history")
        );
        bytes32 parent = keccak256("parent");
        bytes32 accumulator = keccak256("accumulator");
        nitro.set(keccak256(abi.encodePacked(parent, keccak256(abi.encode(state)), accumulator)));
        RollupStateOracle.Root memory r = observer.observeNitro(s, header, parent, state, accumulator);
        assertEq(r.blockHash, keccak256(header));
        state.machineStatus = 0;
        vm.expectRevert();
        observer.observeNitro(s, header, parent, state, accumulator);
        state.machineStatus = 1;
        state.hashes[0] = bytes32("another block");
        vm.expectRevert();
        observer.observeNitro(s, header, parent, state, accumulator);
    }

    function testRevocationRequiresActualAnchorInvalidityAndIsTerminalAtDestination() public {
        RollupStateOracle.Root memory first = _opObservation();
        router.deliver(store, _message(first, 1));
        vm.chainId(1);
        vm.expectRevert();
        observer.observeOpRevocation(first);
        op.set(bytes32(0), 123, false);
        RollupStateOracle.Root memory revoked = observer.observeOpRevocation(first);
        vm.warp(block.timestamp + 900);
        RollupStateOracle.Root memory retry = observer.observeOpRevocation(first);
        assertEq(retry.observedAt, revoked.observedAt);
        vm.chainId(42161);
        router.deliver(store, _message(revoked, 2));
        assertEq(store.invalidationRevision(), 1);
        router.deliver(store, _message(first, 3));
        (bytes32 root,) = store.finalizedStateRoot(8453, NETWORK, first.blockHash);
        assertEq(root, bytes32(0));
        router.deliver(store, _message(revoked, 4));
        assertEq(store.invalidationRevision(), 1);
    }

    function testDestinationRejectsUnauthenticatedSenderWrongPolicyDomainReplayAndToken() public {
        RollupStateOracle.Root memory r = _opObservation();
        GovernanceCCIPMessage.Inbound memory message = _message(r, 1);
        vm.expectRevert();
        store.ccipReceive(message);
        message.sender = abi.encode(address(this));
        vm.expectRevert();
        router.deliver(store, message);
        message.sender = abi.encode(address(observer));
        message.sourceChainSelector = 1;
        vm.expectRevert();
        router.deliver(store, message);
        message.sourceChainSelector = 5009297550715157269;
        r.source.network = bytes32("wrong network");
        message.data = abi.encode(block.chainid, address(store), r);
        vm.expectRevert();
        router.deliver(store, message);
        r.source = source;
        message.data = abi.encode(block.chainid + 1, address(store), r);
        vm.expectRevert();
        router.deliver(store, message);
        message.data = abi.encode(block.chainid, address(store), r);
        message.destTokenAmounts = new GovernanceCCIPMessage.TokenAmount[](1);
        vm.expectRevert();
        router.deliver(store, message);
        message.destTokenAmounts = new GovernanceCCIPMessage.TokenAmount[](0);
        router.deliver(store, message);
        vm.expectRevert();
        router.deliver(store, message);
    }

    function testPolicyCannotBeChosenByCandidateOrReplacedAfterInstallation() public {
        RollupStateOracle.Source memory s = source;
        s.chain = 10;
        vm.prank(address(0xB0B));
        vm.expectRevert();
        store.installPolicy(s);
        vm.expectRevert();
        store.installPolicy(source);
        vm.expectRevert();
        store.configureAdmissions(address(router));
    }

    function testFutureFinalityClientCannotReplacePolicyOrInvalidateEarlierAncestry() public {
        bytes32 hash = keccak256("future finalized block");
        bytes32 root = keccak256("future state");
        uint64 checkpointTime = uint64(block.timestamp - 1);
        bytes32 witness = keccak256("verified consensus fixture");
        bytes32 network = keccak256("future consensus identity");
        ReceivedFinalityClientBoundary client =
            new ReceivedFinalityClientBoundary(store, 999, network, keccak256(abi.encode(hash, root, checkpointTime, witness)));
        bytes32 version = store.CLIENT_INTERFACE_VERSION();
        vm.expectRevert();
        client.prove(hash, root, checkpointTime, false, witness);
        vm.prank(address(0xB0B));
        vm.expectRevert();
        store.installVerifierPolicy(999, network, address(client), address(client).codehash, version);
        vm.expectRevert();
        store.assertVerifierPolicy(999, network, address(client), bytes32("wrong code"), version);
        vm.expectRevert();
        store.assertVerifierPolicy(999, network, address(client), address(client).codehash, bytes32("wrong version"));
        vm.expectRevert();
        store.assertVerifierPolicy(1000, network, address(client), address(client).codehash, version);
        vm.expectRevert();
        store.assertVerifierPolicy(999, bytes32("wrong identity"), address(client), address(client).codehash, version);
        vm.expectRevert();
        store.assertVerifierPolicy(999, network, address(client), address(client).codehash, version);
        store.pinVerifierPolicy(999, network, address(client), address(client).codehash, version);
        store.assertVerifierPolicy(999, network, address(client), address(client).codehash, version);
        uint64 earlier = store.policyCount();
        assertEq(earlier, 1);
        store.installVerifierPolicy(999, network, address(client), address(client).codehash, version);
        assertEq(store.policyCount(), 2);
        vm.expectRevert();
        store.installVerifierPolicy(999, network, address(client), address(client).codehash, version);
        RollupStateOracle.Source memory replacement = source;
        replacement.chain = 999;
        replacement.network = network;
        vm.expectRevert();
        store.installPolicy(replacement);
        vm.expectRevert();
        store.acceptVerifiedRoot(999, network, hash, root, checkpointTime, false);
        vm.expectRevert();
        client.prove(hash, root, checkpointTime, false, bytes32("invalid proof"));
        client.prove(hash, root, checkpointTime, false, witness);
        (bytes32 value, uint64 timestamp) = store.finalizedStateRoot(999, network, hash);
        assertEq(value, root);
        assertEq(timestamp, checkpointTime);
        client.prove(hash, root, checkpointTime, true, witness);
        assertEq(store.invalidationRevisionThrough(earlier), 0);
        assertEq(store.invalidationRevisionThrough(store.policyCount()), 1);
        client.prove(hash, root, checkpointTime, true, witness);
        assertEq(store.invalidationRevision(), 1);
        client.prove(hash, root, checkpointTime, false, witness);
        (value,) = store.finalizedStateRoot(999, network, hash);
        assertEq(value, 0);
        vm.etch(address(client), hex"60006000f3");
        vm.prank(address(client));
        vm.expectRevert();
        store.acceptVerifiedRoot(999, network, keccak256("new block"), root, checkpointTime, false);
    }

    function testNewNetworkAliasCannotReinstallAnExistingChainConsensusPolicy() public {
        RollupStateOracle.Source memory alias_ = source;
        alias_.network = keccak256("alias network");
        vm.expectRevert();
        store.installPolicy(alias_);
    }

    function testPinnedV2ClientAllowsOneWayReceiptsWithoutAcceptingRevocation() public {
        bytes32 hash = keccak256("irrevocable block");
        bytes32 root = keccak256("irrevocable state");
        bytes32 network = keccak256("new nonrevocable consensus domain");
        bytes32 witness = keccak256("finality witness");
        uint64 checkpointTime = uint64(block.timestamp - 1);
        IrrevocableFinalityClientBoundary client = new IrrevocableFinalityClientBoundary(
            store, 999, network, keccak256(abi.encode(hash, root, checkpointTime, witness))
        );
        bytes32 version = store.IRREVOCABLE_CLIENT_INTERFACE_VERSION();
        store.pinVerifierPolicy(999, network, address(client), address(client).codehash, version);
        store.installVerifierPolicy(999, network, address(client), address(client).codehash, version);
        client.prove(hash, root, checkpointTime, false, witness);
        assertTrue(store.irrevocableReceiptRoot(999, network, hash));
        vm.expectRevert(CanonicalFinalityStore.InvalidRoot.selector);
        client.prove(hash, root, checkpointTime, true, witness);
        assertTrue(store.irrevocableReceiptRoot(999, network, hash));
    }

    function testSafePinnedInterfaceVersionMustMatchAtAdmission() public {
        bytes32 network = keccak256("version binding");
        ReceivedFinalityClientBoundary client = new ReceivedFinalityClientBoundary(store, 999, network, bytes32("fixture"));
        bytes32 hash = address(client).codehash;
        bytes32 original = store.CLIENT_INTERFACE_VERSION();
        bytes32 changed = store.IRREVOCABLE_CLIENT_INTERFACE_VERSION();
        store.pinVerifierPolicy(999, network, address(client), hash, original);
        vm.mockCall(address(client), abi.encodeWithSignature("interfaceVersion()"), abi.encode(changed));
        vm.expectRevert(CanonicalFinalityStore.InvalidPublication.selector);
        store.assertVerifierPolicy(999, network, address(client), hash, changed);
        vm.expectRevert(CanonicalFinalityStore.InvalidPublication.selector);
        store.installVerifierPolicy(999, network, address(client), hash, changed);
        assertEq(store.policyIndex(999), 0);
        vm.clearMockedCalls();
        store.installVerifierPolicy(999, network, address(client), hash, original);
        assertEq(store.pinnedInterfaceVersion(999), original);
        assertFalse(store.receiptRootsIrrevocable(999));
    }

    function testRelayRequiresActualMptOfOwnFinalizedObservationAndExactCallerPaidFee() public {
        RollupStateOracle.Root memory r = _opObservation();
        bytes32 slot = keccak256(abi.encode(observer.rootKey(r), uint256(0)));
        bytes32 value = observer.commitments(observer.rootKey(r));
        bytes memory storageLeaf = _list(
            bytes.concat(_rlp(bytes.concat(hex"20", keccak256(abi.encode(slot)))), _rlp(_rlp(abi.encodePacked(value))))
        );
        bytes memory accountRlp = _list(
            bytes.concat(
                hex"0180",
                _rlp(abi.encodePacked(keccak256(storageLeaf))),
                _rlp(abi.encodePacked(address(observer).codehash))
            )
        );
        bytes memory leaf = _list(
            bytes.concat(_rlp(bytes.concat(hex"20", keccak256(abi.encodePacked(address(observer))))), _rlp(accountRlp))
        );
        bytes32 blockHash = keccak256("finalized L1 boundary fixture");
        bytes[] memory nodes = new bytes[](1);
        nodes[0] = leaf;
        bytes[] memory storageNodes = new bytes[](1);
        storageNodes[0] = storageLeaf;
        vm.mockCall(
            address(ethereum),
            abi.encodeWithSelector(ethereum.finalizedStateRoot.selector, uint256(1), ethereum.NETWORK(), blockHash),
            abi.encode(keccak256(leaf), uint64(block.timestamp))
        );
        FinalizedStateProofVerifier.State memory s = FinalizedStateProofVerifier.State(
            1, ethereum.NETWORK(), blockHash, address(observer), address(observer).codehash, nodes
        );
        vm.chainId(1);
        uint256 fee = observer.quote(r, 42161, 4949039107694359620, address(store));
        assertEq(fee, router.FEE());
        vm.expectRevert();
        observer.relay(r, s, storageNodes, 42161, 4949039107694359620, address(store));
        vm.deal(address(this), fee);
        bytes32 id = observer.relay{value: fee}(r, s, storageNodes, 42161, 4949039107694359620, address(store));
        assertTrue(id != 0);
        assertEq(address(observer).balance, 0);
        assertTrue(observer.dispatched(observer.relayKey(r, 42161, 4949039107694359620, address(store))));
        vm.deal(address(this), fee);
        vm.expectRevert();
        observer.relay{value: fee}(r, s, storageNodes, 42161, 4949039107694359620, address(store));
        r.source.network = bytes32("malicious output");
        vm.deal(address(this), fee);
        vm.expectRevert();
        observer.relay{value: fee}(r, s, storageNodes, 42161, 4949039107694359620, address(store));
    }

    function testRuntimesKeepTwoKiBMargin() public view {
        assertLe(address(observer).code.length, 22528);
        assertLe(address(ethereum).code.length, 22528);
        assertLe(address(store).code.length, 22528);
    }
}

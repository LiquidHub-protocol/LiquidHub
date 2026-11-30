// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {FinalizedStateProofVerifier, ICanonicalFinalizedRoots} from "../src/FinalizedStateProofVerifier.sol";

contract FutureProofAdmissionFixture {
    address public founder;
    address public safe;
    bytes32 public network;
    address public verifier;

    constructor(address founder_) { founder = founder_; }
    function register(address safe_, bytes32 network_, address verifier_) external {
        safe = safe_; network = network_; verifier = verifier_;
    }
    function chains(uint256) external view returns (address, address, bytes32, address, bytes32) {
        return (safe, address(0), network, verifier, bytes32(0));
    }
}

contract FutureProofRootsFixture is ICanonicalFinalizedRoots {
    address public admissions;
    mapping(uint256 => uint64) public policyIndex;
    bytes32 public root;
    uint64 public observedAt;

    constructor(address admissions_) { admissions = admissions_; }
    function setRoot(bytes32 root_) external { root = root_; observedAt = uint64(block.timestamp - 1); }
    function setPolicyIndex(uint256 chain, uint64 value) external { policyIndex[chain] = value; }
    function finalizedStateRoot(uint256, bytes32, bytes32) external view returns (bytes32, uint64) {
        return (root, observedAt);
    }
}

/// @dev Test-only alternative commitment format, deliberately not an MPT.
/// It verifies a single account/value fixture to prove future adapter routing.
/// It is not a production proof system or a model for a future chain client.
contract AlternateStateProofFixture {
    FutureProofRootsFixture public immutable rootStore;
    uint256 public immutable sourceChainId;
    bytes32 public immutable sourceNetwork;
    bytes32 public constant proofAdapterVersion = keccak256("LIQUIDHUB_STATE_PROOF_ADAPTER_V1");

    constructor(FutureProofRootsFixture roots_, uint256 chain_, bytes32 network_) {
        rootStore = roots_; sourceChainId = chain_; sourceNetwork = network_;
    }
    function account(FinalizedStateProofVerifier.State calldata s) public view returns (bytes32 storageRoot, uint64 checkpointTime) {
        require(s.chainId == sourceChainId && s.network == sourceNetwork && s.accountProof.length == 1);
        (bytes32 root, uint64 timestamp) = rootStore.finalizedStateRoot(s.chainId, s.network, s.blockHash);
        storageRoot = abi.decode(s.accountProof[0], (bytes32));
        require(root != 0 && root == keccak256(abi.encode(s.account, s.codeHash, storageRoot)));
        return (storageRoot, timestamp);
    }
    function storageValue(FinalizedStateProofVerifier.State calldata s, bytes32 slot, bytes[] calldata proof)
        external view returns (uint256 value, uint64 checkpointTime)
    {
        (bytes32 storageRoot, uint64 timestamp) = account(s);
        require(proof.length == 1);
        value = abi.decode(proof[0], (uint256));
        require(storageRoot == keccak256(abi.encode(slot, value)));
        return (value, timestamp);
    }
    function assertEOA(FinalizedStateProofVerifier.State calldata s) external view returns (uint64 checkpointTime) {
        require(s.codeHash == keccak256(""));
        (, checkpointTime) = account(s);
    }
}

contract FutureStateProofAdapterTest is Test {
    uint256 private constant FUTURE_CHAIN = 9_999_999;
    bytes32 private constant NETWORK = keccak256("future EVM network");
    address private constant FOUNDER = address(0x5AFE);
    FutureProofAdmissionFixture private admission;
    FutureProofRootsFixture private roots;
    FinalizedStateProofVerifier private verifier;
    AlternateStateProofFixture private adapter;
    FinalizedStateProofVerifier.State private state;
    bytes[] private valueProof;

    function setUp() public {
        vm.warp(100 days);
        admission = new FutureProofAdmissionFixture(FOUNDER);
        roots = new FutureProofRootsFixture(address(admission));
        verifier = new FinalizedStateProofVerifier(roots);
        admission.register(FOUNDER, NETWORK, address(verifier));
        adapter = new AlternateStateProofFixture(roots, FUTURE_CHAIN, NETWORK);
        bytes32 slot = bytes32(uint256(3));
        uint256 amount = 42;
        bytes32 storageRoot = keccak256(abi.encode(slot, amount));
        roots.setRoot(keccak256(abi.encode(address(0x1234), keccak256("code"), storageRoot)));
        bytes[] memory accountProof = new bytes[](1);
        accountProof[0] = abi.encode(storageRoot);
        state = FinalizedStateProofVerifier.State(
            FUTURE_CHAIN, NETWORK, bytes32("finalized block"), address(0x1234), keccak256("code"), accountProof
        );
        valueProof.push(abi.encode(amount));
    }

    function testFutureChainUsesPinnedAlternateProofWithoutReplacingVerifier() public {
        address beforeVerifier = address(verifier);
        vm.prank(FOUNDER);
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(adapter), address(adapter).codehash);
        assertEq(address(verifier), beforeVerifier);
        (uint256 amount, uint64 timestamp) = verifier.storageValue(state, bytes32(uint256(3)), valueProof);
        assertEq(amount, 42);
        assertEq(timestamp, block.timestamp - 1);
        vm.expectRevert(); verifier.storageValue(state, bytes32(uint256(4)), valueProof);
        state.network = bytes32("wrong network");
        vm.expectRevert(); verifier.account(state);
        state.network = NETWORK;
        state.codeHash = keccak256("");
        bytes32 storageRoot = abi.decode(state.accountProof[0], (bytes32));
        roots.setRoot(keccak256(abi.encode(state.account, state.codeHash, storageRoot)));
        assertEq(verifier.assertEOA(state), block.timestamp - 1);
    }

    function testOnlyFounderCanPinRegisteredChainBeforeFinalityPolicy() public {
        vm.prank(address(0xBAD)); vm.expectRevert();
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(adapter), address(adapter).codehash);
        vm.prank(FOUNDER); vm.expectRevert();
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(adapter), bytes32(uint256(1)));
        admission.register(FOUNDER, NETWORK, address(0xBAD));
        vm.prank(FOUNDER); vm.expectRevert();
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(adapter), address(adapter).codehash);
        admission.register(FOUNDER, NETWORK, address(verifier));
        roots.setPolicyIndex(FUTURE_CHAIN, 1);
        vm.prank(FOUNDER); vm.expectRevert();
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(adapter), address(adapter).codehash);
        roots.setPolicyIndex(FUTURE_CHAIN, 0);
        vm.prank(FOUNDER);
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(adapter), address(adapter).codehash);
        vm.prank(FOUNDER); vm.expectRevert();
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(adapter), address(adapter).codehash);
    }

    function testPinRejectsWrongDomainAndCannotFallBackOnAdapterFailure() public {
        AlternateStateProofFixture wrong = new AlternateStateProofFixture(roots, FUTURE_CHAIN + 1, NETWORK);
        vm.prank(FOUNDER); vm.expectRevert();
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(wrong), address(wrong).codehash);
        FutureProofRootsFixture otherRoots = new FutureProofRootsFixture(address(admission));
        wrong = new AlternateStateProofFixture(otherRoots, FUTURE_CHAIN, NETWORK);
        vm.prank(FOUNDER); vm.expectRevert();
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(wrong), address(wrong).codehash);
        vm.prank(FOUNDER);
        verifier.pinAdapter(FUTURE_CHAIN, NETWORK, address(adapter), address(adapter).codehash);
        roots.setRoot(bytes32(0));
        vm.expectRevert(); verifier.account(state);
        vm.etch(address(adapter), hex"60006000fd");
        vm.expectRevert(); verifier.account(state);
    }
}

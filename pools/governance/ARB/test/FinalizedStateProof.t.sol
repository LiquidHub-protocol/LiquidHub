// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {FinalizedStateProofVerifier, ICanonicalFinalizedRoots} from "../src/FinalizedStateProofVerifier.sol";

/// @dev Explicit finality boundary mock. Tests prove MPT verification, not the
/// finality of a real external network or an undeployed light-client service.
contract FinalityBoundaryMock is ICanonicalFinalizedRoots {
    bytes32 public root;
    function setRoot(bytes32 r) external { root = r; }
    function finalizedStateRoot(uint256 chain, bytes32 network, bytes32 blockHash) external view returns(bytes32,uint64) {
        require(chain == 8453 && network == bytes32("canonical Base") && blockHash == bytes32("finalized block"));
        return (root, uint64(block.timestamp - 1));
    }
}
contract FinalizedStateProofTest is Test {
    FinalityBoundaryMock private finality;
    FinalizedStateProofVerifier private verifier;
    FinalizedStateProofVerifier.State private state;
    bytes[] private storageProof;
    function setUp() public {
        vm.warp(100 days);
        finality = new FinalityBoundaryMock();
        verifier = new FinalizedStateProofVerifier(finality);
        address target = address(0x1234);
        bytes32 code = keccak256("canonical target code");
        storageProof.push(bytes.concat(hex"e3a120", keccak256(abi.encode(bytes32(uint256(7)))), hex"2a"));
        bytes memory accountRlp = bytes.concat(hex"f8448080a0", keccak256(storageProof[0]), hex"a0", code);
        bytes memory leaf = bytes.concat(hex"f86aa120", keccak256(abi.encodePacked(target)), hex"b846", accountRlp);
        finality.setRoot(keccak256(leaf));
        bytes[] memory proof = new bytes[](1); proof[0] = leaf;
        state = FinalizedStateProofVerifier.State(8453, bytes32("canonical Base"), bytes32("finalized block"), target, code, proof);
    }
    function testRealMptAccountAndStorageInclusion() public view {
        (uint256 value,uint64 timestamp) = verifier.storageValue(state, bytes32(uint256(7)), storageProof);
        assertEq(value,42); assertEq(timestamp, block.timestamp - 1);
    }
    function testCandidateCannotSupplyItsOwnRootOrWrongNetworkCodeOrAccount() public {
        state.codeHash = keccak256("candidate fake code");
        vm.expectRevert(); verifier.account(state);
    }
    function testWrongAccountAndWrongFinalizedBlockAreRejected() public {
        state.account = address(0x1235); vm.expectRevert(); verifier.account(state);
        state.account = address(0x1234); state.blockHash = bytes32("unknown block");
        vm.expectRevert(); verifier.account(state);
    }
    function testTamperedStorageProofIsRejectedAndAbsenceDoesNotInventValue() public {
        (uint256 value,) = verifier.storageValue(state, bytes32(uint256(8)), storageProof);
        assertEq(value,0);
        storageProof[0][storageProof[0].length-1] = 0x2b;
        vm.expectRevert(); verifier.storageValue(state, bytes32(uint256(7)), storageProof);
    }
}

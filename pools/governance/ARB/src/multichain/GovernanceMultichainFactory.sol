// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {CanonicalFinalityStore} from "./CanonicalFinalityStore.sol";
import {FinalizedCheckpointReceiver} from "./FinalizedCheckpointReceiver.sol";
import {GovernanceProofChainReceiver} from "./GovernanceProofChainReceiver.sol";
import {FinalizedStateProofVerifier} from "../FinalizedStateProofVerifier.sol";

/// @notice Permissionless construction of a received proof verifier/receiver.
/// Creation provenance is independent of candidate getters. Creating a receiver
/// never admits a chain: the governance admission registry must independently
/// prove the exporter, Safe, network and component bindings before using it.
contract GovernanceMultichainFactory {
    address public immutable admissions;
    CanonicalFinalityStore public immutable finality;
    FinalizedStateProofVerifier public immutable verifier;
    mapping(address => bool) public isReceiver;
    mapping(address => bool) public isProofReceiver;
    mapping(bytes32 => address) public proofReceivers;
    event ProofReceiverCreated(bytes32 indexed id, address indexed receiver, uint256 indexed chain, address endpoint);
    mapping(bytes32 => address) public receivers;
    event ReceiverCreated(
        bytes32 indexed id,
        address indexed receiver,
        uint256 indexed chain,
        bytes32 network,
        address exporter,
        bytes32 exporterCodeHash,
        uint64 maxLag
    );
    error InvalidBinding();

    constructor(address admissions_, CanonicalFinalityStore finality_) {
        if (
            admissions_.code.length == 0 || address(finality_).code.length == 0 || finality_.admissions() != admissions_
        ) {
            revert InvalidBinding();
        }
        admissions = admissions_;
        finality = finality_;
        verifier = new FinalizedStateProofVerifier(finality_);
    }

    function createCheckpointReceiver(
        uint256 chain,
        bytes32 network,
        address exporter,
        bytes32 exporterCodeHash,
        uint64 maxLag
    ) external returns (FinalizedCheckpointReceiver receiver) {
        if (chain == block.chainid) revert InvalidBinding();
        bytes32 id = keccak256(abi.encode(chain, network, exporter, exporterCodeHash, maxLag));
        address old = receivers[id];
        if (old != address(0)) return FinalizedCheckpointReceiver(old);
        receiver =
            new FinalizedCheckpointReceiver{salt: id}(chain, network, exporter, exporterCodeHash, verifier, maxLag);
        isReceiver[address(receiver)] = true;
        receivers[id] = address(receiver);
        emit ReceiverCreated(id, address(receiver), chain, network, exporter, exporterCodeHash, maxLag);
    }

    function createProofReceiver(
        address gateway,
        uint256 chain,
        bytes32 network,
        address endpoint,
        bytes32 endpointCodeHash
    ) external returns (GovernanceProofChainReceiver receiver) {
        bytes32 id = keccak256(abi.encode(gateway, chain, network, endpoint, endpointCodeHash));
        address old = proofReceivers[id];
        if (old != address(0)) return GovernanceProofChainReceiver(old);
        receiver = new GovernanceProofChainReceiver{salt: id}(
            gateway, chain, network, endpoint, endpointCodeHash, verifier
        );
        isProofReceiver[address(receiver)] = true;
        proofReceivers[id] = address(receiver);
        emit ProofReceiverCreated(id, address(receiver), chain, endpoint);
    }
}

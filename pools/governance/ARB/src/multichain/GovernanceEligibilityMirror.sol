// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {GovernanceCrossChainTypes as C} from "./GovernanceCrossChainTypes.sol";
import {FinalizedCheckpointReceiver} from "./FinalizedCheckpointReceiver.sol";
import {LPPrincipalWitness} from "../LPPrincipalWitness.sol";

/// @notice A missing membership or identity proof keeps the funded lot available for retry.
contract GovernanceEligibilityMirror {
    FinalizedCheckpointReceiver public immutable receiver;
    LPPrincipalWitness public immutable principalWitness;

    enum Identity { Unknown, EOA, Native }
    struct SourceIdentity {
        Identity kind;
        bytes[] storageProof;
    }
    struct Result {
        bytes32 blockHash;
        uint64 epoch;
        bool member;
        Identity sourceIdentity;
    }
    mapping(bytes32 => Result) private _results;
    mapping(bytes32 => Identity) private _localIdentity;
    event EligibilityReceived(address indexed wallet, uint64 from, uint64 until, bool member, Identity sourceIdentity);
    event LocalIdentityReceived(address indexed wallet, uint64 indexed height, uint64 timestamp, Identity identity);
    error UnknownPeriod();

    constructor(FinalizedCheckpointReceiver receiver_, LPPrincipalWitness principalWitness_) {
        require(address(receiver_).code.length != 0 && address(principalWitness_).code.length != 0);
        receiver = receiver_;
        principalWitness = principalWitness_;
    }

    function submit(C.Eligibility calldata x, FinalizedCheckpointReceiver.Proof calldata proof, SourceIdentity calldata identity)
        external returns (bool)
    {
        bytes32 hash = identity.kind == Identity.Unknown
            ? receiver.assertEligibility(x, proof)
            : receiver.assertRebateIdentity(x, proof, identity.kind == Identity.EOA, identity.storageProof);
        bytes32 key = C.eligibilityKey(x.wallet, x.from, x.until);
        Result storage r = _results[key];
        if (r.blockHash != 0 && _live(r.blockHash)) {
            if (r.member != x.eligible || r.epoch != x.epoch) revert UnknownPeriod();
            if (r.sourceIdentity == identity.kind || identity.kind == Identity.Unknown) return false;
            if (r.sourceIdentity != Identity.Unknown) revert UnknownPeriod();
        }
        // Both source facts, when supplied, have been proved in this one root.
        _results[key] = Result(hash, x.epoch, x.eligible, identity.kind);
        emit EligibilityReceived(x.wallet, x.from, x.until, x.eligible, identity.kind);
        return true;
    }

    function submitLocalIdentity(address wallet, bytes calldata header, bytes[] calldata proof) external returns (bool) {
        (uint64 height, uint64 timestamp, bool eoa) = principalWitness.accountAtBlock(wallet, header, proof);
        bytes32 key = keccak256(abi.encode(wallet, height, timestamp));
        if (_localIdentity[key] != Identity.Unknown) return false;
        Identity identity = eoa ? Identity.EOA : Identity.Native;
        _localIdentity[key] = identity;
        emit LocalIdentityReceived(wallet, height, timestamp, identity);
        return true;
    }

    function eligibleThroughoutPeriod(address wallet, uint64, uint64 endBlock, uint64 from, uint64 until)
        external view returns (bool)
    {
        Result storage r = _results[C.eligibilityKey(wallet, from, until)];
        if (r.blockHash == 0 || !_live(r.blockHash)) revert UnknownPeriod();
        if (!r.member || r.sourceIdentity == Identity.Native) return false;
        Identity local = localIdentity(wallet, endBlock, until);
        if (local == Identity.Native) return false;
        if (local == Identity.EOA && r.sourceIdentity == Identity.EOA) return true;
        revert UnknownPeriod();
    }

    function localIdentity(address wallet, uint64 height, uint64 timestamp) public view returns (Identity) {
        return _localIdentity[keccak256(abi.encode(wallet, height, timestamp))];
    }

    function _live(bytes32 hash) private view returns (bool) {
        (bytes32 root,) = receiver.verifier().roots().finalizedStateRoot(receiver.sourceChain(), receiver.sourceNetwork(), hash);
        return root != 0;
    }
}

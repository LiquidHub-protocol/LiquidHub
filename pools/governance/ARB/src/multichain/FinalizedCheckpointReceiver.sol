// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {FinalizedStateProofVerifier} from "../FinalizedStateProofVerifier.sol";
import {GovernanceCrossChainTypes as C} from "./GovernanceCrossChainTypes.sol";

/// @notice Independently anchored proof of the exact canonical exporter slot.
/// A signed message alone, DB value or candidate self-attestation cannot pass.
contract FinalizedCheckpointReceiver {
    uint256 public immutable sourceChain;
    bytes32 public immutable sourceNetwork;
    address public immutable sourceJournal;
    bytes32 public immutable sourceCodeHash;
    FinalizedStateProofVerifier public immutable verifier;
    bytes32 public immutable verifierCodeHash;
    uint64 public immutable maxLag;
    bytes32 private constant EMPTY_CODE = keccak256("");

    struct Proof {
        FinalizedStateProofVerifier.State state;
        bytes[] storageProof;
    }
    error InvalidCheckpoint();

    constructor(
        uint256 chain_,
        bytes32 network_,
        address journal_,
        bytes32 codeHash_,
        FinalizedStateProofVerifier verifier_,
        uint64 maxLag_
    ) {
        require(
            chain_ != 0 && network_ != 0 && journal_ != address(0) && codeHash_ != 0
                && address(verifier_).code.length != 0 && maxLag_ >= 30 minutes && maxLag_ <= 10 days
        );
        sourceChain = chain_;
        sourceNetwork = network_;
        sourceJournal = journal_;
        sourceCodeHash = codeHash_;
        verifier = verifier_;
        verifierCodeHash = address(verifier_).codehash;
        maxLag = maxLag_;
    }

    function assertExposure(
        address wallet,
        C.Exposure calldata x,
        Proof calldata p,
        FinalizedStateProofVerifier.State calldata account
    ) external view returns (bytes32 blockHash) {
        if (
            wallet == address(0) || !x.valid || x.checkpointTime == 0 || x.checkpointTime % C.EPOCH != 0 || x.checkpointTime > block.timestamp
                || block.timestamp - x.checkpointTime > maxLag || x.matured > x.credited
        ) revert InvalidCheckpoint();
        uint64 checkpointTime =
            _assert(
            C.exposureKey(wallet, x.checkpointTime), C.exposureHash(sourceChain, sourceNetwork, sourceJournal, wallet, x), p
        );
        // A contract at the same EVM address need not have the same controller.
        // This version aggregates EOA addresses only; no inferred account link.
        _assertEOA(wallet, p.state.blockHash, account);
        if (checkpointTime < x.checkpointTime) revert InvalidCheckpoint();
        return p.state.blockHash;
    }

    function assertEligibility(C.Eligibility calldata x, Proof calldata p) external view returns (bytes32 blockHash) {
        return _eligibility(x, p);
    }

    function assertRebateIdentity(C.Eligibility calldata x, Proof calldata p, bool portable, bytes[] calldata storageProof)
        external view returns (bytes32 blockHash)
    {
        blockHash = _eligibility(x, p);
        if (!x.eligible || x.epoch == 0) revert InvalidCheckpoint();
        (uint256 value,) = verifier.storageValue(p.state, keccak256(abi.encode(C.rebateIdentityKey(x), uint256(0))), storageProof);
        if (bytes32(value) != C.rebateIdentityHash(sourceChain, sourceNetwork, sourceJournal, x, portable)) revert InvalidCheckpoint();
    }

    function assertEligibilityEOA(
        C.Eligibility calldata x,
        Proof calldata p,
        FinalizedStateProofVerifier.State calldata account
    ) external view returns (bytes32 blockHash) {
        blockHash = _eligibility(x, p);
        _assertEOA(x.wallet, blockHash, account);
    }

    function _assertEOA(address wallet, bytes32 blockHash, FinalizedStateProofVerifier.State calldata account)
        private
        view
    {
        if (
            wallet.code.length != 0 || account.account != wallet || account.chainId != sourceChain
                || account.network != sourceNetwork || account.blockHash != blockHash || account.codeHash != EMPTY_CODE
        ) revert InvalidCheckpoint();
        verifier.assertEOA(account);
    }

    function _eligibility(C.Eligibility calldata x, Proof calldata p) private view returns (bytes32 blockHash) {
        if (x.wallet == address(0) || x.from > x.until || x.until >= block.timestamp) revert InvalidCheckpoint();
        uint64 checkpointTime = _assert(
            C.eligibilityKey(x.wallet, x.from, x.until),
            C.eligibilityHash(sourceChain, sourceNetwork, sourceJournal, x),
            p
        );
        if (checkpointTime <= x.until) revert InvalidCheckpoint();
        return p.state.blockHash;
    }

    function _assert(bytes32 key, bytes32 value, Proof calldata p) private view returns (uint64) {
        FinalizedStateProofVerifier.State calldata s = p.state;
        if (
            address(verifier).codehash != verifierCodeHash || s.chainId != sourceChain || s.network != sourceNetwork
                || s.account != sourceJournal || s.codeHash != sourceCodeHash
        ) revert InvalidCheckpoint();
        (uint256 actual, uint64 checkpointTime) = verifier.storageValue(s, keccak256(abi.encode(key, uint256(0))), p.storageProof);
        if (bytes32(actual) != value) revert InvalidCheckpoint();
        return checkpointTime;
    }
}

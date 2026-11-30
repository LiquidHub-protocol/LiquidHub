// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {
    GovernanceCrossChainTypes as C,
    ICanonicalExposureHistory,
    ICanonicalEligibilityHistory
} from "./GovernanceCrossChainTypes.sol";
import {LPPrincipalWitness} from "../LPPrincipalWitness.sol";

interface IEligibilityTimeEpoch {
    function epochAtTime(address wallet, uint64 checkpointTime) external view returns (uint64);
    function nativeIdentityAtTime(address wallet, uint64 checkpointTime) external view returns (bool);
}

interface IRebateMembershipGovernor { function governance() external view returns (address); }
interface IRebateGovernorSafety { function safetyVerifier() external view returns (address); }
interface IRebateSafetyWitness { function principalWitness() external view returns (LPPrincipalWitness); }
interface IRebateNativeScope { function nativeIdentitySince(address wallet) external view returns (uint64); }
interface IRebateExposureScope { function multichainHub() external view returns (IRebateNativeScope); }

/// @notice A fixed, permissionless exporter. Slot zero and its canonical keys
/// are deliberately part of the proof ABI. There is no root/balance setter.
contract GovernanceCheckpointJournal {
    mapping(bytes32 => bytes32) public commitments; // STORAGE SLOT 0. Never move.
    ICanonicalExposureHistory public immutable exposure;
    ICanonicalEligibilityHistory public immutable membership;
    bytes32 public immutable network;
    event CheckpointPublished(bytes32 indexed key, bytes32 commitment);
    error InvalidCheckpoint();

    constructor(address exposure_, address membership_, bytes32 network_) {
        require(exposure_.code.length != 0 && network_ != 0);
        exposure = ICanonicalExposureHistory(exposure_);
        membership = ICanonicalEligibilityHistory(membership_);
        network = network_;
    }

    function publishExposure(address wallet, uint64 checkpointTime) external returns (bytes32 key, C.Exposure memory x) {
        if (wallet == address(0) || checkpointTime == 0 || checkpointTime % C.EPOCH != 0 || checkpointTime > block.timestamp) revert InvalidCheckpoint();
        x = exposure.historicalExposure(wallet, checkpointTime);
        if (!x.valid || x.checkpointTime != checkpointTime) revert InvalidCheckpoint();
        key = C.exposureKey(wallet, checkpointTime);
        _write(key, C.exposureHash(block.chainid, network, address(this), wallet, x));
    }

    function publishEligibility(address wallet, uint64 from, uint64 until)
        external
        returns (bytes32 key, C.Eligibility memory x)
    {
        if (address(membership).code.length == 0 || wallet == address(0) || from > until || until >= block.timestamp) {
            revert InvalidCheckpoint();
        }
        x = _eligibility(wallet, from, until);
        key = C.eligibilityKey(wallet, from, until);
        _write(key, C.eligibilityHash(block.chainid, network, address(this), x));
    }

    /// @notice Separate slot from membership. A contract admitted to its native seat cannot
    /// export that identity during the same epoch, even if its delegation is later removed.
    function publishRebateIdentity(address wallet, uint64 from, uint64 until, bytes calldata header,
        bytes calldata child, bytes[] calldata accountProof) external returns (bytes32 key, bool portable)
    {
        C.Eligibility memory x = _eligibility(wallet, from, until);
        if (!x.eligible || x.epoch == 0) revert InvalidCheckpoint();
        if (!nativeRebateIdentity(wallet, from, until)) {
            portable = rebateWitness().accountAtTime(wallet, until, header, child, accountProof);
        }
        key = C.rebateIdentityKey(x);
        _write(key, C.rebateIdentityHash(block.chainid, network, address(this), x, portable));
    }

    function nativeRebateIdentity(address wallet, uint64 from, uint64 until) public view returns (bool) {
        if (IEligibilityTimeEpoch(membership.timeHistory()).nativeIdentityAtTime(wallet, from)) return true;
        IRebateNativeScope hub = IRebateExposureScope(address(exposure)).multichainHub();
        if (address(hub) == address(0)) return false;
        uint64 since = hub.nativeIdentitySince(wallet);
        return since != 0 && since <= until;
    }

    function rebateWitness() public view returns (LPPrincipalWitness) {
        address governor = IRebateMembershipGovernor(address(membership)).governance();
        return IRebateSafetyWitness(IRebateGovernorSafety(governor).safetyVerifier()).principalWitness();
    }

    function _eligibility(address wallet, uint64 from, uint64 until) private view returns (C.Eligibility memory x) {
        if (wallet == address(0) || from > until || until >= block.timestamp) revert InvalidCheckpoint();
        x = C.Eligibility(wallet, from, until, IEligibilityTimeEpoch(membership.timeHistory()).epochAtTime(wallet, from), false);
        bytes32 published = commitments[C.eligibilityKey(wallet, from, until)];
        if (published == 0) {
            x.eligible = membership.eligibleThroughoutTime(wallet, from, until);
        } else if (C.eligibilityHash(block.chainid, network, address(this), x) != published) {
            // An already authenticated historical fact survives a later outage of live financial observations.
            x.eligible = true;
            if (C.eligibilityHash(block.chainid, network, address(this), x) != published) revert InvalidCheckpoint();
        }
    }

    function _write(bytes32 key, bytes32 value) private {
        bytes32 old = commitments[key];
        if (old != 0) {
            if (old != value) revert InvalidCheckpoint();
            return;
        }
        commitments[key] = value;
        emit CheckpointPublished(key, value);
    }
}

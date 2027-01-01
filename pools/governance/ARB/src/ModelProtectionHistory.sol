// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {IObjectivePoolSafety} from "./interfaces/IObjectivePoolSafety.sol";

interface IModelProtectionContext {
    function registry() external view returns (address);
    function safetyVerifier() external view returns (IObjectivePoolSafety);
    function chainGateway() external view returns (address);
}

interface IModelProtectionRegistry {
    function governancePools(address vault)
        external view returns (address, address, bytes32, uint8, uint8, bool, bool);
    function remotePools(bytes32 canonicalId)
        external view returns (uint256, address, bytes32, bytes32, uint64, uint8, bool);
}

interface IModelProtectionGateway {
    function capacityReceiptAdapter(bytes32 poolId) external view returns (address);
    function assertRetirementEvidence(bytes32 canonicalId, uint8 reason, bytes32 evidence) external view;
}

interface IProtectionRecurrence {
    function verifiedRecurrence(bytes32 subject, uint8 reason, bytes32 previous, bytes32 current, uint64 afterTime)
        external view returns (bool);
}

/// @dev Part of the existing installation guard. The calling catalogue owns
/// its own namespace. A publication alias cannot reset a fingerprint's quota.
abstract contract ModelProtectionHistory {
    error InvalidState();

    struct LastIncident {
        bytes32 subject;
        bytes32 evidence;
        uint64 startedAt;
    }

    struct History {
        uint64[] starts;
        mapping(bytes32 => bool) consumed;
        mapping(uint8 => LastIncident) lastByReason;
    }

    mapping(address => mapping(bytes32 => History)) private _history;

    event ModelIncidentConsumed(address indexed catalogue, bytes32 indexed fingerprint,
        bytes32 indexed evidence, bytes32 subject, uint8 reason, uint64 startedAt);

    function protectionHistory(address catalogue, bytes32 fingerprint)
        external view returns (uint256 count, uint64 latest, uint64 previous, uint64 nextStart)
    {
        uint64[] storage starts = _history[catalogue][fingerprint].starts;
        count = starts.length;
        if (count != 0) {
            latest = starts[count - 1];
            nextStart = latest + T.PROTECTION_LENGTH;
        }
        if (count >= 2) {
            previous = starts[count - 2];
            if (previous + 90 days > nextStart) nextStart = previous + 90 days;
        }
    }

    /// @dev Validate at support and again at activation. No slot is consumed
    /// until a majority succeeds. A failed continuity check rolls this back.
    function verifyModelIncident(address governance, uint256 chainId, bytes32 modelId, bytes32 fingerprint,
        bytes32 subject, uint8 reason, bytes32 evidence, bool activate) external
    {
        History storage h = _history[msg.sender][fingerprint];
        uint256 n = h.starts.length;
        if (h.consumed[evidence] || (n != 0 && block.timestamp < h.starts[n - 1] + T.PROTECTION_LENGTH)
            || (n >= 2 && block.timestamp < h.starts[n - 2] + 90 days)) revert InvalidState();
        _assertIncident(governance, chainId, modelId, subject, reason, evidence);
        LastIncident storage prior = h.lastByReason[reason];
        if (prior.evidence != 0) {
            if (subject != prior.subject) revert InvalidState();
            IModelProtectionContext g = IModelProtectionContext(governance);
            address verifier = chainId == block.chainid ? address(g.safetyVerifier())
                : IModelProtectionGateway(g.chainGateway()).capacityReceiptAdapter(subject);
            if (!IProtectionRecurrence(verifier).verifiedRecurrence(
                subject, reason, prior.evidence, evidence, prior.startedAt
            )) revert InvalidState();
        }
        if (activate) {
            uint64 start = uint64(block.timestamp);
            h.starts.push(start);
            h.consumed[evidence] = true;
            h.lastByReason[reason] = LastIncident(subject, evidence, start);
            emit ModelIncidentConsumed(msg.sender, fingerprint, evidence, subject, reason, start);
        }
    }

    /// @dev Find the first intersecting hold, including one in progress at
    /// the start. Only a hold starting BEFORE the current cutoff can extend
    /// it. Each real budget (30 or 7 days) can intersect at most two holds.
    function protectionDeadline(bytes32 fingerprint, uint64 from, uint64 budget)
        external view returns (uint64 cutoff)
    {
        uint64[] storage starts = _history[msg.sender][fingerprint].starts;
        uint256 length = starts.length;
        uint256 lo;
        uint256 hi = length;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (starts[mid] + T.PROTECTION_LENGTH <= from) lo = mid + 1;
            else hi = mid;
        }
        cutoff = from + budget;
        for (; lo < length; ++lo) {
            uint64 start = starts[lo];
            if (start >= cutoff) break;
            cutoff += start + T.PROTECTION_LENGTH - (start > from ? start : from);
        }
    }

    function _assertIncident(
        address governance,
        uint256 chainId,
        bytes32 modelId,
        bytes32 subject,
        uint8 reason,
        bytes32 evidence
    ) private view {
        if (subject == 0 || evidence == 0 || reason < 1 || reason > 3) revert InvalidState();
        IModelProtectionContext g = IModelProtectionContext(governance);
        IModelProtectionRegistry registry = IModelProtectionRegistry(g.registry());
        if (chainId == block.chainid) {
            if (uint256(subject) > type(uint160).max) revert InvalidState();
            address vault = address(uint160(uint256(subject)));
            (,, bytes32 boundModel,, uint8 lifecycle, bool counted, bool safetyClosed) =
                registry.governancePools(vault);
            if (boundModel != modelId || lifecycle != 0 || !counted || safetyClosed)
                revert InvalidState();
            g.safetyVerifier().assertEvidence(vault, reason, evidence);
        } else {
            (uint256 remoteChain,, , bytes32 boundModel,, uint8 lifecycle, bool counted) =
                registry.remotePools(subject);
            if (remoteChain != chainId || boundModel != modelId || lifecycle != 0 || !counted)
                revert InvalidState();
            IModelProtectionGateway(g.chainGateway()).assertRetirementEvidence(subject, reason, evidence);
        }
    }
}

// Temporary CI probe for contract-source detection.

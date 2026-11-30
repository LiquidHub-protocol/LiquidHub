// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {MultichainExposureHub, IFinalityRevision} from "./MultichainExposureHub.sol";
import {GovernanceCrossChainTypes as C} from "./GovernanceCrossChainTypes.sol";
import {FinalizedCheckpointReceiver} from "./FinalizedCheckpointReceiver.sol";

interface IActivationMembership {
    function exposure() external view returns (address);
    function revision() external view returns (uint64);
    function seatCount() external view returns (uint256);
    function seats(uint256 seat) external view returns (
        address wallet, uint64 epoch, uint64 admittedAt, uint64 admittedBlock,
        uint64 excludedAt, uint64 excludedBlock, uint8 exclusionReason, bool active
    );
}

/// @notice A voted remote network remains outside the financial electorate
/// until its finalized exposure is available for every current member. Pages
/// may be supplied by anyone; an unavailable proof never changes active votes.
contract GovernanceChainActivationGate {
    uint256 public constant PAGE = 16;
    MultichainExposureHub public immutable hub;
    IActivationMembership public immutable membership;
    address public pendingFinalitySource;
    bytes32 public pendingFinalityCodeHash;
    mapping(uint256 => FinalizedCheckpointReceiver) public pendingReceiver;
    mapping(uint256 => bytes32) public pendingCodeHash;

    struct Preparation {
        uint64 checkpointTime;
        uint64 membershipRevision;
        uint64 invalidationRevision;
        uint64 startedAt;
        uint64 expiresAt;
        uint256 seats;
        uint256 chains;
        uint256 cursor;
    }
    // Separate cursors by epoch: a public caller selecting another valid epoch
    // must not reset (or reserve) an in-progress activation for this chain.
    mapping(uint256 => mapping(uint64 => Preparation)) public preparations;
    error Unavailable();
    event ChainStaged(uint256 indexed chain, address receiver);
    event ActivationAdvanced(uint256 indexed chain, uint64 indexed checkpointTime, uint256 cursor, bool activated);

    constructor(MultichainExposureHub hub_, IActivationMembership membership_) {
        if (address(hub_).code.length == 0 || address(membership_).code.length == 0
            || membership_.exposure() != address(hub_.localJournal())) revert Unavailable();
        hub = hub_;
        membership = membership_;
    }

    function stageChain(uint256 chain, FinalizedCheckpointReceiver receiver) external {
        if (msg.sender != address(hub) || chain == 0 || chain == block.chainid
            || address(hub.receivers(chain)) != address(0) || address(pendingReceiver[chain]) != address(0)
            || address(receiver).code.length == 0 || receiver.sourceChain() != chain) revert Unavailable();
        address source = address(receiver.verifier().roots());
        if (source.code.length == 0) revert Unavailable();
        address bound = hub.finalitySource();
        if (bound == address(0)) bound = pendingFinalitySource;
        if (bound == address(0)) {
            pendingFinalitySource = source;
            pendingFinalityCodeHash = source.codehash;
        } else if (source != bound || source.codehash != (hub.finalitySource() == address(0)
            ? pendingFinalityCodeHash : hub.finalityCodeHash())) revert Unavailable();
        pendingReceiver[chain] = receiver;
        pendingCodeHash[chain] = address(receiver).codehash;
        emit ChainStaged(chain, address(receiver));
    }

    function _finalityRevision(address source, uint256 activeChains, uint256 pendingChain,
        FinalizedCheckpointReceiver receiver) private view returns (uint64)
    {
        IFinalityRevision store = IFinalityRevision(source);
        return store.exposureInvalidationRevisionThrough(uint64(activeChains))
            + store.invalidations(pendingChain, receiver.sourceNetwork());
    }

    function prepare(uint256 chain, uint64 checkpointTime, uint256 maximum) external returns (bool activated) {
        FinalizedCheckpointReceiver receiver = pendingReceiver[chain];
        if (address(receiver) == address(0) || address(receiver).codehash != pendingCodeHash[chain]
            || maximum == 0 || maximum > PAGE
            || checkpointTime == 0 || checkpointTime % C.EPOCH != 0 || checkpointTime > block.timestamp
            || block.timestamp > uint256(checkpointTime) + receiver.maxLag()
            || hub.chainHorizon(chain) < checkpointTime) revert Unavailable();
        uint256 activeChains = hub.chainCount();
        if (activeChains != 0 && (hub.snapshotTime() == 0 || checkpointTime <= hub.referenceTime())) revert Unavailable();
        uint64 revision = membership.revision();
        address source = hub.finalitySource() == address(0) ? pendingFinalitySource : hub.finalitySource();
        if (source == address(0) || source.codehash != (hub.finalitySource() == address(0)
            ? pendingFinalityCodeHash : hub.finalityCodeHash())) revert Unavailable();
        uint64 finalityRevision = _finalityRevision(source, activeChains, chain, receiver);
        Preparation storage p = preparations[chain][checkpointTime];
        if (p.membershipRevision != revision || p.invalidationRevision != finalityRevision
            || p.seats != membership.seatCount() || p.chains != activeChains
            || block.timestamp > uint256(p.startedAt) + 4 hours) {
            p.checkpointTime = checkpointTime;
            p.membershipRevision = revision;
            p.invalidationRevision = finalityRevision;
            p.startedAt = uint64(block.timestamp);
            p.expiresAt = checkpointTime + receiver.maxLag();
            p.seats = membership.seatCount();
            p.chains = activeChains;
            p.cursor = 0;
        }
        if (block.timestamp > p.expiresAt) revert Unavailable();

        // First check each chain horizon, even when the founder is the only
        // seat. Then check every non-founder seat on every active and pending
        // chain. One flat cursor keeps the gas bound independent of chain count.
        uint256 width = p.chains + 1;
        uint256 total = p.seats * width;
        uint256 end = p.cursor + maximum;
        if (end > total) end = total;
        for (uint256 i = p.cursor; i < end; ++i) {
            uint256 slot = i % width;
            uint256 sourceChain = slot == p.chains ? chain : hub.chainIds(slot);
            if (i < width) {
                if (hub.chainHorizon(sourceChain) < checkpointTime) revert Unavailable();
                uint64 expiry = checkpointTime + (slot == p.chains ? receiver.maxLag() : hub.receivers(sourceChain).maxLag());
                if (block.timestamp > expiry) revert Unavailable();
                if (expiry < p.expiresAt) p.expiresAt = expiry;
                continue;
            }
            uint256 seat = i / width + 1;
            (address wallet,,,,,,,bool active) = membership.seats(seat);
            if (active) {
                (bool native,,,,,) = hub.nativeScopes(wallet);
                if (wallet.code.length != 0) {
                    hub.refreshAt(wallet, checkpointTime, 1); // Pins a contract account before EIP-7702 code can be removed.
                    native = true;
                }
                if (native) continue; // Native-only accounts do not have a remote EOA identity.
                bytes32 hash = hub.observedRoot(sourceChain, wallet, checkpointTime);
                FinalizedCheckpointReceiver proven = slot == p.chains ? receiver : hub.receivers(sourceChain);
                if (hash == 0 || wallet == address(0) || address(proven) == address(0)) revert Unavailable();
                (bytes32 root, uint64 finalizedAt) = proven.verifier().roots().finalizedStateRoot(
                    sourceChain, proven.sourceNetwork(), hash
                );
                if (root == 0 || finalizedAt == 0) revert Unavailable();
            }
        }
        p.cursor = end;
        if (end != total) {
            emit ActivationAdvanced(chain, checkpointTime, end, false);
            return false;
        }
        if (revision != membership.revision() || finalityRevision != _finalityRevision(source, activeChains, chain, receiver))
            revert Unavailable();
        delete preparations[chain][checkpointTime];
        hub.addChain(chain, receiver);
        delete pendingReceiver[chain];
        delete pendingCodeHash[chain];
        emit ActivationAdvanced(chain, checkpointTime, end, true);
        return true;
    }
}

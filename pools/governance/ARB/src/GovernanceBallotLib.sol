// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {TechnicalGovernance} from "./TechnicalGovernance.sol";
import {GovernanceExecutionLib} from "./GovernanceExecutionLib.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {GovernanceCapitalSnapshots} from "./GovernanceCapitalSnapshots.sol";
import {ElectorateSnapshots} from "./ElectorateSnapshots.sol";

interface IProposalValidity {
    function decisionDeadline(uint256 id) external view returns (uint64);
    function assertDecisionValid(uint256 id) external view;
    function assertDecisionValidForOpening(uint256 id) external view;
}
interface IFounderFactoryPhase {
    function founderFactoryPhaseActive() external view returns (bool);
}

interface IReviewClosure {
    function releaseClosure(address vault, bytes32 decision) external;
}

/// @notice Fixed linked ballot state machine. No owner, upgrades or arbitrary calls.
/// Delegate execution preserves the Governor's identity at each integration.
library GovernanceBallotLib {
    uint256 private constant MIN_MEMBERS = 3;
    uint256 private constant MIN_BINDING_MEMBERS = 100;
    uint64 private constant TECHNICAL_DURATION = 7 days;
    uint256 private constant MAX_TECHNICAL_BALLOTS = 4;
    uint256 private constant MAX_NON_POOL_BALLOTS = 3;
    uint64 internal constant AUTHOR_INTERVAL = 30 days;
    uint64 internal constant POOL_DISCUSSION_MIN = 48 hours;
    uint64 internal constant POOL_DISCUSSION_MAX = 7 days;
    error Unauthorized();
    error InvalidProposal();
    error InvalidTiming();
    error NotEligible();
    error QuorumUnavailable();
    error ValidationUnavailable();
    uint256 internal constant VALIDITY_GAS = 8_000_000;

    // Recorded per proposal, consumed only at an actual opening. A cancelled
    // draft must never alter the author's ordinary clock or the prior path.
    struct DossierPath {
        bytes32 configuration;
        bytes32 request;
        uint32 steps;
        bool expedited;
    }

    struct AuthorClock {
        uint256 lastBallot;
        uint64 nextOpening;
        mapping(uint256 => DossierPath) path;
    }

    struct State {
        uint64 finalizedTechnicalCount;
        mapping(uint64 => bool) finalizedOrder;
        mapping(uint64 => uint256) orderProposal;
        mapping(uint256 => mapping(address => bool)) rotationConsent;
        mapping(uint256 => uint256) proposalSnapshots;
        mapping(uint256 => uint256) attendanceCursor;
        mapping(uint256 => bool) _attendanceInvalid;
        mapping(uint256 => address) proposalAuthor;
        uint256 lastStatutoryElectorate;
        uint256 proposalCount;
        uint256[] maintenanceProposals;
        mapping(uint256 => uint256) maintenanceIndex;
        uint64 technicalOpenedCount;
        uint64 closedTechnicalCount;
        uint256 readyHead;
        uint256 readyFirst;
        uint256 readyLast;
        uint256 readyLength;
        mapping(uint256 => uint256) readyNext;
        mapping(uint256 => uint256) readyPrev;
        uint256[4] _liveTechnical;
        mapping(uint256 => uint256) activeTechnicalProposal;
        mapping(uint256 => AuthorClock) authors;
        mapping(uint256 => TechnicalGovernance.Proposal) _proposals;
        mapping(bytes32 => TechnicalGovernance.Root) roots;
        mapping(bytes32 => bytes32) currentRoot;
        mapping(bytes32 => uint64) rootGeneration;
        mapping(uint256 => mapping(uint256 => uint8)) voteOfSeat;
        mapping(uint256 => mapping(uint256 => bool)) supportOfSeat;
        mapping(uint256 => bool) poolReadyForSlot;
        mapping(bytes32 => bytes32) founderIntentByInstance;
        mapping(uint256 => T.InstanceRequest) poolRequests;
        uint256 founderEpoch;
        mapping(uint256 => uint256) founderBallotEpoch;
        // The original tie and its unopened successor share one immutable cutoff.
        mapping(uint256 => uint64) poolReopenUntil;
    }
    event ProposalCreated(uint256 indexed proposalId, T.Action action, bytes32 indexed root, bytes32 dossierHash);
    event ProposalSupported(uint256 indexed proposalId, uint256 indexed seat, uint8 count);
    event ProposalWithdrawn(uint256 indexed proposalId, uint256 indexed proposerSeat);
    event BallotOpened(uint256 indexed proposalId, uint64 start, uint64 end, uint256 electorate, uint256 quorum);
    event VoteCast(uint256 indexed proposalId, uint256 indexed seat, address indexed wallet, uint8 choice);
    event BallotFinalized(
        uint256 indexed proposalId,
        TechnicalGovernance.Result result,
        uint64 eta,
        uint256 yes,
        uint256 no,
        uint256 abstain
    );
    event DecisionExecuted(uint256 indexed proposalId, bytes32 indexed decisionId);
    event GovernanceWork(uint8 category, bytes32 indexed key, address indexed executor);
    event ProposalInvalidated(uint256 indexed proposalId, bytes32 reason);
    event ProposalCancelled(uint256 indexed proposalId, bytes32 reason);
    event FounderFactoryIntentBound(bytes32 indexed instanceId, bytes32 indexed requestHash, uint256 indexed proposalId);

    function propose(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        T.Action action,
        bytes calldata payload,
        bytes32 dossierHash,
        uint256 seat
    ) external returns (uint256 id) {
        if(T.poolPrerequisite(action)) revert InvalidProposal();
        bool founderFactory = seat == 1 && action == T.Action.AuthorizeInstance && _prepareFounderPhase(d);
        id = _propose(b, d, policy, action, payload, dossierHash, seat, founderFactory);
        if (action == T.Action.AuthorizeInstance) {
            T.InstanceRequest memory request = abi.decode(payload, (T.InstanceRequest));
            _recordPoolIntent(b, id, request.instanceId, keccak256(abi.encode(request)), request.modelId, request.configurationHash);
        } else if (action == T.Action.ApproveDossierDependencies) {
            (bytes32 model, bytes32 configuration) = abi.decode(payload, (bytes32, bytes32));
            _linkStep(b, id, model, configuration, 0);
        }
    }

    function proposePoolPrerequisite(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        T.Action action,
        bytes calldata payload,
        bytes32 dossierHash,
        T.InstanceRequest calldata request,
        uint256 seat
    ) external returns (uint256 id) {
        bool initial = seat == 1 && _prepareFounderPhase(d);
        bytes32 intent = GovernanceExecutionLib.validatePoolPrerequisite(d,action,payload,request);
        id = _propose(b, d, policy, action, payload, dossierHash, seat, initial);
        b.poolRequests[id] = request;
        _recordPoolIntent(b, id, request.instanceId, intent, request.modelId, request.configurationHash);
    }

    function _recordPoolIntent(State storage b, uint256 id, bytes32 instance, bytes32 intent, bytes32 model, bytes32 configuration) private {
        _checkCommittedIntent(b, instance, intent);
        b._proposals[id].founderFactoryIntent = intent;
        b._proposals[id].founderFactoryInstance = instance;
        if (!b._proposals[id].founderFactory) {
            _linkStep(b, id, model, configuration, intent);
            if (block.timestamp + POOL_DISCUSSION_MAX <= authorDeadline(b, b._proposals[id].proposerSeat)) {
                revert InvalidTiming();
            }
        }
        emit FounderFactoryIntentBound(instance, intent, id);
    }

    // The address ballot binds the model and the complete published configuration.
    // Once a full request is available it must stay identical across every step,
    // including when an address ballot sits between two prerequisites.
    function _linkStep(State storage b, uint256 id, bytes32 model, bytes32 configuration, bytes32 request) private {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        AuthorClock storage clock = b.authors[p.proposerSeat];
        uint256 last = clock.lastBallot;
        DossierPath storage prior = clock.path[last];
        bytes32 key = keccak256(abi.encode(model, configuration));
        DossierPath storage next = clock.path[id];
        next.configuration = key;
        next.request = request;
        next.steps = uint32(1) << uint8(p.action);
        if (prior.steps == 0 || prior.configuration != key || (prior.steps & next.steps) != 0
            || b._proposals[last].result != TechnicalGovernance.Result.Executed
            || b._proposals[last].action == T.Action.AuthorizeInstance
            || (prior.request != 0 && request != 0 && prior.request != request)) return;
        next.expedited = true;
        next.steps |= prior.steps;
        if (request == 0) next.request = prior.request;
    }

    function authorDeadline(State storage b, uint256 seat) internal view returns (uint64) {
        AuthorClock storage clock = b.authors[seat];
        return clock.path[b.activeTechnicalProposal[seat]].expedited ? 0 : clock.nextOpening;
    }

    function _checkCommittedIntent(State storage b, bytes32 instance, bytes32 intent) private view {
        bytes32 committed = b.founderIntentByInstance[instance];
        if (committed != bytes32(0) && committed != intent) revert InvalidProposal();
    }

    function _propose(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        T.Action action,
        bytes calldata payload,
        bytes32 dossierHash,
        uint256 seat,
        bool founderFactory
    ) private returns (uint256 id) {
        if (
            action == T.Action.Admission || action == T.Action.Readmission || b.activeTechnicalProposal[seat] != 0
                || dossierHash == bytes32(0)
        ) revert InvalidProposal();
        if (founderFactory && (seat != 1 || !_factoryAction(action) || !_founderPhase())) revert InvalidProposal();
        uint256 recused = GovernanceExecutionLib.validateAction(d, action, payload, 0);
        // A member has a financial interest in its pool, including decisions
        // authorizing prerequisites for that exact instance. The founding seat
        // receives no external author share on company pools.
        if (seat > 1 && _factoryAction(action)) recused = seat;
        if (action == T.Action.ApproveDossierDependencies) {
            recused = d.snapshots.capitalSnapshots().bindDependencyBallot(payload, msg.sender, dossierHash);
        }
        GovernanceExecutionLib.validatePolicy(policy, action, payload);
        id = GovernanceExecutionLib.createBallot(b, action, payload, dossierHash, seat, recused, founderFactory);
        b.activeTechnicalProposal[seat] = id;
        if (_factoryAction(action)) {
            // The exact pool is already checked by the catalogue. Its author
            // may open a ballot without finding a second sponsor, after the
            // public discussion window. Other actions retain two supporters.
            if (!founderFactory) {
                b.supportOfSeat[id][seat] = true;
                b._proposals[id].supportCount = 1;
                emit ProposalSupported(id, seat, 1);
            }
            _queueTechnical(b, id);
        } else if (seat != b._proposals[id].recusedSeat) _support(b, id, seat);
    }

    function _factoryAction(T.Action action) private pure returns (bool) {
        return action==T.Action.AuthorizeInstance||T.poolPrerequisite(action);
    }

    function _founderMandateValid(State storage b, uint256 id) private view returns (bool) {
        return b.founderBallotEpoch[id] == b.founderEpoch && _founderPhase();
    }

    function _founderPhase() private view returns (bool) {
        return IFounderFactoryPhase(address(this)).founderFactoryPhaseActive();
    }

    function _prepareFounderPhase(GovernanceExecutionLib.Dependencies memory d) private returns (bool) {
        if (_founderPhase()) return true;
        d.membership.reconcileFactoryThreshold();
        return _founderPhase();
    }

    function support(
        State storage b,
        uint256 id,
        uint256 seat
    ) external {
        _support(b, id, seat);
    }

    function withdrawProposal(
        State storage b,
        uint256 id,
        uint256 seat
    ) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (p.proposerSeat != seat || p.start != 0 || p.result != TechnicalGovernance.Result.Pending) {
            revert InvalidProposal();
        }
        p.result = TechnicalGovernance.Result.Withdrawn;
        if (p.queued) _removeReady(b, id);
        p.queued = false;
        delete b.activeTechnicalProposal[seat];
        _untrack(b, id);
        emit ProposalWithdrawn(id, seat);
    }

    function _support(
        State storage b,
        uint256 id,
        uint256 seat
    ) private {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (
            p.dossierHash == bytes32(0) || p.start != 0 || p.result != TechnicalGovernance.Result.Pending
                || b.supportOfSeat[id][seat] || seat == p.recusedSeat || _factoryAction(p.action)
        ) {
            revert InvalidProposal();
        }
        b.supportOfSeat[id][seat] = true;
        ++p.supportCount;
        if (p.supportCount == 2) _queueTechnical(b, id);
        emit ProposalSupported(id, seat, p.supportCount);
    }

    function _queueTechnical(
        State storage b,
        uint256 id
    ) private {
        if (b._proposals[id].queued) revert InvalidProposal();
        b._proposals[id].queued = true;
        if (b.readyLast == 0) b.readyFirst = id;
        else {
            b.readyNext[b.readyLast] = id;
            b.readyPrev[id] = b.readyLast;
        }
        b.readyLast = id;
        ++b.readyLength;
    }

    function _removeReady(State storage b, uint256 id) private {
        uint256 previous = b.readyPrev[id];
        uint256 next = b.readyNext[id];
        if (previous == 0) b.readyFirst = next;
        else b.readyNext[previous] = next;
        if (next == 0) b.readyLast = previous;
        else b.readyPrev[next] = previous;
        delete b.readyPrev[id];
        delete b.readyNext[id];
        --b.readyLength;
        ++b.readyHead;
    }

    function openNextTechnical(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy
    ) external returns (uint256 id) {
        if (!d.installed || b.readyLength == 0) {
            revert QuorumUnavailable();
        }
        id = b.readyFirst;
        _removeReady(b, id);
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        p.queued = false;
        if (p.result != TechnicalGovernance.Result.Pending) return 0;
        if (p.start != 0) revert InvalidTiming();
        if (p.founderFactory && !_founderMandateValid(b, id)) {
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Cancelled, keccak256("FOUNDER_PHASE_ENDED"));
            return 0;
        }
        bool discussion = _factoryAction(p.action) && !p.continuation;
        if (discussion && !b.poolReadyForSlot[id] && block.timestamp >= uint256(p.createdAt) + POOL_DISCUSSION_MAX) {
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Cancelled, keccak256("POOL_DISCUSSION_EXPIRED"));
            return 0;
        }
        if ((discussion && block.timestamp < uint256(p.createdAt) + POOL_DISCUSSION_MIN)
            || (!p.founderFactory && block.timestamp < authorDeadline(b, p.proposerSeat))
            || !_validForOpening(id)) {
            // An unavailable or stale dossier cannot hold the public FIFO.
            // Preserve it for a later retry or objective invalidation, without a bounty.
            _queueTechnical(b, id);
            return 0;
        }
        _processElectorate(b, d, policy, id, 64);
        if (b.proposalSnapshots[id] == 0 && p.result == TechnicalGovernance.Result.Pending) {
            _queueTechnical(b, id);
            return 0;
        }
    }

    function _validForOpening(uint256 id) private view returns (bool) {
        // A failed read is never proof that a proposal should be cancelled.
        // Bound its gas and reserve enough to move the head behind ready peers.
        if (gasleft() < VALIDITY_GAS + VALIDITY_GAS / 63 + 400_000) revert ValidationUnavailable();
        try IProposalValidity(address(this)).assertDecisionValidForOpening{gas: VALIDITY_GAS}(id) {}
        catch { return false; }
        return true;
    }

    function processElectorate(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id,
        uint256 maximum
    ) external {
        // Only openNextTechnical may initialize preparation after the queue's opening
        // checks. Public callers may resume or refresh that existing work.
        if (b.proposalSnapshots[id] == 0) revert InvalidProposal();
        _processElectorate(b, d, policy, id, maximum);
    }

    function _processElectorate(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id,
        uint256 maximum
    ) private {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (p.start != 0) return;
        if (p.result != TechnicalGovernance.Result.Pending) revert InvalidProposal();
        if (p.founderFactory && !_founderMandateValid(b, id)) {
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Cancelled, keccak256("FOUNDER_PHASE_ENDED"));
            return;
        }
        // Only a pool with a complete eligible electorate and a second valid
        // opening check may wait for a ballot slot past the review deadline.
        if (_factoryAction(p.action)
            && !p.continuation && !b.poolReadyForSlot[id]
            && block.timestamp >= uint256(p.createdAt) + POOL_DISCUSSION_MAX) {
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Cancelled, keccak256("POOL_DISCUSSION_EXPIRED"));
            return;
        }
        (uint256 snapshotId, uint256 n,, bool ready) = d.snapshots.prepareBallot(
            id, b.proposalSnapshots[id], maximum, p.action != T.Action.Orientation && !p.founderFactory,
            p.founderFactory, p.recusedSeat
        );
        b.proposalSnapshots[id] = snapshotId;
        if (!ready) return;
        // Once preparation has begun this dossier is outside the FIFO. An
        // unavailable second read must not roll back another proposal's turn.
        // Reserve enough gas for the final validity check and opening.
        if (!_validForOpening(id)) return;
        // Ordinary ballots keep their existing three slots. Only a pool
        // authorization may use the fourth, so advisory votes cannot prevent
        // a ready pool from opening throughout its review window.
        bool poolBallot = _factoryAction(p.action);
        uint256 limit = poolBallot ? MAX_TECHNICAL_BALLOTS : MAX_NON_POOL_BALLOTS;
        uint256 slot = limit;
        for (uint256 j; j < limit; ++j) {
            uint256 i = poolBallot ? (j + MAX_NON_POOL_BALLOTS) % MAX_TECHNICAL_BALLOTS : j;
            TechnicalGovernance.Proposal storage live = b._proposals[b._liveTechnical[i]];
            if (b._liveTechnical[i] == 0 || live.result != TechnicalGovernance.Result.Pending
                || (live.start != 0 && block.timestamp >= deadline(b, d.snapshots, b._liveTechnical[i]))) { slot = i; break; }
        }
        if (slot == limit && !poolBallot) return;
        if (!d.snapshots.markOpened(snapshotId, slot == limit ? 0 : id, p.action == T.Action.AuthorizeInstance)) {
            delete b.poolReadyForSlot[id];
            return;
        }
        if (poolBallot && !p.continuation) b.poolReadyForSlot[id] = true;
        if (slot == limit) return;
        _cacheElectorate(p, n);
        if (p.continuation) delete b.poolReopenUntil[id];
        if (p.proposerSeat != 0 && !p.founderFactory) {
            AuthorClock storage clock = b.authors[p.proposerSeat];
            clock.lastBallot = id;
            clock.nextOpening = uint64(block.timestamp) + AUTHOR_INTERVAL;
            clock.path[id].expedited = false;
        }
        TechnicalGovernance.Root storage root = b.roots[p.root];
        if (root.order == 0) root.order = ++b.technicalOpenedCount;
        p.order = root.order;
        b.orderProposal[p.order] = id;
        p.start = uint64(block.timestamp);
        p.end = uint64(block.timestamp) + TECHNICAL_DURATION;
        p.snapshotBlock = d.snapshots.snapshot(snapshotId).blockNumber;
        b._liveTechnical[slot] = id;
        emit BallotOpened(id, p.start, p.end, p.electorate, p.quorum);
    }

    // Called exactly once, when a completed snapshot gets a voting slot.
    function _cacheElectorate(TechnicalGovernance.Proposal storage p, uint256 n) private {
        if (p.founderFactory) {
            p.electorate = 1;
            p.quorum = 1;
            return;
        }
        p.electorate = n;
        uint256 quorum = (n * (uint8(p.action) >= uint8(T.Action.RecoverWallet) ? 60 : 40) + 99) / 100;
        p.quorum = quorum < 2 ? 2 : quorum;
    }

    // At day seven the original tallies determine the deadline, even without
    // a keeper. Freeze it before counting the first late vote or closing.
    function deadline(State storage b, ElectorateSnapshots snapshots, uint256 id) internal view returns (uint64) {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        uint64 end = p.end;
        if (end == 0 || block.timestamp < end || end != p.start + TECHNICAL_DURATION
            || p.result != TechnicalGovernance.Result.Pending || p.founderFactory) return end;
        return snapshots.nearQuorum(b.proposalSnapshots[id], p.action, p.yes + p.no, p.quorum)
            ? end + 72 hours : end;
    }

    function castVote(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        uint256 id,
        uint8 choice,
        uint256 seat
    ) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (block.timestamp >= p.end) p.end = deadline(b, d.snapshots, id);
        if (
            choice < 1 || choice > 3 || p.start == 0 || block.timestamp < p.start || block.timestamp >= p.end
                || p.result != TechnicalGovernance.Result.Pending || seat == p.recusedSeat
                || p.quorum == 0 || b.voteOfSeat[id][seat] != 0 || !d.snapshots.eligibleSeat(b.proposalSnapshots[id], seat)
                || (p.founderFactory && (seat != 1 || !_founderMandateValid(b, id)))
        ) revert NotEligible();
        b.voteOfSeat[id][seat] = choice;
        if (choice == 1) ++p.yes;
        else if (choice == 2) ++p.no;
        else ++p.abstain;
        if (p.action != T.Action.Orientation && !p.founderFactory) {
            bool first = d.snapshots.recordBindingVote(b.proposalSnapshots[id], seat, choice,
                p.action, p.order > b.closedTechnicalCount ? p.order : 0, p.yes + p.no, p.quorum);
            if (first && p.end == p.start + TECHNICAL_DURATION && block.timestamp + 1 days > p.end) {
                p.end = uint64(block.timestamp) + 1 days;
            }
        }
        emit VoteCast(id, seat, msg.sender, choice);
    }

    function _expired(uint256 id) private view returns (bool) {
        uint64 until = IProposalValidity(address(this)).decisionDeadline(id);
        return until != 0 && block.timestamp >= until;
    }

    function finalize(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id
    ) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        p.end = deadline(b, d.snapshots, id);
        if (p.start == 0 || block.timestamp < p.end || p.result != TechnicalGovernance.Result.Pending) {
            revert InvalidTiming();
        }
        // The completed electorate and quorum were frozen when voting opened.
        (bool complete,, uint256 total,) = d.snapshots.status(b.proposalSnapshots[id]);
        if (!complete) revert InvalidTiming();
        if (_expired(id)) {
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Expired, 0);
            return;
        }
        if (policy.reviews[p.root].result == 1) revert InvalidTiming();
        bool invalid = p.order != 0 && total < (p.founderFactory ? 1
            : (p.action == T.Action.Orientation ? MIN_MEMBERS : MIN_BINDING_MEMBERS));
        if (p.founderFactory && !_founderMandateValid(b, id)) invalid = true;
        _advanceFinalized(b);
        uint64 first = b.finalizedTechnicalCount + 1;
        if (!d.snapshots.canFinalizeOrder(first, p.order)) revert InvalidTiming();
        b._attendanceInvalid[id] = invalid || p.founderFactory;
        bool rewardable = GovernanceExecutionLib.finalizeResult(p, d, invalid, b.proposalSnapshots[id], id);
        if (p.result == TechnicalGovernance.Result.Tie && p.action == T.Action.AuthorizeInstance) {
            // One fresh ballot at most. A second tie releases the market immediately.
            b.poolReopenUntil[id] = p.continuation ? p.finalizedAt : p.start + AUTHOR_INTERVAL + POOL_DISCUSSION_MAX;
        }
        if (p.order != 0) b.finalizedOrder[p.order] = true;
        _advanceFinalized(b);
        if (p.result != TechnicalGovernance.Result.Tie && b.activeTechnicalProposal[p.proposerSeat] == id) {
            b.activeTechnicalProposal[p.proposerSeat] = 0;
        }
        _settleAttendance(b, d, policy, id, 32);
        _maybeUntrack(b, id);
        _emitResult(id, p);
        if (p.order != 0 && !invalid && rewardable) _reward(b, d, policy, 1, keccak256(abi.encode("finalize", p.root)));
    }

    function _emitResult(uint256 id, TechnicalGovernance.Proposal storage p) private {
        emit BallotFinalized(id, p.result, p.eta, p.yes, p.no, p.abstain);
    }

    function restartTied(
        State storage b,
        uint256 id
    ) external returns (uint256 next) {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (p.result != TechnicalGovernance.Result.Tie || b.roots[p.root].currentBallot != id) {
            revert InvalidProposal();
        }
        IProposalValidity(address(this)).assertDecisionValid(id);
        next = GovernanceExecutionLib.createBallot(
            b, p.action, p.payload, p.dossierHash, p.proposerSeat, p.recusedSeat, p.founderFactory
        );
        b._proposals[next].founderFactoryIntent = p.founderFactoryIntent;
        b._proposals[next].founderFactoryInstance = p.founderFactoryInstance;
        if(T.poolPrerequisite(p.action)) b.poolRequests[next]=b.poolRequests[id];
        b.proposalAuthor[next] = b.proposalAuthor[id];
        b.activeTechnicalProposal[p.proposerSeat] = next;
        // The tied step must still wait. Carry the original dossier through the replay.
        AuthorClock storage clock = b.authors[p.proposerSeat];
        clock.path[next] = clock.path[id];
        b._proposals[next].continuation = true;
        b.poolReopenUntil[next] = b.poolReopenUntil[id];
        b._proposals[next].supportCount = p.founderFactory ? 0 : (_factoryAction(p.action) ? 1 : 2);
        _queueTechnical(b, next);
        _maybeUntrack(b, id);
    }

    function execute(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id
    ) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (
            p.result != TechnicalGovernance.Result.Adopted || block.timestamp < p.eta
                || policy.reviews[p.root].result == 1
        ) revert InvalidTiming();
        d.snapshots.assertNoEarlierReviewedEffect(p.order);
        assertDecisionValid(b, d, policy, id);
        // Only execution commits a shared instance. Publishing a draft cannot reserve another member's ID.
        if (T.poolPrerequisite(p.action)) b.founderIntentByInstance[p.founderFactoryInstance] = p.founderFactoryIntent;
        p.result = TechnicalGovernance.Result.Executed;
        bytes32 decision = keccak256(abi.encode(address(this), id, p.root));
        GovernanceExecutionLib.executeAction(d, p.action, p.payload, decision, p.eta, p.order);
        if (p.action == T.Action.Development) GovernanceExecutionLib.settleProject(policy, p.payload);
        _settleAttendance(b, d, policy, id, 32);
        _maybeUntrack(b, id);
        emit DecisionExecuted(id, decision);
        if (p.order != 0) _reward(b, d, policy, 1, keccak256(abi.encode("execute", p.root)));
    }

    function supportChallenge(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id,
        bytes32 reason,
        uint256 seat
    ) external {
        if (b._proposals[id].founderFactory || _expired(id)) revert InvalidProposal();
        GovernanceExecutionLib.supportChallenge(
            policy, b._proposals[id], id, d.snapshots, b.proposalSnapshots[id], seat, reason
        );
    }

    function castChallengeVote(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id,
        bool cancel,
        uint256 seat
    ) external {
        if (b._proposals[id].founderFactory) revert InvalidProposal();
        GovernanceExecutionLib.voteChallenge(policy, b._proposals[id].root, d.snapshots, seat, cancel);
    }

    function resolveChallenge(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id
    ) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (p.founderFactory || (p.result != TechnicalGovernance.Result.Pending && p.result != TechnicalGovernance.Result.Adopted)) {
            revert InvalidProposal();
        }
        bool cancelled = GovernanceExecutionLib.resolveChallenge(policy, p.root);
        _releaseReview(d, p);
        if (cancelled) {
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Cancelled, policy.reviews[p.root].reason);
        }
        _reward(b, d, policy, 1, keccak256(abi.encode("challenge-finalize", p.root)));
    }

    function assertDecisionValid(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id
    ) public view {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (p.dossierHash == 0) revert InvalidProposal();
        if (_expired(id)) {
            revert InvalidProposal();
        }
        if (p.founderFactory && !_founderMandateValid(b, id)) revert InvalidProposal();
        if (_factoryAction(p.action)) _checkCommittedIntent(b, p.founderFactoryInstance, p.founderFactoryIntent);
        if(p.start!=0&&p.action!=T.Action.Orientation&&!p.founderFactory
            &&!d.snapshots.financialValid(b.proposalSnapshots[id]))revert InvalidProposal();
        GovernanceExecutionLib.validateAction(d, p.action, p.payload, p.order);
        if(T.poolPrerequisite(p.action)) GovernanceExecutionLib.validatePoolPrerequisite(d,p.action,p.payload,b.poolRequests[id]);
        GovernanceExecutionLib.validatePolicy(policy, p.action, p.payload);
    }

    function invalidateProposal(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id
    ) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (
            id == 0 || id > b.proposalCount
                || (p.result != TechnicalGovernance.Result.Pending && p.result != TechnicalGovernance.Result.Adopted
                    && !(p.result == TechnicalGovernance.Result.Tie && b.roots[p.root].currentBallot == id))
        ) revert InvalidProposal();
        if (_expired(id)) {
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Expired, 0);
            return;
        }
        // Caller-selected gas cannot manufacture a failed validation. Unknown
        // errors, Panic, empty/OOG responses and near-exhausted validation are
        // unavailable evidence, never an objective cancellation or bounty.
        if(gasleft()<VALIDITY_GAS+VALIDITY_GAS/63+400_000)revert ValidationUnavailable();
        uint256 before=gasleft();
        try IProposalValidity(address(this)).assertDecisionValid{gas:VALIDITY_GAS}(id) {
            revert InvalidProposal();
        } catch (bytes memory reason) {
            if(before-gasleft()>VALIDITY_GAS/2||!GovernanceExecutionLib.objectiveInvalidity(reason))revert ValidationUnavailable();
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Invalidated, keccak256(reason));
            if (p.order != 0) _reward(b, d, policy, 1, keccak256(abi.encode("invalidate", p.root)));
        }
    }

    function _releaseReview(GovernanceExecutionLib.Dependencies memory d, TechnicalGovernance.Proposal storage p) private {
        if (p.result == TechnicalGovernance.Result.Adopted || p.action == T.Action.ApproveDossierDependencies)
            d.snapshots.setAdoptedReview(p.order, false);
    }

    function _terminate(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id,
        TechnicalGovernance.Result result,
        bytes32 reason
    ) private {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        // No attendance history is protected for advisory or Development
        // decisions, even if their order closed before an objective expiry.
        if (result == TechnicalGovernance.Result.Invalidated && b.roots[p.root].attendanceClosed && !b._attendanceInvalid[id]
            && p.action != T.Action.Orientation && p.action != T.Action.Development) {
            result = TechnicalGovernance.Result.ExecutionUnavailable;
        }
        if (policy.reviews[p.root].result == 1) _releaseReview(d, p);
        p.end = deadline(b, d.snapshots, id);
        p.result = result;
        if (p.queued) _removeReady(b, id);
        p.queued = false;
        if (p.order != 0) b.finalizedOrder[p.order] = true;
        _advanceFinalized(b);
        if (policy.reviews[p.root].result == 1) policy.reviews[p.root].result = 4;
        if (b.activeTechnicalProposal[p.proposerSeat] == id) delete b.activeTechnicalProposal[p.proposerSeat];
        if (p.action == T.Action.RetirePool) {
            address vault = abi.decode(p.payload, (address));
            try IReviewClosure(address(d.registry))
                .releaseClosure(vault, keccak256(abi.encode(address(this), id, p.root))) {}
                catch {}
        }
        _settleAttendance(b, d, policy, id, 32);
        _maybeUntrack(b, id);
        if (result == TechnicalGovernance.Result.Expired) _emitResult(id, p);
        else if (result == TechnicalGovernance.Result.Cancelled) emit ProposalCancelled(id, reason);
        else emit ProposalInvalidated(id, reason);
    }

    function settleAttendance(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id,
        uint256 maximum
    ) external returns (bool) {
        if (maximum == 0 || maximum > 32) revert InvalidProposal();
        _advanceFinalized(b);
        bytes32 root = b._proposals[id].root;
        bool closed = b.roots[root].attendanceClosed;
        uint256 cursor = b.attendanceCursor[id];
        _settleAttendance(b, d, policy, id, maximum);
        _maybeUntrack(b, id);
        if (!closed && b.roots[root].attendanceClosed) {
            _reward(b, d, policy, 1, keccak256(abi.encode("attendance", root)));
        }
        return (!closed && b.roots[root].attendanceClosed) || b.attendanceCursor[id] != cursor;
    }

    function _advanceFinalized(State storage b) private {
        for (uint256 i; i < 32; ++i) {
            if (!b.finalizedOrder[b.finalizedTechnicalCount + 1]) break;
            ++b.finalizedTechnicalCount;
        }
    }

    function _settleAttendance(State storage b, GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy, uint256 id, uint256 maximum) private {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        TechnicalGovernance.Root storage r = b.roots[p.root];
        if (
            p.order == 0 || r.attendanceClosed || p.order != b.closedTechnicalCount + 1
                || p.result == TechnicalGovernance.Result.Pending || policy.reviews[p.root].result == 1
        ) return;
        // An adopted configuration decision creates no attendance debt until
        // its validated effect executes atomically. A later cancellation or
        // objective invalidation must not leave exclusions behind.
        uint8 status = b._attendanceInvalid[id] ? 2
            : d.snapshots.ballotAttendanceStatus(id, deadline(b, d.snapshots, b.orderProposal[p.order + 1]));
        if (status == 0) return;
        if (status == 2) b._attendanceInvalid[id] = true;
        GovernanceExecutionLib.closeAttendanceRecords(b, d.snapshots, id, maximum, status == 2);
    }

    function _maybeUntrack(State storage b, uint256 id) private {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (p.result == TechnicalGovernance.Result.Pending || p.result == TechnicalGovernance.Result.Adopted
            || (p.result == TechnicalGovernance.Result.Tie && b.roots[p.root].currentBallot == id)
            || (p.order != 0 && !b.roots[p.root].attendanceClosed)) return;
        _untrack(b, id);
    }

    function _untrack(State storage b, uint256 id) private {
        uint256 index = b.maintenanceIndex[id];
        if (index == 0) return;
        uint256 last = b.maintenanceProposals[b.maintenanceProposals.length - 1];
        if (last != id) {
            b.maintenanceProposals[index - 1] = last;
            b.maintenanceIndex[last] = index;
        }
        b.maintenanceProposals.pop();
        delete b.maintenanceIndex[id];
    }

    function _reward(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint8 category,
        bytes32 key
    ) private {
        _rewardTo(b, d, policy, category, key, msg.sender);
    }

    function _rewardTo(
        State storage /* b */,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage /* policy */,
        uint8 category,
        bytes32 key,
        address executor
    ) private {
        emit GovernanceWork(category, key, executor);
        if (address(d.bounty) != address(0)) {
            try d.bounty.payGovernanceBounty(category, key, executor) returns (uint256) {} catch {}
        }
    }
}

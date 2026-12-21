// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {TechnicalGovernance} from "./TechnicalGovernance.sol";
import {GovernanceExecutionLib} from "./GovernanceExecutionLib.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {GovernanceCapitalSnapshots} from "./GovernanceCapitalSnapshots.sol";

interface IProposalValidity {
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
    uint64 private constant EXECUTION_DELAY = 48 hours;
    uint64 private constant ATTENDANCE_EXECUTION_WINDOW = 47 days;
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
        mapping(uint256 => uint64) lastAuthorOpening;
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
            _recordPoolIntent(b, id, request.instanceId, keccak256(abi.encode(request)));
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
        _recordPoolIntent(b, id, request.instanceId, intent);
    }

    function _recordPoolIntent(State storage b, uint256 id, bytes32 instance, bytes32 intent) private {
        _checkCommittedIntent(b, instance, intent);
        b._proposals[id].founderFactoryIntent = intent;
        b._proposals[id].founderFactoryInstance = instance;
        emit FounderFactoryIntentBound(instance, intent, id);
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
            if (!founderFactory && b.lastAuthorOpening[seat] != 0
                && block.timestamp + POOL_DISCUSSION_MAX <= uint256(b.lastAuthorOpening[seat]) + AUTHOR_INTERVAL) {
                revert InvalidTiming();
            }
            if (!founderFactory) {
                b.supportOfSeat[id][seat] = true;
                b._proposals[id].supportCount = 1;
                emit ProposalSupported(id, seat, 1);
            }
            _queueTechnical(b, d, policy, id);
        } else if (seat != b._proposals[id].recusedSeat) _support(b, d, policy, id, seat);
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
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id,
        uint256 seat
    ) external {
        _support(b, d, policy, id, seat);
    }

    function withdrawProposal(
        State storage b,
        GovernanceExecutionLib.Dependencies memory /* d */,
        GovernanceExecutionLib.PolicyState storage /* policy */,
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
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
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
        if (p.supportCount == 2) _queueTechnical(b, d, policy, id);
        emit ProposalSupported(id, seat, p.supportCount);
    }

    function _queueTechnical(
        State storage b,
        GovernanceExecutionLib.Dependencies memory /* d */,
        GovernanceExecutionLib.PolicyState storage /* policy */,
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
        b._proposals[id].queued = false;
        if (b._proposals[id].result != TechnicalGovernance.Result.Pending) return 0;
        if (b._proposals[id].founderFactory && !_founderMandateValid(b, id)) {
            _terminate(b, d, policy, id, TechnicalGovernance.Result.Cancelled, keccak256("FOUNDER_PHASE_ENDED"));
            return 0;
        }
        if (_factoryAction(b._proposals[id].action)
            && !b._proposals[id].continuation) {
            TechnicalGovernance.Proposal storage pool = b._proposals[id];
            if (!b.poolReadyForSlot[id] && block.timestamp >= uint256(pool.createdAt) + POOL_DISCUSSION_MAX) {
                pool.result = TechnicalGovernance.Result.Cancelled;
                if (b.activeTechnicalProposal[pool.proposerSeat] == id) delete b.activeTechnicalProposal[pool.proposerSeat];
                _untrack(b, id);
                emit ProposalCancelled(id, keccak256("POOL_DISCUSSION_EXPIRED"));
                return 0;
            }
            if (block.timestamp < uint256(pool.createdAt) + POOL_DISCUSSION_MIN) {
                _queueTechnical(b, d, policy, id);
                return 0;
            }
        }
        uint256 author = b._proposals[id].proposerSeat;
        if (!b._proposals[id].founderFactory && author != 0 && b.lastAuthorOpening[author] != 0
            && block.timestamp < uint256(b.lastAuthorOpening[author]) + AUTHOR_INTERVAL) {
            // A cooling author must not block the rest of the public FIFO.
            // Moving this entry does not open a ballot or earn a bounty.
            _queueTechnical(b, d, policy, id);
            return 0;
        }
        if (!_open(b, d, policy, id)) {
            // An unavailable or stale dossier cannot hold the public FIFO.
            // Preserve it for a later retry or objective invalidation, without a bounty.
            _queueTechnical(b, d, policy, id);
            return 0;
        }
    }

    function _open(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id
    ) private returns (bool) {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (p.start != 0) revert InvalidTiming();
        if (p.founderFactory && !_founderMandateValid(b, id)) revert InvalidProposal();
        // A failed read is never proof that a proposal should be cancelled.
        // Bound its gas and reserve enough to move the head behind ready peers.
        if (gasleft() < VALIDITY_GAS + VALIDITY_GAS / 63 + 400_000) revert ValidationUnavailable();
        try IProposalValidity(address(this)).assertDecisionValidForOpening{gas: VALIDITY_GAS}(id) {}
        catch { return false; }
        if (p.proposerSeat != 0 && !p.founderFactory) {
            uint64 previous = b.lastAuthorOpening[p.proposerSeat];
            if (previous != 0 && block.timestamp < uint256(previous) + AUTHOR_INTERVAL) revert InvalidTiming();
        }
        _processElectorate(b, d, policy, id, 64);
        return b.proposalSnapshots[id] != 0 || p.result != TechnicalGovernance.Result.Pending;
    }

    function processElectorate(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id,
        uint256 maximum
    ) external {
        // Only _open may initialize preparation after the queue's opening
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
        (uint256 snapshotId, uint256 n, uint256 total, bool ready) = d.snapshots.prepareBallot(
            id, b.proposalSnapshots[id], maximum, p.action != T.Action.Orientation && !p.founderFactory,
            p.founderFactory, p.recusedSeat
        );
        b.proposalSnapshots[id] = snapshotId;
        if (!ready) return;
        // Once preparation has begun this dossier is outside the FIFO. An
        // unavailable second read must not roll back another proposal's turn.
        // Reserve enough gas for the final validity check and opening.
        if (gasleft() < VALIDITY_GAS + VALIDITY_GAS / 63 + 400_000) revert ValidationUnavailable();
        try IProposalValidity(address(this)).assertDecisionValidForOpening{gas: VALIDITY_GAS}(id) {}
        catch { return; }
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
                || (live.start != 0 && block.timestamp >= live.end)) { slot = i; break; }
        }
        if (slot == limit && !poolBallot) return;
        if (!d.snapshots.markOpened(snapshotId, slot == limit ? 0 : id, p.action == T.Action.AuthorizeInstance)) {
            delete b.poolReadyForSlot[id];
            return;
        }
        if (poolBallot && !p.continuation) b.poolReadyForSlot[id] = true;
        if (slot == limit) return;
        _cacheElectorate(b, id, n, total);
        if (p.proposerSeat != 0 && !p.founderFactory) b.lastAuthorOpening[p.proposerSeat] = uint64(block.timestamp);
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

    function _cacheElectorate(State storage b, uint256 id, uint256 n, uint256 /* total */) private {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        // Counting is public on ElectorateSnapshots too. Always initialize from
        // its completed result, but never rewrite an established ballot quorum.
        if (p.quorum == 0) {
            if (p.founderFactory) {
                p.electorate = 1;
                p.quorum = 1;
                return;
            }
            uint256 referenceN = n;
            p.electorate = referenceN;
            uint256 quorum = (referenceN * (uint8(p.action) >= uint8(T.Action.RecoverWallet) ? 60 : 40) + 99) / 100;
            p.quorum = quorum < 2 ? 2 : quorum;
        }
    }

    function castVote(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        uint256 id,
        uint8 choice,
        uint256 seat
    ) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (
            choice < 1 || choice > 3 || p.start == 0 || block.timestamp < p.start || block.timestamp >= p.end
                || p.result != TechnicalGovernance.Result.Pending || seat == p.recusedSeat
                || p.quorum == 0 || b.voteOfSeat[id][seat] != 0 || !d.snapshots.eligibleSeat(b.proposalSnapshots[id], seat)
                || (p.founderFactory && (seat != 1 || !_founderMandateValid(b, id)))
        ) revert NotEligible();
        b.voteOfSeat[id][seat] = choice;
        if (p.action != T.Action.Orientation && !p.founderFactory)
            d.snapshots.castCapitalVote(b.proposalSnapshots[id], seat, choice, false);
        // Orientation and Development do not change protocol configuration.
        // Even a funded project can pay its own sponsor, so neither action
        // creates exclusion debt or individual attendance records.
        if (p.action != T.Action.Orientation && p.action != T.Action.Development && !p.founderFactory) {
            if (p.order > b.closedTechnicalCount) {
                d.snapshots.recordParticipation(seat, d.membership.membershipEpoch(seat), p.order);
            }
        }
        if (choice == 1) ++p.yes;
        else if (choice == 2) ++p.no;
        else ++p.abstain;
        emit VoteCast(id, seat, msg.sender, choice);
    }

    function finalize(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
        uint256 id
    ) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (p.start == 0 || block.timestamp < p.end || p.result != TechnicalGovernance.Result.Pending) {
            revert InvalidTiming();
        }
        (bool complete, uint256 n, uint256 total,) = d.snapshots.status(b.proposalSnapshots[id]);
        if (!complete) revert InvalidTiming();
        _cacheElectorate(b, id, n, total);
        if (policy.reviews[p.root].result == 1) revert InvalidTiming();
        bool invalid = p.order != 0 && total < (p.founderFactory ? 1
            : (p.action == T.Action.Orientation ? MIN_MEMBERS : MIN_BINDING_MEMBERS));
        if (p.founderFactory && !_founderMandateValid(b, id)) invalid = true;
        _advanceFinalized(b);
        uint64 first = b.finalizedTechnicalCount + 1;
        if (!d.snapshots.canFinalizeOrder(first, p.order)) revert InvalidTiming();
        b._attendanceInvalid[id] = invalid || p.founderFactory;
        bool rewardable = GovernanceExecutionLib.finalizeResult(p, d, invalid, b.proposalSnapshots[id], id);
        if (p.order != 0) b.finalizedOrder[p.order] = true;
        _advanceFinalized(b);
        if (p.result != TechnicalGovernance.Result.Tie && b.activeTechnicalProposal[p.proposerSeat] == id) {
            b.activeTechnicalProposal[p.proposerSeat] = 0;
        }
        _settleAttendance(b, d, policy, id, 32);
        _maybeUntrack(b, id);
        emit BallotFinalized(id, p.result, p.eta, p.yes, p.no, p.abstain);
        if (p.order != 0 && !invalid && rewardable) _reward(b, d, policy, 1, keccak256(abi.encode("finalize", p.root)));
    }

    function restartTied(
        State storage b,
        GovernanceExecutionLib.Dependencies memory d,
        GovernanceExecutionLib.PolicyState storage policy,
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
        if (p.proposerSeat != 0) b.activeTechnicalProposal[p.proposerSeat] = next;
        b._proposals[next].continuation = true;
        b._proposals[next].supportCount = p.founderFactory ? 0 : (_factoryAction(p.action) ? 1 : 2);
        _queueTechnical(b, d, policy, next);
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
        // The waiver has the same effect whether execution or settlement is mined first.
        if (block.timestamp >= uint256(p.eta) + ATTENDANCE_EXECUTION_WINDOW) b._attendanceInvalid[id] = true;
        p.result = TechnicalGovernance.Result.Executed;
        bytes32 decision = keccak256(abi.encode(address(this), id, p.root));
        if (p.action == T.Action.SetPoolCapacity) {
            (uint256 chain, bytes32 pool, uint8 tier) = abi.decode(p.payload,(uint256,bytes32,uint8));
            if (chain == block.chainid) {
                address vault = address(uint160(uint256(pool)));
                GovernanceExecutionLib.applyCapacityChange(d.registry, vault, tier, p.order);
            }
        }
        GovernanceExecutionLib.executeAction(d, p.action, p.payload, decision, p.eta, b.rotationConsent);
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
        if (b._proposals[id].founderFactory) revert InvalidProposal();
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
        } else if (p.result == TechnicalGovernance.Result.Adopted && p.action != T.Action.SetPoolCapacity) {
            p.eta = uint64(block.timestamp) + EXECUTION_DELAY;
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
        if (p.action == T.Action.SetPoolCapacity && p.eta != 0 && block.timestamp >= T.capacityDeadline(p.eta)) {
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
        p.result = result;
        if (p.queued) _removeReady(b, id);
        p.queued = false;
        if (p.order != 0) b.finalizedOrder[p.order] = true;
        _advanceFinalized(b);
        if (policy.reviews[p.root].result == 1) policy.reviews[p.root].result = 4;
        if (b.activeTechnicalProposal[p.proposerSeat] == id) delete b.activeTechnicalProposal[p.proposerSeat];
        if (p.action == T.Action.RetirePool) {
            (address vault,,) = abi.decode(p.payload, (address, uint8, bytes32));
            try IReviewClosure(address(d.registry))
                .releaseClosure(vault, keccak256(abi.encode(address(this), id, p.root))) {}
                catch {}
        }
        _settleAttendance(b, d, policy, id, 32);
        _maybeUntrack(b, id);
        if (result == TechnicalGovernance.Result.Cancelled) emit ProposalCancelled(id, reason);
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
            : d.snapshots.ballotAttendanceStatus(id, b._proposals[b.orderProposal[p.order + 1]].end);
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

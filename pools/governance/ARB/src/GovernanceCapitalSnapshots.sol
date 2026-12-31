// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {ElectorateSnapshots} from "./ElectorateSnapshots.sol";
import {ExternalDependencyLib as D} from "./ExternalDependencyLib.sol";
import {PoolAuthorTerms} from "./PoolAuthorTerms.sol";
import {GovernanceMembership} from "./GovernanceMembership.sol";
import {IInstallationReceipt, ICapacityGovernance, ICapacityRegistry, ICapacityVault, ICapacityController, ICapacityProofGateway} from "./ElectorateSnapshots.sol";
import {IPoolCatalogue} from "./interfaces/IGovernanceIntegration.sol";
import {IReviewCatalogue, IIdentityDirectory} from "./PoolExternalAddressReview.sol";
import {TechnicalGovernance} from "./TechnicalGovernance.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";

interface IRetirementAttendance {
    function retirementAttendance(bytes32 decision, uint64 nextEnd) external view returns (uint8);
}

interface IReviewPoolChain {
    function remotePoolChain(bytes32 id) external view returns (uint256);
}

interface IHistoricalGovernanceCapital {
    function sensitiveQuorumBps() external view returns (uint16);
    function votingRevision() external view returns (uint64);
    function votingCapitalAt(address wallet, uint64 revision, uint64 timestamp)
        external view returns (uint256 weight, bool valid);
}

/// @notice Financial half of the double majority. Only the immutable electorate
/// contract writes weights/tallies; neither the founder nor a DB supplies them.
interface IReservationReview {
    function identityOf(T.InstanceRequest memory request) external view returns(bytes32);
    function dependencies(bytes32 modelId, bytes32 configurationHash) external view returns (D.Dependency[] memory, bool[] memory);
    function approvedDependencies(bytes32 key) external view returns (bool);
}
interface IMarketReservationGuard {
    function liveReservation(TechnicalGovernance governor, uint256 ballot, bytes32 instance) external view returns (bytes32);
}
interface IMarketAdmissions {
    function treasuryInstallationGuard() external view returns (IMarketReservationGuard);
}
interface IReservationCatalogue {
    function externalAddressReview() external view returns (IReservationReview);
    function admissionRegistry() external view returns (IMarketAdmissions);
}

contract GovernanceCapitalSnapshots {
    error InvalidDecision();
    error CapacityEvidenceUnavailable();
    function validateCapacity(bytes calldata payload, uint64 order) external view {
        if (payload.length != 96) revert InvalidDecision();
        (uint256 chain, bytes32 pool, uint8 tier) = abi.decode(payload, (uint256, bytes32, uint8));
        if (tier > 2 || pool == 0 || chain == 0) revert InvalidDecision();
        ICapacityRegistry registry = ICapacityRegistry(ICapacityGovernance(governance).registry());
        uint8 mask;
        uint64 lastOrder;
        if (chain == block.chainid) {
            address vault = address(uint160(uint256(pool)));
            if (uint256(pool) > type(uint160).max || !registry.isCanonicalActive(vault)) revert InvalidDecision();
            ICapacityController controller = ICapacityController(ICapacityVault(vault).pauseController());
            mask = controller.capacityChangeMask();
            lastOrder = controller.lastCapacityOrder();
        } else {
            if (registry.remotePoolChain(pool) != chain || !registry.isRemoteCanonicalActive(pool)) revert InvalidDecision();
            uint64 revision;
            (revision, lastOrder, mask) = ICapacityProofGateway(ICapacityGovernance(governance).chainGateway()).capacityJournal().remoteCapacity(pool);
            if (revision == 0) revert CapacityEvidenceUnavailable();
        }
        if (order != 0 && order <= lastOrder) revert InvalidDecision();
        uint8 bit = uint8(1 << tier);
        if (!T.validCapacityMask(mask)) revert CapacityEvidenceUnavailable();
        if (mask & bit == 0) revert InvalidDecision();
        if ((mask >> 3) & bit != 0) revert CapacityEvidenceUnavailable();
    }

    address public immutable electorate;
    address private immutable governance;
    struct BallotScope {
        T.Action action;
        uint256 chain;
        bytes32 target;
    }

    uint64 private constant ORDER_PAGE = 32;
    mapping(uint64 => uint64) private checkedBefore;

    /// @notice Reviewed effects keep their dependency checks. A prolonged
    /// consultation cannot hold up an independent binding result. Attendance
    /// always closes in opening order, even after out-of-order finalization.
    function canFinalizeOrder(uint64 first, uint64 order) external view returns (bool) {
        if (order == 0) return true;
        if (openAdoptedReviews != 0 && _earlierReviewedEffect(order)) return false;
        if (order <= first) return true;
        if (!_headHeld(first)) return _onlyExtendedConsultations(first, order);
        uint64 cursor = checkedBefore[order] > first ? checkedBefore[order] : first;
        if (order - cursor > ORDER_PAGE) return false;
        return _checkPredecessors(order, cursor, order) == order;
    }

    function _onlyExtendedConsultations(uint64 first, uint64 order) private view returns (bool) {
        if (order - first > ORDER_PAGE) return false;
        TechnicalGovernance ballots = TechnicalGovernance(governance);
        BallotScope memory current = _orderedScope(order);
        if (current.action == T.Action.Orientation) return false;
        for (uint64 i = first; i < order; ++i) {
            (uint256 id,, uint256 chain) = ballots.ballotOrderContext(i);
            TechnicalGovernance.Proposal memory p = ballots.proposal(id);
            if (p.result != TechnicalGovernance.Result.Pending) continue;
            if (p.action != T.Action.Orientation || p.start == 0 || p.end <= p.start + 7 days
                || _conflicts(current, _scope(p, chain))) return false;
        }
        return true;
    }

    /// @dev 0 waits, 1 counts attendance, 2 closes the order without charging anyone.
    function ballotAttendanceStatus(uint256 id, uint64 nextEnd) external view returns (uint8) {
        TechnicalGovernance ballots = TechnicalGovernance(governance);
        TechnicalGovernance.Proposal memory p = ballots.proposal(id);
        if (p.founderFactory || p.action == T.Action.Orientation || p.action == T.Action.Development
            || p.action == T.Action.CancelInstance) return 2;
        if (p.result == TechnicalGovernance.Result.Adopted && block.timestamp < ballots.decisionDeadline(id)) return 0;
        if (p.result != TechnicalGovernance.Result.Executed) return 2;
        if (p.action == T.Action.AuthorizeInstance) {
            return _installationAttendance(ballots.catalogue(), abi.decode(p.payload,(bytes32)), p.eta, nextEnd);
        }
        if (p.action == T.Action.SetPoolCapacity) return ballots.electorateSnapshots().capacityAttendance(p.payload, p.order, p.eta, nextEnd);
        if (p.action == T.Action.RetireRemotePool) {
            bytes32 decision = keccak256(abi.encode(governance, id, p.root));
            return IRetirementAttendance(ballots.chainGateway()).retirementAttendance(decision, nextEnd);
        }
        return 1;
    }

    /// @dev 0 waits for the installation receipt, 1 counts attendance, 2 waives it.
    function _installationAttendance(IPoolCatalogue catalogue, bytes32 instanceId, uint64 eta, uint64 nextEnd)
        private view returns (uint8)
    {
        // Maximum start, installation and collective protection windows. A later ballot
        // can always settle when its own voting period ends.
        uint256 deadline = uint256(eta) + T.MAX_INSTALLATION_WINDOW;
        if (nextEnd != 0 && nextEnd < deadline) deadline = nextEnd;
        uint64 receipt = IInstallationReceipt(address(catalogue)).installationFinalizedAt(instanceId);
        if (receipt != 0) return receipt < deadline ? 1 : 2;
        if (block.timestamp >= deadline) return 2;
        T.InstanceState state = catalogue.authorization(instanceId).state;
        if (state == T.InstanceState.Expired || state == T.InstanceState.Cancelled
            || state == T.InstanceState.Invalidated) return 2;
        return 0;
    }


    function _headHeld(uint64 first) private view returns (bool) {
        (, bool contested,) = TechnicalGovernance(governance).ballotOrderContext(first);
        return contested || (openAdoptedReviews != 0 && _earlierReviewedEffect(first));
    }

    /// @notice Permissionless continuation for long backlogs. No caller selects
    /// the starting cursor, supplies dependencies, receives a bounty or decides the result.
    function advanceReviewOrder(uint64 order) external returns (bool) {
        TechnicalGovernance ballots = TechnicalGovernance(governance);
        uint64 first = ballots.finalizedTechnicalCount() + 1;
        uint64 cursor = checkedBefore[order] > first ? checkedBefore[order] : first;
        if (order <= cursor || order - cursor <= ORDER_PAGE || !_headHeld(first)) return false;
        (uint256 id,,) = ballots.ballotOrderContext(order);
        TechnicalGovernance.Proposal memory p = ballots.proposal(id);
        if (p.order != order || p.start == 0 || block.timestamp < p.end
            || p.result != TechnicalGovernance.Result.Pending) return false;
        // A closed ballot cannot reopen at this order. A tied continuation has
        // a fresh order. Any later challenge on an adopted effect is checked live.
        uint64 next = _checkPredecessors(order, cursor, cursor + ORDER_PAGE);
        if (next == cursor) return false;
        checkedBefore[order] = next;
        return true;
    }

    function _checkPredecessors(uint64 order, uint64 cursor, uint64 end) private view returns (uint64) {
        BallotScope memory current = _orderedScope(order);
        TechnicalGovernance ballots = TechnicalGovernance(governance);
        for (; cursor < end; ++cursor) {
            (uint256 id,, uint256 chain) = ballots.ballotOrderContext(cursor);
            TechnicalGovernance.Proposal memory p = ballots.proposal(id);
            if (p.result == TechnicalGovernance.Result.Pending && _conflicts(current, _scope(p, chain))) break;
        }
        return cursor;
    }

    // A ballot's address list is frozen while the received validator and dossier
    // are valid. Resolving or invalidating a challenge never needs an oracle or model read.
    mapping(bytes32 => bytes32[]) private _pendingKeys;
    mapping(bytes32 => uint256) private _dependencyReviews;

    /// A bounded Safe activation witness. The membership contract evaluates each seat live.
    function hasEligibleSeats(uint256[100] calldata ids) external view returns (bool) {
        GovernanceMembership members = TechnicalGovernance(governance).membership();
        uint256 previous;
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            if (id <= previous) return false;
            (address wallet,,,,,,, bool active) = members.seats(id);
            if (!active || members.memberSeat(wallet) != id || !members.isEligibleMember(wallet)) return false;
            previous = id;
        }
        return true;
    }

    mapping(bytes32 => bool) public dependencyBallotConsent;
    event DependencyBallotConsent(address indexed signer, address indexed presenter, bytes32 indexed key, bool allowed);
    error DependencyConsentRequired(address signer);

    function dependencyConsentParties(bytes32 configurationHash) public view returns (address beneficiary, address holder, uint256 seat) {
        TechnicalGovernance ballots = TechnicalGovernance(governance);
        beneficiary = PoolAuthorTerms.read(IReviewCatalogue(address(ballots.catalogue())).configuration(configurationHash)).beneficiary;
        if (beneficiary == address(0)) return (beneficiary, address(0), 0);
        GovernanceMembership members = ballots.membership();
        seat = members.historicalSeat(beneficiary);
        if (seat == 0) seat = members.memberSeat(beneficiary); // includes the original founder
        if (seat == 0) revert UnauthorizedBallot();
        (holder,,,,,,,) = members.seats(seat);
    }

    function _consentKey(address signer, address presenter, bytes calldata payload, bytes32 dossierHash)
        private pure returns (bytes32)
    {
        return keccak256(abi.encode(signer, presenter, keccak256(payload), dossierHash));
    }

    /// A relayer can only present this exact ballot, once. The current seat holder also
    /// consents when the original fee beneficiary has since rotated its voting wallet.
    function setDependencyBallotConsent(address presenter, bytes calldata payload, bytes32 dossierHash, bool allowed) external {
        if (presenter == address(0) || dossierHash == 0 || payload.length != 128) revert UnauthorizedBallot();
        bytes32 key = _consentKey(msg.sender, presenter, payload, dossierHash);
        if (allowed) {
            (,bytes32 hash,,) = abi.decode(payload, (bytes32, bytes32, uint256, bytes32));
            (address beneficiary, address holder,) = dependencyConsentParties(hash);
            if (msg.sender != beneficiary && msg.sender != holder) revert UnauthorizedBallot();
        }
        dependencyBallotConsent[key] = allowed;
        emit DependencyBallotConsent(msg.sender, presenter, key, allowed);
    }

    function _consumeConsent(address signer, address presenter, bytes calldata payload, bytes32 dossierHash) private {
        if (signer == presenter) return;
        bytes32 key = _consentKey(signer, presenter, payload, dossierHash);
        if (!dependencyBallotConsent[key]) revert DependencyConsentRequired(signer);
        delete dependencyBallotConsent[key];
        emit DependencyBallotConsent(signer, presenter, key, false);
    }

    function bindDependencyBallot(bytes calldata payload, address presenter, bytes32 dossierHash) external returns (uint256 seat) {
        if (msg.sender != governance) revert UnauthorizedBallot();
        (bytes32 modelId, bytes32 hash,,bytes32 digest) = abi.decode(payload, (bytes32, bytes32, uint256, bytes32));
        TechnicalGovernance ballots = TechnicalGovernance(governance);
        address catalogue = address(ballots.catalogue());
        if (_pendingKeys[digest].length == 0) {
            (D.Dependency[] memory entries, bool[] memory approved) =
                IReservationCatalogue(catalogue).externalAddressReview().dependencies(modelId, hash);
            if (keccak256(abi.encode(entries)) != digest) revert UnauthorizedBallot();
            for (uint256 i; i < entries.length; ++i) if (!approved[i]) _pendingKeys[digest].push(entries[i].key);
            if (_pendingKeys[digest].length == 0) revert UnauthorizedBallot();
        }
        (address beneficiary, address holder, uint256 beneficiarySeat) = dependencyConsentParties(hash);
        if (beneficiary != address(0)) {
            _consumeConsent(beneficiary, presenter, payload, dossierHash);
            if (holder != beneficiary) _consumeConsent(holder, presenter, payload, dossierHash);
        }
        return beneficiarySeat;
    }

    error UnauthorizedBallot();

    function _scope(TechnicalGovernance.Proposal memory p, uint256 chain) private view returns (BallotScope memory s) {
        s.action = p.action;
        if (p.action == T.Action.SetPoolCapacity) {
            (s.chain, s.target,) = abi.decode(p.payload, (uint256, bytes32, uint8));
        } else if (p.action == T.Action.AuthorizeInstance) {
            T.InstanceRequest memory request = abi.decode(p.payload, (T.InstanceRequest));
            s.chain = request.chainId;
            s.target = request.instanceId;
        } else if (p.action == T.Action.ApproveDossierDependencies) {
            (,,,s.target) = abi.decode(p.payload, (bytes32,bytes32,uint256,bytes32));
        } else if (T.poolPrerequisite(p.action)) {
            s.chain = chain;
            s.target = p.founderFactoryInstance;
        } else {
            s.target = abi.decode(p.payload, (bytes32));
            if (p.action == T.Action.RetirePool) s.chain = block.chainid;
            if (p.action == T.Action.RetireRemotePool) {
                s.chain = IReviewPoolChain(address(TechnicalGovernance(governance).registry())).remotePoolChain(s.target);
            }
        }
    }

    function _conflicts(BallotScope memory a, BallotScope memory b) private pure returns (bool) {
        bytes32[3] memory reads = _reviewKeys(a, false);
        bytes32[3] memory writes = _reviewKeys(b, true);
        for (uint256 i; i < 3 && reads[i] != 0; ++i) {
            for (uint256 j; j < 3 && writes[j] != 0; ++j) {
                if (reads[i] == writes[j]) return true;
            }
        }
        return false;
    }

    function _reviewKeys(BallotScope memory s, bool recording) private pure returns (bytes32[3] memory keys) {
        bool closure = s.action == T.Action.RetirePool || s.action == T.Action.RetireRemotePool;
        if (closure || s.action == T.Action.SetPoolCapacity) {
            keys[0] = keccak256(abi.encode("pool", s.chain, s.target));
            if (closure) keys[1] = keccak256(abi.encode("floor", s.chain));
        } else if (s.action == T.Action.Orientation || s.action == T.Action.Development) {
            keys[0] = keccak256(abi.encode(s.action, s.target));
        } else {
            keys[0] = keccak256(abi.encode("instance", s.target));
            if (s.action == T.Action.AuthorizeInstance || T.poolPrerequisite(s.action)) {
                // Two exact authorizations on the same chain are independent. A
                // network prerequisite may affect either one (in either order).
                bytes32 all = keccak256(abi.encode("factory", s.chain));
                bytes32 prerequisites = keccak256(abi.encode("prerequisite", s.chain));
                if (T.poolPrerequisite(s.action)) {
                    keys[1] = all;
                    if (recording) keys[2] = prerequisites;
                } else keys[1] = recording ? all : prerequisites;
            }
        }
    }

    error RelatedBallotUnderReview();
    uint256 public openAdoptedReviews;
    // Eight bitmap levels index the bytes of a uint64 order. The cost of checking
    // one resource is bounded independently of the number or age of other reviews.
    mapping(bytes32 => mapping(uint64 => uint256))[8] private reviewedOrders;

    function setAdoptedReview(uint64 order, bool active) external onlyElectorate {
        BallotScope memory scope = _orderedScope(order);
        if (active) ++openAdoptedReviews;
        else --openAdoptedReviews;
        if (scope.action == T.Action.ApproveDossierDependencies) {
            bytes32[] storage pending = _pendingKeys[scope.target];
            for (uint256 i; i < pending.length; ++i) {
                if (active) ++_dependencyReviews[pending[i]];
                else --_dependencyReviews[pending[i]];
            }
            return;
        }
        bytes32[3] memory keys = _reviewKeys(scope, true);
        for (uint256 i; i < 3 && keys[i] != 0; ++i) {
            uint64 node = order;
            for (uint256 level; level < 8; ++level) {
                uint256 bit = uint256(1) << uint8(node);
                node >>= 8;
                uint256 old = reviewedOrders[level][keys[i]][node];
                uint256 updated = active ? old | bit : old & ~bit;
                reviewedOrders[level][keys[i]][node] = updated;
                if ((old == 0) == (updated == 0)) break;
            }
        }
    }

    function _orderedScope(uint64 order) private view returns (BallotScope memory) {
        TechnicalGovernance ballots = TechnicalGovernance(governance);
        (uint256 id,, uint256 chain) = ballots.ballotOrderContext(order);
        return _scope(ballots.proposal(id), chain);
    }

    function assertNoEarlierReviewedEffect(uint64 order) external view {
        if (order != 0 && openAdoptedReviews != 0 && _earlierReviewedEffect(order)) revert RelatedBallotUnderReview();
    }

    function _earlierReviewedEffect(uint64 order) private view returns (bool) {
        BallotScope memory scope = _orderedScope(order);
        if (scope.action == T.Action.ApproveDossierDependencies) {
            bytes32[] storage pending = _pendingKeys[scope.target];
            for (uint256 i; i < pending.length; ++i) {
                bytes32 key = pending[i];
                if (_dependencyReviews[key] != 0 && !IReservationCatalogue(address(TechnicalGovernance(governance).catalogue()))
                    .externalAddressReview().approvedDependencies(key)) return true;
            }
            return false;
        }
        bytes32[3] memory keys = _reviewKeys(scope, false);
        for (uint256 i; i < 3 && keys[i] != 0; ++i) {
            if (reviewedOrders[7][keys[i]][0] == 0) continue;
            uint64 node = order;
            for (uint256 level; level < 8 && node != 0; ++level) {
                uint256 lower = (uint256(1) << uint8(node)) - 1;
                node >>= 8;
                if ((reviewedOrders[level][keys[i]][node] & lower) != 0) return true;
            }
        }
        return false;
    }


    IHistoricalGovernanceCapital public immutable journal;
    uint256 private constant MAX_MEMBER_WEIGHT_USD_E8 = 5_000e8;
    struct Snapshot {
        uint64 revision;
        uint64 timestamp;
        uint256 total;
        uint256 yes;
        uint256 no;
        uint256 abstain;
        uint256 reviewYes;
        uint256 reviewNo;
        bool valid;
        bool complete;
    }
    mapping(uint256 => Snapshot) private _snapshots;
    mapping(uint256 => uint16) private _sensitiveBps;
    mapping(uint256 => mapping(uint256 => uint256)) public weight;
    mapping(uint256 => mapping(uint256 => bool)) private _recorded;
    mapping(uint256 => mapping(uint256 => bool)) private _voted;
    mapping(uint256 => mapping(uint256 => bool)) private _reviewVoted;
    modifier onlyElectorate() { require(msg.sender == electorate); _; }
    constructor(address journal_, address governor_) { governance = governor_; electorate = msg.sender; journal = IHistoricalGovernanceCapital(journal_); }
    function create(uint256 id, uint64 timestamp) external onlyElectorate {
        Snapshot storage s = _snapshots[id];
        // Freeze before the first page, including for any later challenge.
        _sensitiveBps[id] = journal.sensitiveQuorumBps();
        s.revision = journal.votingRevision();
        s.timestamp = timestamp;
        s.valid = true;
    }
    function record(uint256 id, uint256 seat, address wallet) external onlyElectorate {
        Snapshot storage s = _snapshots[id];
        require(!s.complete && !_recorded[id][seat]);
        _recorded[id][seat] = true;
        if (seat == 1) return; // The permanent founder seat has no financial vote.
        (uint256 amount, bool valid) = journal.votingCapitalAt(wallet, s.revision, s.timestamp);
        if (!valid) s.valid = false;
        // Cap the aggregate across pools and chains once per seat. The journal
        // retains the actual position for eligibility and capital maturation.
        if (amount > MAX_MEMBER_WEIGHT_USD_E8) amount = MAX_MEMBER_WEIGHT_USD_E8;
        weight[id][seat] = amount;
        s.total += amount;
    }
    function finish(uint256 id) external onlyElectorate { _snapshots[id].complete = true; }
    function castVote(uint256 id, uint256 seat, uint8 choice, bool review) external onlyElectorate {
        Snapshot storage s = _snapshots[id];
        require(s.complete && s.valid && choice >= 1 && choice <= 3 && _recorded[id][seat]);
        uint256 amount = weight[id][seat];
        if (review) {
            require(!_reviewVoted[id][seat] && choice != 3);
            _reviewVoted[id][seat] = true;
            if (choice == 1) s.reviewYes += amount; else s.reviewNo += amount;
        } else {
            require(!_voted[id][seat]);
            _voted[id][seat] = true;
            if (choice == 1) s.yes += amount;
            else if (choice == 2) s.no += amount;
            else s.abstain += amount;
        }
    }
    function ready(uint256 id) external view returns (bool) {
        Snapshot storage s = _snapshots[id]; return s.complete && s.valid && s.total != 0;
    }
    function hasQuorum(uint256 id, bool sensitive) external view returns (bool) {
        Snapshot storage s = _snapshots[id]; uint256 q = quorum(id, sensitive);
        return s.complete && s.valid && q != 0 && s.yes + s.no >= q;
    }

    /// Called only after recording a non-abstention on a sensitive ballot.
    /// Removing that one vote must leave at least one of the two targets unmet.
    function firstFullQuorum(uint256 id, uint256 seat, uint256 expressed, uint256 required)
        external view returns (bool)
    {
        Snapshot storage s = _snapshots[id];
        uint256 q = quorum(id, true);
        uint256 represented = s.yes + s.no;
        return s.complete && s.valid && q != 0 && expressed >= required && represented >= q
            && (expressed == required || represented - weight[id][seat] < q);
    }
    function snapshot(uint256 id) external view returns (Snapshot memory) { return _snapshots[id]; }
    function quorum(uint256 id, bool sensitive) public view returns (uint256) {
        uint256 n = _snapshots[id].total;
        uint256 bps = sensitive ? _sensitiveBps[id] : 2500;
        // The remainder is below 10,000 and the rate fits in uint16.
        uint256 fraction;
        unchecked { fraction = (n % 10_000 * bps + 9999) / 10_000; }
        return n / 10_000 * bps + fraction;
    }

    mapping(uint256 => mapping(uint64 => uint256)) public firstObligationByEpoch;
    mapping(uint256 => mapping(uint64 => mapping(uint64 => bool))) private _participated;
    mapping(uint256 => mapping(uint64 => uint64[])) private _missedOrders;
    // Same seat and attendance group across wallet changes and short readmissions.
    // The clock starts only when the last attendance page makes the count effective.
    uint64 private constant ABSENCE_INTERVAL = 30 days;
    // Admissions inside the thirty-day carry window share an ordered list. Carried already
    // includes its closed prefix at admission. Later closures add only the remaining suffix.
    struct AttendanceDebt {
        uint64 group;
        uint64 baseline;
        uint128 carried;
    }
    mapping(uint256 => mapping(uint64 => AttendanceDebt)) private _debtAtAdmission;
    mapping(uint64 => uint64) public technicalClosedAt;

    function startObligations(uint256 seat, uint64 epoch, uint256 first) external onlyElectorate {
        require(firstObligationByEpoch[seat][epoch] == 0);
        firstObligationByEpoch[seat][epoch] = first;
        GovernanceMembership members = ElectorateSnapshots(electorate).membership();
        uint64 group = members.attendanceGroup(seat, epoch);
        uint64 baseline;
        if (group != epoch) {
            baseline = uint64(_countLE(
                _missedOrders[seat][group], TechnicalGovernance(governance).closedTechnicalCount()
            ));
        }
        _debtAtAdmission[seat][epoch] = AttendanceDebt(group, baseline, uint128(members.absenceCarry(seat, epoch)));
    }

    function recordParticipation(uint256 seat, uint64 epoch, uint64 order) external onlyElectorate {
        if (seat <= 1 || firstObligationByEpoch[seat][epoch] == 0 || order < firstObligationByEpoch[seat][epoch]) {
            return;
        }
        _participated[seat][epoch][order] = true;
    }

    function closeOrder(uint64 order) external onlyElectorate {
        require(technicalClosedAt[order] == 0);
        technicalClosedAt[order] = uint64(block.timestamp);
    }

    /// @dev Charge only the seat and mandate entitled to vote at this snapshot.
    /// Closed orders are processed strictly in sequence by the Governor.
    function recordMisses(
        uint256 snapshotId, uint64 order, uint64 ballotEnd, uint256 cursor,
        uint256 maximum, uint256 seats
    ) external onlyElectorate returns (uint256 end, bool complete) {
        ElectorateSnapshots snapshots = ElectorateSnapshots(electorate);
        GovernanceMembership membership = snapshots.membership();
        require(maximum > 0 && maximum <= 32 && cursor <= seats && technicalClosedAt[order] == 0);
        require(ballotEnd != 0 && ballotEnd <= block.timestamp);
        uint64 lastVotingSecond = ballotEnd - 1;
        uint64 closingRevision = membership.revisionAtTime(lastVotingSecond);
        // Only orders already closed during voting could have disqualified a voter.
        uint64 lo;
        uint64 hi = order - 1;
        while (lo < hi) {
            uint64 mid = lo + (hi - lo + 1) / 2;
            if (technicalClosedAt[mid] <= lastVotingSecond) lo = mid;
            else hi = mid - 1;
        }
        end = cursor + maximum * 4;
        if (end > seats) end = seats;
        uint256 charged;
        for (uint256 seat = cursor + 1; seat <= end; ++seat) {
            uint64 epoch = snapshots.eligibleEpoch(snapshotId, seat);
            uint256 first = firstObligationByEpoch[seat][epoch];
            if (epoch == 0 || first == 0 || first > order) continue;
            if (!_participated[seat][epoch][order]) {
                uint64 group = membership.attendanceGroupAtClose(seat, epoch, closingRevision, lastVotingSecond, lo);
                if (group == 0) continue;
                uint64[] storage orders = _missedOrders[seat][group];
                if (orders.length != 0) {
                    // Attendance is settled in order. Never charge an old ballot
                    // merely because its execution or processing was delayed.
                    uint64 last = technicalClosedAt[orders[orders.length - 1]];
                    if (last == 0 || ballotEnd < last + ABSENCE_INTERVAL) continue;
                }
                orders.push(order);
                if (++charged == maximum) return (seat, seat == seats);
            }
        }
        return (end, end == seats);
    }

    /// @notice Effective count and earliest qualifying ballot deadline for a seat mandate.
    /// A partially processed order must not change either the warning or its dates.
    function attendanceStatus(uint256 seat, uint64 epoch)
        external view returns (uint256 missed, uint64 lastCountedAt, uint64 nextEligibleClose)
    {
        uint64[] storage orders = _missedOrders[seat][_debtAtAdmission[seat][epoch].group];
        uint256 count;
        (missed, count) = _attendance(seat, epoch, TechnicalGovernance(governance).closedTechnicalCount());
        if (count != 0) lastCountedAt = technicalClosedAt[orders[count - 1]];
        if (lastCountedAt != 0 && missed < 5) nextEligibleClose = lastCountedAt + ABSENCE_INTERVAL;
    }

    function missedVotes(uint256 seat, uint64 epoch, uint64 closedOrder) public view returns (uint256) {
        (uint256 missed,) = _attendance(seat, epoch, closedOrder);
        return missed;
    }

    function _attendance(uint256 seat, uint64 epoch, uint64 closedOrder) private view returns (uint256, uint256) {
        if (seat <= 1 || epoch == 0) return (0, 0);
        uint256 nextFirst = firstObligationByEpoch[seat][epoch + 1];
        if (nextFirst != 0 && closedOrder >= nextFirst) closedOrder = uint64(nextFirst - 1);
        AttendanceDebt memory debt = _debtAtAdmission[seat][epoch];
        uint256 count = _countLE(_missedOrders[seat][debt.group], closedOrder);
        return (debt.carried + (count > debt.baseline ? count - debt.baseline : 0), count);
    }

    function fifthMissedAt(uint256 seat, uint64 epoch, uint64 closedOrder) external view returns (uint64) {
        if (missedVotes(seat, epoch, closedOrder) < 5) return 0;
        // An earlier mandate in this debt group may have a late-settled fifth absence.
        uint256 lo = 1;
        uint256 hi = closedOrder;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (missedVotes(seat, epoch, uint64(mid)) >= 5) hi = mid;
            else lo = mid + 1;
        }
        return technicalClosedAt[uint64(lo)];
    }

    function _countLE(uint64[] storage orders, uint64 cutoff) private view returns (uint256 lo) {
        uint256 hi = orders.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (orders[mid] <= cutoff) lo = mid + 1;
            else hi = mid;
        }
    }
    struct Reservation { uint256 ballot; bytes32 instance; }
    mapping(bytes32 identity => Reservation) private reservations;

    function reservedInstance(bytes32 key) public view returns (bytes32) {
        TechnicalGovernance governor = TechnicalGovernance(governance);
        Reservation memory previous = reservations[key];
        if (previous.ballot == 0) return 0;
        return IReservationCatalogue(address(governor.catalogue())).admissionRegistry()
            .treasuryInstallationGuard().liveReservation(governor, previous.ballot, previous.instance);
    }

    /// Each governor owns its namespace. Only its electorate may reserve at opening.
    function reservePoolBallot(uint256 ballot) external returns (bool) {
        require(msg.sender == electorate);
        TechnicalGovernance governor = TechnicalGovernance(governance);
        TechnicalGovernance.Proposal memory proposal = governor.proposal(ballot);
        T.InstanceRequest memory r = abi.decode(proposal.payload, (T.InstanceRequest));
        bytes32 key = IReservationCatalogue(address(governor.catalogue())).externalAddressReview().identityOf(r);
        if (r.chainId == block.chainid &&
            IIdentityDirectory(address(governor.registry())).poolForIdentity(key) != address(0)) return false;
        Reservation storage current = reservations[key];
        if (current.ballot != ballot && reservedInstance(key) != 0) {
            if (!proposal.continuation || current.instance != r.instanceId) return false;
            TechnicalGovernance.Proposal memory previous = governor.proposal(current.ballot);
            if (previous.result != TechnicalGovernance.Result.Tie || previous.proposerSeat != proposal.proposerSeat
                || keccak256(previous.payload) != keccak256(proposal.payload)) return false;
        }
        current.ballot = ballot;
        current.instance = r.instanceId;
        return true;
    }

}

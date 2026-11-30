// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceCapitalSnapshotBuilder, ICapitalSnapshotBuilderSource} from "./GovernanceCapitalSnapshotBuilder.sol";
import {GovernanceTimeHistory} from "./multichain/GovernanceTimeHistory.sol";
import {GovernanceMembership} from "./GovernanceMembership.sol";
import {GovernanceCapitalSnapshots} from "./GovernanceCapitalSnapshots.sol";

import {IPoolCatalogue} from "./interfaces/IGovernanceIntegration.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";

interface IReservationGuard { function reserveBallot(address governor, uint256 id) external returns(bool); }
interface IReservationAdmissions { function treasuryInstallationGuard() external view returns(IReservationGuard); }
interface IReservationCatalogue { function admissionRegistry() external view returns(IReservationAdmissions); }
interface ICapacityGovernance {
    function catalogue() external view returns(IReservationCatalogue);
    function registry() external view returns (address);
    function chainGateway() external view returns (address);
}
interface ICapacityRegistry {
    function isCanonicalActive(address vault) external view returns (bool);
    function remotePoolChain(bytes32 pool) external view returns (uint256);
    function isRemoteCanonicalActive(bytes32 pool) external view returns (bool);
}
interface ICapacityProofGateway {
    function capacityJournal() external view returns (ICapacityJournal);
}
interface ICapacityJournal {
    function remoteCapacity(bytes32 pool) external view returns (uint64 revision, uint64 lastOrder, uint8 changeMask);
    function capacityConfirmedAt(bytes32 receipt) external view returns (uint64);
}
interface ICapacityVault {
    function pauseController() external view returns (address);
}
interface ICapacityController {
    function capacityChangeMask() external view returns (uint8);
    function lastCapacityOrder() external view returns (uint64);
}

interface IInstallationReceipt {
    function installationFinalizedAt(bytes32 instanceId) external view returns (uint64);
}

interface IClosedGovernanceSnapshot {
    function closedTechnicalCount() external view returns (uint64);
}
interface IFinancialSnapshotBoundary {
    function snapshotTime()external view returns(uint64);
    function snapshotValid(uint64)external view returns(bool);
    function observationTimestamp(address wallet) external view returns (uint64);
}
interface IRemoteFinancialBoundary {
    function chainCount()external view returns(uint256);
    function chainRevision()external view returns(uint64);
    function epochFreshUntil(uint64)external view returns(uint64);
}

/// @notice Exact immutable-time electorate counts in public bounded pages. No
/// off-chain count, DB, supplied N or all-member loop in a state-changing call.
contract ElectorateSnapshots {
    error InvalidDecision();
    error CapacityEvidenceUnavailable();

    function canFinalizeOrder(uint64 first, uint64 order) external view returns (bool) {
        return capitalSnapshots.canFinalizeOrder(first, order);
    }

    function setAdoptedReview(uint64 order, bool active) external onlyGovernance {
        capitalSnapshots.setAdoptedReview(order, active);
    }

    function assertNoEarlierReviewedEffect(uint64 order) external view {
        capitalSnapshots.assertNoEarlierReviewedEffect(order);
    }

    function openAdoptedReviews() external view returns (uint256) {
        return capitalSnapshots.openAdoptedReviews();
    }

    function ballotAttendanceStatus(uint256 id, uint64 nextEnd) external view returns (uint8) {
        return capitalSnapshots.ballotAttendanceStatus(id, nextEnd);
    }

    function _capacityJournal() private view returns (ICapacityJournal) {
        return ICapacityProofGateway(ICapacityGovernance(governance).chainGateway()).capacityJournal();
    }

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
            (revision, lastOrder, mask) = _capacityJournal().remoteCapacity(pool);
            if (revision == 0) revert CapacityEvidenceUnavailable();
        }
        if (order != 0 && order <= lastOrder) revert InvalidDecision();
        uint8 bit = uint8(1 << tier);
        if (!T.validCapacityMask(mask)) revert CapacityEvidenceUnavailable();
        if (mask & bit == 0) revert InvalidDecision();
        if ((mask >> 3) & bit != 0) revert CapacityEvidenceUnavailable();
    }

    function capacityAttendance(bytes memory payload, uint64 order, uint64 eta, uint64 nextEnd)
        public view returns (uint8) {
        (uint256 chain, bytes32 pool, uint8 tier) = abi.decode(payload, (uint256, bytes32, uint8));
        if (chain == block.chainid) return 1; // Local application and its effective-change check were atomic.
        uint256 deadline = T.capacityDeadline(eta);
        if (nextEnd != 0 && nextEnd < deadline) deadline = nextEnd;
        uint64 confirmed = _capacityJournal().capacityConfirmedAt(T.capacityReceiptId(chain, pool, order, tier, eta));
        if (confirmed != 0) return confirmed < deadline ? 1 : 2;
        return block.timestamp >= deadline ? 2 : 0;
    }

    bytes32 public constant BUILDER_CODEHASH = 0x671f0bd740ba6fa15c7bbc95ac06e2e9d8509d590b9930b6a4426415fc1c9e4c;
    uint256 public constant MAX_PAGE = 32;
    uint256 private constant BINDING_FLOOR = 100;
    uint256 private constant PREPARATION_WINDOW = 30 minutes;
    address public immutable governance;
    GovernanceMembership public immutable membership;
    GovernanceTimeHistory private immutable mandateHistory;
    GovernanceCapitalSnapshots public immutable capitalSnapshots;
    bool public immutable hasFinancialBoundary;
    uint256 public snapshotCount;

    struct OpenedBallot {
        uint256 proposalId;
        uint64 openedAt;
    }
    OpenedBallot[] public openedBallots;

    function openedBallotCount() external view returns (uint256) {
        return openedBallots.length;
    }
    mapping(uint256 => mapping(uint256 => uint64)) public eligibleEpoch;
    modifier onlyGovernance() {
        require(msg.sender == governance);
        _;
    }

    struct Snapshot {
        uint64 blockNumber;
        uint64 timestamp;
        uint64 membershipRevision;
        uint64 closedOrder;
        uint256 seats;
        uint256 cursor;
        uint256 eligible;
        uint256 totalEligible;
        uint256 recusedSeat;
        bool complete;
    }
    mapping(uint256 => Snapshot) private _snapshots;
    mapping(uint256 => bool) public opened;
    mapping(uint256=>uint64) public preparedAt;
    mapping(uint256=>bool)public financialRequired;
    mapping(uint256=>bool) public founderOnly;
    mapping(uint256=>bool)public finalityBound;
    mapping(uint256=>uint64)public preparedChainRevision;
    struct OpeningFloor {
        uint64 revision;
        uint16 guaranteed;
        bool restart;
        address[] recheck;
    }
    mapping(uint256 => OpeningFloor) private _openingFloors;
    event SnapshotStarted(
        uint256 indexed snapshot, uint64 blockNumber, uint64 timestamp, uint64 membershipRevision, uint256 seats
    );
    event SnapshotAdvanced(uint256 indexed snapshot, uint256 cursor, uint256 eligible, bool complete);

    constructor(GovernanceMembership membership_) {
        governance = msg.sender;
        membership = membership_;
        mandateHistory = membership_.timeHistory();
        GovernanceCapitalSnapshotBuilder builder =
            ICapitalSnapshotBuilderSource(address(membership_.exposure())).capitalSnapshotBuilder();
        // Paris, solc 0.8.38. A regression compares this pin with the compiled builder.
        require(address(builder).codehash == BUILDER_CODEHASH);
        bytes memory initCode = builder.initCode(address(membership_.exposure()), msg.sender);
        address recorder;
        assembly ("memory-safe") {
            recorder := create(0, add(initCode, 32), mload(initCode))
        }
        require(recorder.code.length != 0);
        capitalSnapshots = GovernanceCapitalSnapshots(recorder);
        (bool ok,bytes memory raw)=address(membership_.exposure()).staticcall(abi.encodeWithSignature("snapshotTime()"));
        hasFinancialBoundary=ok&&raw.length==32;
    }

    function create(uint256 recusedSeat, uint256 proposalId) external returns (uint256 id) {
        require(msg.sender == governance);
        return _create(recusedSeat, proposalId, true, false);
    }
    function _create(uint256 recusedSeat, uint256 proposalId,bool binding,bool founderBallot) private returns (uint256 id) {
        id = ++snapshotCount;
        // Ordered by actual opening time, not creation id or a late opener's
        // fixed admission-session start. Public readers can binary-search the
        // last seven days without trusting an off-chain active-ballot index.
        proposalId; // Indexed only when both electorate preparations finish.
        uint64 financialTime=uint64(block.timestamp);
        if(binding&&hasFinancialBoundary)financialTime=IFinancialSnapshotBoundary(address(membership.exposure())).snapshotTime();
        require(financialTime!=0&&financialTime<=block.timestamp);
        preparedAt[id]=uint64(block.timestamp);
        financialRequired[id]=binding;
        founderOnly[id]=founderBallot;
        if(binding&&hasFinancialBoundary){
            (bool ok,bytes memory raw)=address(membership.exposure()).staticcall(abi.encodeWithSignature("multichainHub()"));
            if(ok&&raw.length==32){address hub=abi.decode(raw,(address));
                if(hub!=address(0)){
                    finalityBound[id]=IRemoteFinancialBoundary(hub).chainCount()!=0;
                    preparedChainRevision[id]=IRemoteFinancialBoundary(hub).chainRevision();
                }
            }
        }
        _snapshots[id] = Snapshot(
            uint64(block.number),
            financialTime,
            membership.revisionAtTime(financialTime),
            IClosedGovernanceSnapshot(governance).closedTechnicalCount(),
            membership.seatCount(),
            0,
            0,
            0,
            recusedSeat,
            false
        );
        Snapshot storage s = _snapshots[id];
        if (binding) capitalSnapshots.create(id, s.timestamp);
        emit SnapshotStarted(id, s.blockNumber, s.timestamp, s.membershipRevision, s.seats);
    }

    function process(uint256 id, uint256 maximum)
        external
        returns (bool complete, uint256 eligible, uint256 totalEligible)
    {
        return _process(id, maximum);
    }
    error InvalidState();

    function processProtectionPage(uint256 id, uint256 maximum) external returns (bool progressed) {
        if (!financialValid(id)) revert InvalidState();
        progressed = !_snapshots[id].complete;
        _process(id, maximum);
    }
    function _process(uint256 id, uint256 maximum) private returns (bool complete, uint256 eligible, uint256 totalEligible) {
        require(maximum > 0 && maximum <= 64);
        if (maximum > MAX_PAGE) maximum = MAX_PAGE;
        Snapshot storage s = _snapshots[id];
        require(s.seats != 0);
        if (s.complete) return (true, s.eligible, s.totalEligible);
        uint256 end = s.cursor + maximum;
        if (end > s.seats) end = s.seats;
        for (uint256 seat = s.cursor + 1; seat <= end; ++seat) {
            if (founderOnly[id] && seat != 1) continue;
            (address wallet, uint64 epoch) = mandateHistory.eligibleBinding(seat, s.membershipRevision, s.timestamp, s.closedOrder);
            if (wallet != address(0)) {
                if (_openingFloors[id].revision != 0 && !_recordOpeningSeat(id, seat, wallet, epoch)) continue;
                ++s.totalEligible;
                if (seat != s.recusedSeat) {
                    ++s.eligible;
                    if (financialRequired[id]) {
                        capitalSnapshots.record(id, seat, wallet);
                        if (seat > 1) eligibleEpoch[id][seat] = epoch;
                    }
                }
            }
        }
        s.cursor = end;
        s.complete = end == s.seats;
        if (s.complete && financialRequired[id]) capitalSnapshots.finish(id);
        emit SnapshotAdvanced(id, end, s.eligible, s.complete);
        return (s.complete, s.eligible, s.totalEligible);
    }

    // A lagging financial boundary supplies weights, but cannot reinstate a departed mandate.
    // Most seats have enough tolerance to cover the entire preparation even if they withdraw now.
    function _recordOpeningSeat(uint256 id, uint256 seat, address wallet, uint64 epoch) private returns (bool) {
        OpeningFloor storage floor = _openingFloors[id];
        if (seat == 1) {
            ++floor.guaranteed;
            return true;
        }
        if (_snapshots[id].membershipRevision != floor.revision
            && (membership.memberSeat(wallet) != seat || membership.membershipEpoch(seat) != epoch
                || !membership.isEligibleMember(wallet))) return false;
        uint256 end = uint256(preparedAt[id]) + PREPARATION_WINDOW;
        uint256 until;
        if (!finalityBound[id]) {
            // The native counter can grow by at most one second per second since the last observation.
            GovernanceMembership.Qualification memory q = membership.account(wallet);
            until = uint256(q.checkedAt) + 7 days - q.used;
        }
        if (until <= end) {
            uint64 used = membership.toleranceUsed(wallet);
            if (used >= 7 days) return false;
            uint256 horizon = block.timestamp;
            if (finalityBound[id]) {
                // A stored observation also covers wallets that change delegation between pages.
                horizon = membership.openingHorizon(wallet);
            }
            until = horizon == 0 ? 0 : horizon + 7 days - used;
        }
        if (floor.guaranteed < BINDING_FLOOR) {
            if (until > end) ++floor.guaranteed;
            else if (floor.recheck.length < BINDING_FLOOR) floor.recheck.push(wallet);
        }
        return true;
    }

    function _openingCurrent(uint256 id) private view returns (bool) {
        OpeningFloor storage floor = _openingFloors[id];
        return floor.revision == 0 || (floor.revision == membership.revision()
            && _snapshots[id].closedOrder == IClosedGovernanceSnapshot(governance).closedTechnicalCount());
    }

    function _hasOpeningFloor(uint256 id, uint256 minimum) private view returns (bool) {
        OpeningFloor storage floor = _openingFloors[id];
        uint256 count = floor.guaranteed;
        for (uint256 i; count < minimum && i < floor.recheck.length; ++i) {
            // markOpened has just verified the unchanged mandates and closed attendance order.
            // Only elapsed financial tolerance can remove one of these prequalified seats.
            if (membership.toleranceUsed(floor.recheck[i]) < 7 days) ++count;
        }
        return count >= minimum;
    }

    /// @notice Use the same current-mandate and financial checks as ballot opening,
    /// with the statutory minimum of three seats for the one-time installation.
    function bootstrapElectorateTotal(uint256 id) external view returns (uint256) {
        Snapshot storage s = _snapshots[id];
        if (!s.complete || _openingFloors[id].revision == 0 || !_openingCurrent(id)
            || block.timestamp > uint256(preparedAt[id]) + PREPARATION_WINDOW
            || s.membershipRevision != membership.revisionAtTime(s.timestamp)
            || (finalityBound[id] && !_financialSnapshotFresh(s.timestamp))
            || !financialValid(id) || !_hasOpeningFloor(id, 3)) return 0;
        return s.totalEligible;
    }

    function eligibleSeat(uint256 id, uint256 seat) external view returns (bool) {
        Snapshot storage s = _snapshots[id];
        if (s.seats == 0 || seat == 0 || seat > s.seats || seat == s.recusedSeat
            || (founderOnly[id] && seat != 1)) return false;
        if (seat > 1 && financialRequired[id]) {
            if (seat <= s.cursor) {
                uint64 epoch = eligibleEpoch[id][seat];
                return epoch != 0 && epoch == membership.membershipEpoch(seat);
            }
            // A protection request authenticates its author before the remaining pages are processed.
            (, uint64 historicalEpoch) = membership.bindingAtSnapshot(seat, s.membershipRevision);
            if (historicalEpoch == 0 || historicalEpoch != membership.membershipEpoch(seat)) return false;
        }
        return membership.eligibleAtSnapshot(seat, s.membershipRevision, s.timestamp, s.closedOrder);
    }
    /// @notice Public Governor callers prepare a common immutable boundary in
    /// bounded pages. A failed preparation earns no vote, order or bounty.
    mapping(uint256 proposalId => bool) private _retryFirstSeat;
    error ValidationUnavailable();

    function prepareBallot(uint256 proposalId, uint256 id, uint256 maximum, bool binding, bool founderBallot, uint256 recusedSeat)
        external onlyGovernance returns (uint256, uint256, uint256, bool)
    {
        if (id != 0) return _prepare(id, maximum, binding, founderBallot, recusedSeat);
        // A short transaction cannot reorder the queue. Transient first-page failures
        // keep the dossier pending; retry one seat before normal public pagination.
        uint256 budget = 8_000_000;
        if (gasleft() < budget + budget / 63 + 250_000) revert ValidationUnavailable();
        try this.prepare{gas: budget}(0, _retryFirstSeat[proposalId] ? 1 : maximum, binding, founderBallot, recusedSeat)
            returns (uint256 first, uint256 n, uint256 total, bool ready)
        {
            delete _retryFirstSeat[proposalId];
            return (first, n, total, ready);
        } catch {
            _retryFirstSeat[proposalId] = true;
            return (0, 0, 0, false);
        }
    }

    function prepare(uint256 id, uint256 maximum, bool binding, bool founderBallot, uint256 recusedSeat)
        external returns (uint256 snapshotId, uint256 eligible, uint256 total, bool ready)
    {
        require(msg.sender == governance || msg.sender == address(this));
        return _prepare(id, maximum, binding, founderBallot, recusedSeat);
    }

    function _prepare(uint256 id, uint256 maximum, bool binding, bool founderBallot, uint256 recusedSeat)
        private returns (uint256 snapshotId, uint256 eligible, uint256 total, bool ready)
    {
        require(!opened[id]);
        Snapshot storage previous = _snapshots[id];
        // Public pagination may finish the snapshot before the Governor opens
        // the ballot. Completion alone must not discard that work.
        if (id == 0 || founderOnly[id] != founderBallot
            || block.timestamp > uint256(preparedAt[id]) + PREPARATION_WINDOW
            || _openingFloors[id].restart || !_openingCurrent(id)
            || previous.membershipRevision != membership.revisionAtTime(previous.timestamp)
            || (binding && previous.complete && !capitalSnapshots.ready(id))
            || (binding && preparedChainRevision[id] != _currentChainRevision())
            || (binding && finalityBound[id] && !_financialSnapshotFresh(previous.timestamp))) {
            id = _create(recusedSeat, 0,binding,founderBallot);
            if (binding && !founderBallot) _openingFloors[id].revision = membership.revision();
        }
        (bool complete, uint256 n, uint256 count) = _process(id, maximum);
        Snapshot storage s = _snapshots[id];
        ready = complete && s.membershipRevision == membership.revisionAtTime(s.timestamp)
            && block.timestamp <= uint256(preparedAt[id]) + PREPARATION_WINDOW
            && (founderBallot ? count == 1
                : (!binding || (count >= BINDING_FLOOR && capitalSnapshots.ready(id) && financialValid(id))));
        return (id, n, count, ready);
    }
    /// @dev A zero proposalId checks a pool waiting for a slot without recording a ballot.
    function markOpened(uint256 id, uint256 proposalId, bool reservePool) external onlyGovernance returns (bool) {
        require(_snapshots[id].complete && !opened[id]
            && (!financialRequired[id] || preparedChainRevision[id] == _currentChainRevision()));
        if (_openingFloors[id].revision != 0) {
            require(!_openingFloors[id].restart && _openingCurrent(id)
                && block.timestamp <= uint256(preparedAt[id]) + PREPARATION_WINDOW);
            if (!_hasOpeningFloor(id, BINDING_FLOOR)) {
                _openingFloors[id].restart = true;
                return false;
            }
        }
        if (proposalId != 0) {
            if (reservePool && !capitalSnapshots.reservePoolBallot(proposalId)) return false;
            opened[id] = true;
            openedBallots.push(OpenedBallot(proposalId, uint64(block.timestamp)));
        }
        return true;
    }
    function financialValid(uint256 id)public view returns(bool){
        if(!financialRequired[id]||!hasFinancialBoundary)return true;
        if(!opened[id]&&preparedChainRevision[id]!=_currentChainRevision())return false;
        if(opened[id]&&!finalityBound[id])return true; // native ballot opened before the first remote activation
        return IFinancialSnapshotBoundary(address(membership.exposure())).snapshotValid(_snapshots[id].timestamp);
    }

    function _currentChainRevision()private view returns(uint64){
        (bool ok,bytes memory raw)=address(membership.exposure()).staticcall(abi.encodeWithSignature("multichainHub()"));
        if(!ok||raw.length!=32)return 0;
        address hub=abi.decode(raw,(address));
        return hub==address(0)?0:IRemoteFinancialBoundary(hub).chainRevision();
    }
    function _financialSnapshotFresh(uint64 checkpointTime)private view returns(bool){
        (bool ok,bytes memory raw)=address(membership.exposure()).staticcall(abi.encodeWithSignature("multichainHub()"));
        if(!ok||raw.length!=32)return false;
        address hub=abi.decode(raw,(address));
        return hub!=address(0)&&block.timestamp<=IRemoteFinancialBoundary(hub).epochFreshUntil(checkpointTime)
            && IFinancialSnapshotBoundary(address(membership.exposure())).snapshotValid(checkpointTime);
    }
    function attendanceReady(uint256 id,uint64 eta)external view returns(bool){
        return block.timestamp>=eta&&!finalityBound[id];
    }
    function castCapitalVote(uint256 id, uint256 seat, uint8 choice, bool review) external onlyGovernance {
        capitalSnapshots.castVote(id, seat, choice, review);
    }

    function snapshot(uint256 id) external view returns (Snapshot memory) {
        return _snapshots[id];
    }

    function status(uint256 id)
        external
        view
        returns (bool complete, uint256 eligible, uint256 totalEligible, uint64 timestamp)
    {
        Snapshot storage s = _snapshots[id];
        return (s.complete, s.eligible, s.totalEligible, s.timestamp);
    }

    function firstObligationByEpoch(uint256 seat, uint64 epoch) external view returns (uint256) {
        return capitalSnapshots.firstObligationByEpoch(seat, epoch);
    }

    function technicalClosedAt(uint64 order) external view returns (uint64) {
        return capitalSnapshots.technicalClosedAt(order);
    }

    function startObligations(uint256 seat, uint64 epoch, uint256 first) external onlyGovernance {
        capitalSnapshots.startObligations(seat, epoch, first);
    }

    function recordParticipation(uint256 seat, uint64 epoch, uint64 order) external onlyGovernance {
        capitalSnapshots.recordParticipation(seat, epoch, order);
    }

    function closeOrder(uint64 order) external onlyGovernance {
        capitalSnapshots.closeOrder(order);
    }

    function recordMisses(uint256 snapshotId, uint64 order, uint64 ballotEnd, uint256 cursor, uint256 maximum)
        external onlyGovernance returns (uint256, bool)
    {
        return capitalSnapshots.recordMisses(snapshotId, order, ballotEnd, cursor, maximum,
            _snapshots[snapshotId].seats);
    }

    function missedVotes(uint256 seat, uint64 epoch, uint64 closedOrder) external view returns (uint256) {
        return capitalSnapshots.missedVotes(seat, epoch, closedOrder);
    }

    function fifthMissedAt(uint256 seat, uint64 epoch, uint64 closedOrder) external view returns (uint64) {
        return capitalSnapshots.fifthMissedAt(seat, epoch, closedOrder);
    }
}

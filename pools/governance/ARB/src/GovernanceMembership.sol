// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {IGovernanceExposureJournal, IGovernanceLifecycleRegistry} from "./interfaces/IGovernanceIntegration.sol";
import {GovernanceTimeHistory}from "./multichain/GovernanceTimeHistory.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";

interface IAttendanceGovernance {
    function founder() external view returns (address);
    function onMembershipAdmitted(uint256 seat) external;
    function missedVotesForSeat(uint256 seat) external view returns (uint256);
    function onMembershipExcluded(uint256 seat, uint8 reason) external;
    function installationSealed() external view returns (bool);
    function openedAt() external view returns (uint64);
    function openAdmissionBallot(address wallet, uint256 applicationId, bytes32 dossierHash, uint64 start, uint64 end)
        external
        returns (uint256);
    function fifthMissedAt(uint256 seat) external view returns (uint64);
    function missedVotesForEpoch(uint256 seat, uint64 epoch, uint64 closedOrder) external view returns (uint256);
    function membership() external view returns (address);
}

interface IRegistrySourceAvailability {
    function sourceAvailabilityCount() external view returns (uint256);
    function sourceAvailabilityPeriods(uint256 index) external view returns (uint64 closedAt, uint64 reopenedAt);
}

/// @notice Financial qualification and immutable seat histories, separated from
/// ballot runtime to keep both below EIP-170 with explicit integration hooks.
contract GovernanceMembership is ReentrancyGuard {
    uint64 public constant WEEK = 7 days;
    uint64 public constant MAX_GAP = 30 minutes;
    uint64 public constant INTERVAL = 15 minutes;
    uint64 private constant REGULAR_CONTROL_INTERVAL = 6 hours;
    uint256 public constant QUALIFY = 500e8;
    uint256 public constant MAINTAIN = 450e8;
    address public governance;
    address public immutable bootstrap;
    address public immutable companySafe;
    /// @notice Voting wallet for the permanent founding seat; distinct from
    /// the company Safe that holds publication and emergency permissions.
    address public founder;
    IGovernanceExposureJournal public immutable exposure;
    IGovernanceLifecycleRegistry public registry;
    uint256 public seatCount;
    uint64 public revision;
    GovernanceTimeHistory public immutable timeHistory;
    uint256 public applicationCount;
    uint256 internal constant MAX_ADMISSION_PAGE = 32;
    // Min-heap ordered by immutable enqueue tickets. Unknown valuations leave
    // the ready heap, retaining their ticket until a public refresh succeeds.
    uint256[] private _admissionQueue;
    uint256 private _admissionTail;
    mapping(uint256 => uint256) public admissionPriority;
    mapping(uint256 => uint64) private _admissionGeneration;
    mapping(uint256 => bool) public admissionDeferred;

    struct Application {
        address wallet;
        bytes32 dossierHash;
        uint64 submittedAt;
        uint64 sessionAt;
        uint256 ballot;
        bool queued;
    }
    mapping(uint256 => Application) public applications;
    mapping(address => uint256) public activeApplication;
    mapping(uint256 => uint256) public admissionSeat;
    mapping(address => uint256) public historicalSeat;
    mapping(uint256 => uint256) private _exitMissed;
    mapping(uint256 => uint64) private _debtUntil;
    mapping(uint256 => mapping(uint64 => uint256)) public absenceCarry;
    mapping(uint256 => mapping(uint64 => uint64)) public attendanceGroup;
    event ApplicationSubmitted(uint256 indexed applicationId, address indexed wallet, bytes32 dossierHash);
    event AdmissionQueued(uint256 indexed applicationId, uint64 sessionAt);
    event AdmissionDeferred(uint256 indexed applicationId);
    event AdmissionRemoved(uint256 indexed applicationId);

    struct Qualification {
        uint64 checkedAt;
        uint64 milestoneAt;
        uint64 generation;
        uint64 insufficientSeen;
        uint64 used;
        uint8 stage;
        bool valid;
    }

    struct Seat {
        address wallet;
        uint64 epoch;
        uint64 admittedAt;
        uint64 admittedBlock;
        uint64 excludedAt;
        uint64 excludedBlock;
        uint8 exclusionReason;
        bool active;
    }

    struct Period {
        uint64 fromBlock;
        uint64 untilBlock;
        uint64 epoch;
        uint64 untilTimestamp;
    }

    mapping(address => uint64) public financialClock;
    mapping(address => Qualification) public qualifications;
    mapping(uint256 => Seat) public seats;
    mapping(address => uint256) public memberSeat;
    mapping(uint256 => uint64) public membershipEpoch;
    uint64 public constant ACTIVITY_PERIOD = 90 days;
    mapping(uint256 => uint64) public activityUntil;
    event ActivityConfirmed(uint256 indexed seat, uint64 until);
    uint64 public financialSuspendedAt;
    uint64 public financialReopenedAt;
    uint64 public financialSuspendCounter;
    mapping(uint256 => uint64) public seatSuspendCounter;

    struct FinancialPause {
        uint64 fromAt;
        uint64 untilAt;
    }
    FinancialPause[] public financialPauses;

    // Dense index of external live mandates only. Historical IDs and wallet
    // rotations must not make a threshold check grow with the lifetime of the DAO.
    uint256[] private _liveSeats;
    mapping(uint256 => uint256) private _liveIndex;

    error GovernanceOnly();
    error FounderSafeOnly();
    error NotQualified();
    error InvalidSeat();
    error PendingMembershipUpdate();
    event Observed(address indexed wallet, uint8 stage, uint64 used, uint64 generation, bool valid);
    event SeatAdmitted(uint256 indexed seat, address indexed wallet, uint64 epoch);
    event SeatExcluded(uint256 indexed seat, address indexed wallet, uint8 reason);
    event WalletRotated(uint256 indexed seat, address indexed oldWallet, address indexed newWallet);
    event FinancialCriterionSuspended(uint64 timestamp, uint64 counter);
    event FinancialCriterionResumed(uint64 timestamp, uint64 qualificationUntil);

    constructor(address founder_, address companySafe_, address bootstrap_, IGovernanceExposureJournal exposure_) {
        require(
            founder_ != address(0) && companySafe_ != address(0) && founder_ != companySafe_
                && bootstrap_ != address(0) && address(exposure_).code.length != 0
        );
        timeHistory=new GovernanceTimeHistory(address(exposure_));
        bootstrap = bootstrap_;
        companySafe = companySafe_;
        founder = founder_;
        exposure = exposure_;
        seatCount = 1;
        seats[1] = Seat(founder_, 1, uint64(block.timestamp), uint64(block.number), 0, 0, 0, true);
        membershipEpoch[1] = 1;
        memberSeat[founder_] = 1;
        timeHistory.openPeriod(founder_,1);
        timeHistory.bindSeat(1, founder_, _nextRevision(), 1);
        emit SeatAdmitted(1, founder_, 1);
    }
    modifier onlyGovernance() {
        if (msg.sender != governance) revert GovernanceOnly();
        _;
    }

    function _nextRevision()private returns(uint64 next){next=++revision;timeHistory.recordRevision(next);}
    function revisionAtTime(uint64)external view returns(uint64){_historyRead();}

    function configureGovernance(address governance_) external {
        if (
            msg.sender != bootstrap || governance != address(0) || governance_.code.length == 0
                || IAttendanceGovernance(governance_).membership() != address(this)
        ) revert GovernanceOnly();
        governance = governance_;
        timeHistory.configure(governance_, address(0));
    }

    function installRegistry(IGovernanceLifecycleRegistry r) external onlyGovernance {
        require(address(registry) == address(0) && address(r).code.length != 0);
        registry = r;
        timeHistory.configure(governance, address(r));
    }

    function submitApplication(bytes32 dossierHash) external returns (uint256 id) {
        // An empty or stale position cannot publish an on-chain application.
        if (
            !IAttendanceGovernance(governance).installationSealed() || dossierHash == bytes32(0)
                || activeApplication[msg.sender] != 0 || isEligibleMember(msg.sender)
        ) revert InvalidSeat();
        if (!exposure.applicationFunded(msg.sender)) revert InvalidSeat();
        id = ++applicationCount;
        activeApplication[msg.sender] = id;
        applications[id] = Application(msg.sender, dossierHash, uint64(block.timestamp), 0, 0, false);
        emit ApplicationSubmitted(id, msg.sender, dossierHash);
    }

    function queueAdmission(uint256 id) public {
        Application storage a = applications[id];
        if (
            a.wallet == address(0) || activeApplication[a.wallet] != id || a.ballot != 0
                || (a.queued && !admissionDeferred[id])
                || !qualified(a.wallet)
        ) revert NotQualified();
        uint256 seat = _knownSeat(a.wallet);
        if (
            seat != 0 && (seats[seat].active || _retainedAbsences(seat) >= 5)
        ) revert NotQualified();
        uint64 gen = qualifications[a.wallet].generation;
        // A proven withdrawal loses the former priority even if somebody
        // completed a new qualification before refreshing the deferred item.
        if (!a.queued || _admissionGeneration[id] != gen) admissionPriority[id] = ++_admissionTail;
        _admissionGeneration[id] = gen;
        admissionDeferred[id] = false;
        a.sessionAt = uint64(block.timestamp); // earliest processing time, never a reserved slot
        a.queued = true;
        _pushAdmission(id);
        emit AdmissionQueued(id, a.sessionAt);
    }

    function admissionQueueLength() external view returns (uint256) { return _admissionQueue.length; }
    function nextAdmission() external view returns (uint256) {
        return _admissionQueue.length == 0 ? 0 : _admissionQueue[0];
    }

    /// @notice Legacy exact-ID entry point obeys the same canonical FIFO.
    function openAdmission(uint256 id) external nonReentrant returns (uint256 ballot) {
        if (_admissionQueue.length == 0 || _admissionQueue[0] != id || _admissionStatus(id) != 1) {
            revert NotQualified();
        }
        return _openQueuedAdmission(id);
    }

    /// @notice At most 32 examined entries and one actual opening per call.
    /// Cleanup/deferral itself never opens a ballot or earns a governance bounty.
    function processAdmissions(uint256 maximum) external nonReentrant returns (uint256 ballot) {
        if (maximum == 0 || maximum > MAX_ADMISSION_PAGE) revert InvalidSeat();
        for (uint256 i; i < maximum && _admissionQueue.length != 0; ++i) {
            uint256 id = _admissionQueue[0];
            uint8 status = _admissionStatus(id);
            if (status == 1) return _openQueuedAdmission(id);
            _popAdmission();
            if (status == 0) {
                admissionDeferred[id] = true;
                emit AdmissionDeferred(id);
            } else {
                applications[id].queued = false;
                applications[id].sessionAt = 0;
                delete admissionPriority[id];
                delete admissionDeferred[id];
                emit AdmissionRemoved(id);
            }
        }
    }

    // 0 = unknown/stale (retain priority), 1 = ready, 2 = proven unusable.
    function _admissionStatus(uint256 id) private view returns (uint8) {
        Application storage a = applications[id];
        if (!a.queued || a.ballot != 0 || activeApplication[a.wallet] != id) return 2;
        uint256 seat = _knownSeat(a.wallet);
        if (seat != 0 && seats[seat].active) return 2;
        if (seat != 0 && _retainedAbsences(seat) >= 5) return 0;
        try exposure.snapshot(a.wallet) returns (uint256 value, bool valid, uint64 gen, uint64) {
            if (!valid) return 0;
            if (value < QUALIFY || gen != _admissionGeneration[id]) return 2;
            Qualification storage q = qualifications[a.wallet];
            return q.stage == 3 && q.valid && q.generation == gen
                && block.timestamp <= uint256(q.checkedAt) + MAX_GAP ? 1 : 0;
        } catch { return 0; }
    }

    function _openQueuedAdmission(uint256 id) private returns (uint256 ballot) {
        Application storage a = applications[id];
        _popAdmission();
        a.queued = false;
        delete admissionDeferred[id];
        a.sessionAt = uint64(block.timestamp);
        ballot = _admit(a.wallet);
        admissionSeat[id] = ballot;
        delete activeApplication[a.wallet];
        IAttendanceGovernance(governance).onMembershipAdmitted(ballot);
    }

    function _pushAdmission(uint256 id) private {
        uint256 i = _admissionQueue.length;
        _admissionQueue.push(id);
        while (i != 0) {
            uint256 parent = (i - 1) / 2;
            if (admissionPriority[_admissionQueue[parent]] <= admissionPriority[id]) break;
            _admissionQueue[i] = _admissionQueue[parent];
            i = parent;
        }
        _admissionQueue[i] = id;
    }

    function _popAdmission() private {
        uint256 last = _admissionQueue[_admissionQueue.length - 1];
        _admissionQueue.pop();
        uint256 n = _admissionQueue.length;
        if (n == 0) return;
        uint256 i;
        while (i * 2 + 1 < n) {
            uint256 child = i * 2 + 1;
            if (child + 1 < n && admissionPriority[_admissionQueue[child + 1]] < admissionPriority[_admissionQueue[child]]) ++child;
            if (admissionPriority[last] <= admissionPriority[_admissionQueue[child]]) break;
            _admissionQueue[i] = _admissionQueue[child];
            i = child;
        }
        _admissionQueue[i] = last;
    }

    function account(address wallet) external view returns (Qualification memory) {
        return qualifications[wallet];
    }

    /// @notice Materialized and live insufficiency use the same pause-aware
    /// journal accounting as eligibility. The founding seat is exempt.
    function toleranceUsed(address wallet) external view returns (uint64 used) {
        if (wallet == founder) return 0;
        Qualification storage q = qualifications[wallet];
        (,,, uint64 insufficient) = exposure.snapshot(wallet);
        used = q.used + _chargedDelta(wallet, q, insufficient);
        if (used > WEEK) used = WEEK;
    }

    /// @notice Authoritative pool availability comes from registry timestamps,
    /// including a closure and reopening that occurred while every keeper slept.
    function financialExempt(uint256) external view returns (bool) { _historyRead(); }

    function syncFinancialAvailability() public returns (bool changed) {
        if (address(registry) == address(0)) return false;
        uint256 count = _pauseCount();
        uint256 end = financialPauses.length + 16;
        if (end > count) end = count;
        for (uint256 i = financialPauses.length; i < end; ++i) {
            (uint64 from, uint64 until) = _pauseAt(i);
            financialPauses.push(FinancialPause(from, until));
            ++financialSuspendCounter;
            changed = true;
        }
        if (count != 0 && financialPauses.length == count) {
            (uint64 from, uint64 until) = _pauseAt(count - 1);
            FinancialPause storage p = financialPauses[count - 1];
            if (p.untilAt != until) {
                p.untilAt = until;
                changed = true;
            }
            financialSuspendedAt = until == 0 ? from : 0;
            financialReopenedAt = until == 0 ? 0 : until - 21 days;
        }
    }

    function _pauseCount() private view returns (uint256) {
        return
            address(registry) == address(0)
                ? 0
                : IRegistrySourceAvailability(address(registry)).sourceAvailabilityCount();
    }

    function _pauseAt(uint256 index) private view returns (uint64 from, uint64 until) {
        uint64 reopened;
        (from, reopened) = IRegistrySourceAvailability(address(registry)).sourceAvailabilityPeriods(index);
        until = reopened == 0 ? 0 : reopened + 21 days;
    }

    function activeMemberCount() external view returns (uint256) {
        return _countEligible(type(uint256).max);
    }

    /// The permanent seat counts once. Stop at the binding floor and never scan historical seats.
    function hasBindingElectorate() external view returns (bool) {
        if (_liveSeats.length + 1 < T.MIN_BINDING_MEMBERS) return false;
        return _countEligible(T.MIN_BINDING_MEMBERS) == T.MIN_BINDING_MEMBERS;
    }

    function _countEligible(uint256 limit) private view returns (uint256 count) {
        count = 1;
        for (uint256 i; i < _liveSeats.length; ++i) {
            if (!isEligibleMember(seats[_liveSeats[i]].wallet)) continue;
            ++count;
            if (count == limit) break;
        }
    }

    function isEligibleMember(address wallet) public view returns (bool) {
        uint256 id = memberSeat[wallet];
        if (id == 1) return wallet == founder;
        Seat storage s = seats[id];
        if (id == 0 || !s.active || s.wallet != wallet || block.timestamp >= activityUntil[id]
            || IAttendanceGovernance(governance).missedVotesForSeat(id) >= 5)
        {
            return false;
        }
        Qualification storage q = qualifications[wallet];
        (,,, uint64 insufficient) = exposure.snapshot(wallet);
        return uint256(q.used) + _chargedDelta(wallet, q, insufficient) < WEEK;
    }

    /// Read-only keeper sweep. No price refresh, paid observation or judgement
    /// on an unavailable source. Pin every page to the same block.
    function pendingExclusions(uint256 offset)
        external view returns (address[] memory due, uint256 count, address[] memory refreshDue)
    {
        count = _liveSeats.length;
        uint256 end = offset + 16;
        if (end > count) end = count;
        due = new address[](16);
        refreshDue = new address[](16);
        uint256 n;
        uint256 m;
        for (uint256 i = offset; i < end; ++i) {
            address wallet = seats[_liveSeats[i]].wallet;
            try this.isEligibleMember(wallet) returns (bool eligible) {
                if (!eligible) due[n++] = wallet;
                else if (block.timestamp >= uint256(qualifications[wallet].checkedAt) + REGULAR_CONTROL_INTERVAL)
                    refreshDue[m++] = wallet;
            } catch {} // No exclusion or paid refresh on an unavailable read.
        }
        assembly ("memory-safe") {
            mstore(due, n)
            mstore(refreshDue, m)
        }
    }

    function _expired(address wallet) private view returns (bool) {
        try this.isEligibleMember(wallet) returns (bool eligible) { return !eligible; }
        catch { return false; } // Unknown never removes a mandate.
    }

    /// Only called by the governor for a founding-seat factory proposal.
    /// One public observation batch can cross the threshold from 100..115.
    /// Larger backlogs are drained by permissionless observeBatch calls first.
    function reconcileFactoryThreshold() external onlyGovernance nonReentrant {
        uint256 n = _liveSeats.length;
        if (n < 99 || n > 114) return;
        syncFinancialAvailability();
        while (n != 0 && _liveSeats.length >= 99) {
            uint256 id = _liveSeats[--n];
            if (_expired(seats[id].wallet)) _excludeExpired(id);
        }
    }

    function _excludeExpired(uint256 id) private {
        _exclude(id, IAttendanceGovernance(governance).missedVotesForSeat(id) >= 5 ? 2
            : block.timestamp >= activityUntil[id] ? 4 : 1);
    }

    /// Only a live mandate's own wallet can renew it. Observations, keepers,
    /// financial recharges and wallet replacement never renew a seat.
    function confirmActivity() external {
        uint256 id = memberSeat[msg.sender];
        if (id <= 1 || !isEligibleMember(msg.sender)) revert InvalidSeat();
        _confirmActivity(id);
    }

    /// The governor has authenticated the current voter before recording a vote.
    function recordVoteActivity(uint256 id) external onlyGovernance {
        if (id <= 1 || !seats[id].active || block.timestamp >= activityUntil[id]) revert InvalidSeat();
        _confirmActivity(id);
    }

    function _confirmActivity(uint256 id) private {
        uint64 until = uint64(block.timestamp) + ACTIVITY_PERIOD;
        if (until == activityUntil[id]) return;
        activityUntil[id] = until;
        // Renew before expiry only. This extends a continuous binding and
        // cannot retroactively qualify a seat after a gap or change its epoch.
        timeHistory.setSeatExpiry(id, until);
        emit ActivityConfirmed(id, until);
    }

    /// @notice Immutable-revision electorate reads. Future observations cannot
    /// grant a vote retroactively, including same-block admission or rotation.
    function eligibleAtSnapshot(uint256,uint64,uint64,uint64) external view returns(bool) { _historyRead(); }
    function attendanceGroupAtClose(uint256,uint64,uint64,uint64,uint64) external view returns(uint64) { _historyRead(); }
    function walletAtSnapshot(uint256,uint64) external view returns(address) { _historyRead(); }
    function bindingAtSnapshot(uint256,uint64) external view returns(address,uint64) { _historyRead(); }

    function openingHorizon(address) external view returns (uint64) { _historyRead(); }
    function eligibleThroughout(address,uint64,uint64)external view returns(bool){_historyRead();}
    function eligibleThroughoutPeriod(address,uint64,uint64,uint64,uint64)external view returns(bool){_historyRead();}
    function eligibleThroughoutTime(address,uint64,uint64)external view returns(bool){_historyRead();}
    function effectiveFinancialExpiry(address wallet)external view returns(uint64){return _effectiveExpiry(wallet);}
    function periodCount(address)external view returns(uint256){_historyRead();}
    function periodAt(address,uint256)external view returns(Period memory){_historyRead();}
    // Fixed immutable read-only history target; neither caller nor governance
    // can choose a target, write state, or use this port for another selector.
    function _historyRead()private view{
        address target=address(timeHistory);
        assembly("memory-safe"){
            let data:=mload(0x40)
            calldatacopy(data,0,calldatasize())
            let ok:=staticcall(gas(),target,data,calldatasize(),0,0)
            let size:=returndatasize()
            if gt(size,128){revert(0,0)}
            returndatacopy(data,0,size)
            if iszero(ok){revert(data,size)}
            return(data,size)
        }
    }

    function observe(address wallet) external nonReentrant returns (bool changed) {
        return _observe(wallet);
    }

    function observeForGovernance(address wallet)
        external
        onlyGovernance
        nonReentrant
        returns (bool changed, bool regular)
    {
        regular = _regularControlDue(wallet);
        changed = _observe(wallet);
        regular = regular && changed && isEligibleMember(wallet) && qualifications[wallet].valid;
    }

    function observeBatchForGovernance(address[] calldata wallets)
        external
        onlyGovernance
        nonReentrant
        returns (uint256 changed, bool regular)
    {
        require(wallets.length > 0 && wallets.length <= 16);
        for (uint256 i; i < wallets.length; ++i) {
            // A competing keeper may already have removed this mandate. A stale
            // maintenance batch must not start a new qualification for it.
            uint256 seat = memberSeat[wallets[i]];
            if (seat != 0 && !seats[seat].active && activeApplication[wallets[i]] == 0) continue;
            bool due = _regularControlDue(wallets[i]);
            bool observed = _observe(wallets[i]);
            if (observed) ++changed;
            if (observed && due && isEligibleMember(wallets[i]) && qualifications[wallets[i]].valid) regular = true;
        }
    }

    function observeBatch(address[] calldata wallets) external nonReentrant returns (uint256 changed) {
        require(wallets.length > 0 && wallets.length <= 16);
        for (uint256 i; i < wallets.length; ++i) {
            if (_observe(wallets[i])) ++changed;
        }
    }

    function _observe(address wallet) private returns (bool) {
        require(wallet != address(0));
        if (wallet == founder) return false;
        syncFinancialAvailability();
        Qualification storage q = qualifications[wallet];
        uint256 id = memberSeat[wallet];
        Seat storage s = seats[id];
        if (id != 0 && s.active && !isEligibleMember(wallet)) {
            _excludeExpired(id);
            return true;
        }
        if (q.checkedAt != 0 && block.timestamp < uint256(q.checkedAt) + INTERVAL) return false;
        exposure.refresh(wallet);
        (uint256 value, bool valid, uint64 generation, uint64 insufficient) = exposure.snapshot(wallet);
        uint64 now_ = uint64(block.timestamp);
        (uint64 observedTime,bool newReference)=timeHistory.advanceReference(wallet,address(exposure),valid);
        if(!newReference)return false;
        if (s.active) {
            uint256 used = uint256(q.used) + _chargedDelta(wallet, q, insufficient);
            if (used >= WEEK) {
                // Resolve the exact crossing from the previous checkpoint before
                // changing its budget, including a newly confirmed low interval.
                _exclude(id, 1);
                q.used = WEEK;
                return true;
            }
            q.used = uint64(used);
        }
        if (generation != q.generation) {
            q.stage = 0;
            q.milestoneAt = 0;
        }
        bool due = q.stage == 0 || observedTime >= uint256(q.milestoneAt) + WEEK;
        if (due && valid && value < QUALIFY) {
            q.stage = 0;
            q.milestoneAt = 0;
        }
        if (
            valid && value >= QUALIFY
                && (!s.active || q.used != 0 || (id != 0 && seatSuspendCounter[id] < financialSuspendCounter))
        ) {
            if (q.stage == 0) {
                q.stage = 1;
                q.milestoneAt = observedTime;
            } else if (q.stage < 3 && due) {
                ++q.stage;
                q.milestoneAt = observedTime;
            }
            if (s.active && q.stage == 3) {
                (bool proven, uint64 clock, uint64 retained) = timeHistory.rechargeClock(wallet, financialClock[wallet], q.used, q.milestoneAt);
                if (proven) {
                    financialClock[wallet] = clock;
                    q.used = retained;
                    q.stage = 0;
                    q.milestoneAt = 0;
                    seatSuspendCounter[id] = financialSuspendCounter;
                }
            }
        }
        q.checkedAt = now_;
        q.insufficientSeen = _counterSinceBinding(wallet, insufficient);
        q.generation = generation;
        q.valid = valid;
        if (s.active) _writeBudget(wallet, s.epoch, false);
        emit Observed(wallet, q.stage, q.used, generation, valid);
        return true;
    }

    function qualified(address wallet) public view returns (bool) {
        if (wallet == companySafe) return false;
        Qualification storage q = qualifications[wallet];
        if (q.stage != 3 || !q.valid || block.timestamp > uint256(q.checkedAt) + MAX_GAP) return false;
        (uint256 value, bool valid, uint64 gen,) = exposure.snapshot(wallet);
        return valid && value >= QUALIFY && gen == q.generation;
    }

    function admit(address wallet) external onlyGovernance returns (uint256 id) {
        return _admit(wallet);
    }
    function _admit(address wallet) private returns (uint256 id) {
        if (wallet == founder || wallet == address(0) || !qualified(wallet)) revert NotQualified();
        id = _knownSeat(wallet);
        if (id == 0) {
            id = ++seatCount;
        }
        Seat storage s = seats[id];
        if (s.active) revert InvalidSeat();
        uint256 carried = _retainedAbsences(id);
        if (carried >= 5) {
            revert InvalidSeat();
        }
        if (s.wallet != address(0) && s.wallet != wallet) delete memberSeat[s.wallet];
        memberSeat[wallet] = id;
        historicalSeat[wallet] = id;
        Qualification storage q = qualifications[wallet];
        q.used = 0;
        q.stage = 0;
        q.milestoneAt = 0;
        (financialClock[wallet], q.insufficientSeen) = timeHistory.startClock(address(0), 0, wallet);
        uint64 epoch = ++membershipEpoch[id];
        absenceCarry[id][epoch] = carried;
        attendanceGroup[id][epoch] = block.timestamp < _debtUntil[id] ? attendanceGroup[id][epoch - 1] : epoch;
        seats[id] = Seat(wallet, epoch, uint64(block.timestamp), uint64(block.number), 0, 0, 0, true);
        _liveIndex[id] = _liveSeats.length;
        _liveSeats.push(id);
        seatSuspendCounter[id] = financialSuspendCounter;
        timeHistory.openPeriod(wallet,epoch);
        timeHistory.bindSeat(id, wallet, _nextRevision(), epoch);
        _confirmActivity(id);
        _writeBudget(wallet, epoch, true);
        emit SeatAdmitted(id, wallet, epoch);
    }

    function _retainedAbsences(uint256 seat) private view returns (uint256) {
        if (block.timestamp >= _debtUntil[seat]) return 0;
        uint256 recorded = IAttendanceGovernance(governance).missedVotesForSeat(seat);
        return recorded > _exitMissed[seat] ? recorded : _exitMissed[seat];
    }

    function resign() external {
        uint256 id = memberSeat[msg.sender];
        if (id <= 1 || !seats[id].active) revert InvalidSeat();
        _exclude(id, 3);
    }

    function _knownSeat(address wallet) private view returns (uint256 id) {
        id = memberSeat[wallet];
        return id == 0 ? historicalSeat[wallet] : id;
    }

    /// A returning wallet keeps its original seat identity, including ballot recusals.
    function canReceiveSeat(uint256 id, address wallet) public view returns (bool) {
        uint256 previous = historicalSeat[wallet];
        return memberSeat[wallet] == 0 && (previous == 0 || previous == id) && qualified(wallet);
    }

    function rotate(uint256 id, address newWallet) external onlyGovernance {
        Seat storage s = seats[id];
        address old = s.wallet;
        if (id <= 1 || !s.active || !isEligibleMember(old) || !canReceiveSeat(id, newWallet)) {
            revert InvalidSeat();
        }
        // Eligibility already charges the live journal counter. Carry that
        // same debt even when no keeper has materialized it into q.used yet.
        Qualification storage oldQualification = qualifications[old];
        (,,, uint64 oldInsufficient) = exposure.snapshot(old);
        uint64 used = oldQualification.used + _chargedDelta(old, oldQualification, oldInsufficient);
        (uint64 clock, uint64 baseline) = timeHistory.startClock(
            old, financialClock[old], newWallet
        );
        _closePeriod(old);
        delete memberSeat[old];
        memberSeat[newWallet] = id;
        historicalSeat[old] = id;
        historicalSeat[newWallet] = id;
        s.wallet = newWallet;
        Qualification storage next = qualifications[newWallet];
        (,, uint64 generation,) = exposure.snapshot(newWallet);
        next.used = used;
        financialClock[newWallet] = clock;
        next.insufficientSeen = baseline;
        next.checkedAt = uint64(block.timestamp);
        next.generation = generation;
        next.valid = true; // qualified(newWallet) above requires a fresh valid quote.
        // Qualification belonged to the receiving wallet, not a completed
        // recharge of this seat. Rotation cannot reuse those three milestones.
        next.stage = 0;
        next.milestoneAt = 0;
        timeHistory.openPeriod(newWallet,s.epoch);
        timeHistory.bindSeat(id, newWallet, _nextRevision(), s.epoch);
        timeHistory.setSeatExpiry(id, activityUntil[id]);
        _writeBudget(newWallet, s.epoch, true);
        emit WalletRotated(id, old, newWallet);
    }

    /// @notice One-for-one change of the company's own voting wallet. This
    /// does not grant the Safe a ballot or affect any external seat.
    function rotateFounderWallet(address newWallet) external {
        if (msg.sender != companySafe) {
            revert FounderSafeOnly();
        }
        if (
            newWallet == address(0) || newWallet == msg.sender || newWallet == founder
                || memberSeat[newWallet] != 0 || historicalSeat[newWallet] != 0
        ) revert InvalidSeat();
        address old = founder;
        _closePeriod(old);
        delete memberSeat[old];
        historicalSeat[old] = 1;
        founder = newWallet;
        seats[1].wallet = newWallet;
        memberSeat[newWallet] = 1;
        timeHistory.openPeriod(newWallet, 1);
        timeHistory.bindSeat(1, newWallet, _nextRevision(), 1);
        emit WalletRotated(1, old, newWallet);
    }

    function _exclude(uint256 id, uint8 reason) private {
        Seat storage s = seats[id];
        if (id <= 1 || !s.active) revert InvalidSeat();
        _exitMissed[id] = IAttendanceGovernance(governance).missedVotesForSeat(id);
        _debtUntil[id] = uint64(block.timestamp) + 30 days;
        uint64 expiry = reason == 3 && block.timestamp < activityUntil[id]
            ? uint64(block.timestamp) : _effectiveExpiry(s.wallet);
        s.active = false;
        uint256 index = _liveIndex[id];
        uint256 last = _liveSeats[_liveSeats.length - 1];
        _liveSeats[index] = last;
        _liveIndex[last] = index;
        _liveSeats.pop();
        delete _liveIndex[id];
        s.excludedAt = uint64(block.timestamp);
        s.excludedBlock = uint64(block.number);
        s.exclusionReason = reason;
        _closePeriod(s.wallet);
        timeHistory.closePeriod(s.wallet,expiry);
        timeHistory.setSeatExpiry(id, expiry);
        Qualification storage q = qualifications[s.wallet];
        q.stage = 0;
        q.milestoneAt = 0;
        emit SeatExcluded(id, s.wallet, reason);
        IAttendanceGovernance(governance).onMembershipExcluded(id, reason);
    }

    function _closePeriod(address wallet) private {
        timeHistory.closePeriod(wallet,uint64(block.timestamp));
        timeHistory.closeBinding(memberSeat[wallet], _nextRevision());
    }

    function _effectiveExpiry(address wallet) private view returns (uint64) {
        return timeHistory.effectiveExpiry(wallet);
    }

    function _regularControlDue(address wallet) private view returns (bool) {
        if (memberSeat[wallet] <= 1 || !isEligibleMember(wallet)) return false;
        Qualification storage q = qualifications[wallet];
        return q.checkedAt != 0 && block.timestamp >= uint256(q.checkedAt) + REGULAR_CONTROL_INTERVAL;
    }

    function _writeBudget(address wallet, uint64 epoch, bool newBinding) private {
        Qualification storage q = qualifications[wallet];
        uint64 target = q.insufficientSeen + WEEK - q.used;
        if (timeHistory.writeBudget(wallet, epoch, q.checkedAt, target, revision + 1, financialClock[wallet], newBinding)) ++revision;
    }

    function _counterSinceBinding(address wallet, uint64 current) private view returns (uint64) {
        uint64 cutoff = financialClock[wallet];
        return cutoff == 0 ? current : timeHistory.virtualCounter(wallet, cutoff, current);
    }

    function _chargedDelta(address wallet, Qualification storage q, uint64 current) private view returns (uint64) {
        uint64 delta = _counterSinceBinding(wallet, current) - q.insufficientSeen;
        if (delta == 0 || financialClock[wallet] != 0 || _pauseCount() == 0) return delta;
        uint64 exempt = timeHistory.financialHistory(exposure, address(registry), wallet, 0, q.checkedAt, uint64(block.timestamp), 0);
        return delta > exempt ? delta - exempt : 0;
    }

}

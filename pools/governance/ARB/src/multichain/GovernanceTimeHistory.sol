// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IGovernanceExposureJournal} from "../interfaces/IGovernanceIntegration.sol";
import {IRegistrySourceAvailability, IAttendanceGovernance, GovernanceMembership} from "../GovernanceMembership.sol";


interface ITimeMembership {

    function attendanceGroup(uint256 seat, uint64 epoch) external view returns (uint64);
    function founder() external view returns (address);
    function companySafe() external view returns (address);
    function historicalSeat(address wallet) external view returns (uint256);
    function seats(uint256 id) external view returns (address,uint64,uint64,uint64,uint64,uint64,uint8,bool);
    function exposure() external view returns (address);
    function financialClock(address wallet) external view returns (uint64);
    function isEligibleMember(address) external view returns (bool);
    function effectiveFinancialExpiry(address) external view returns (uint64);
}

interface ITimeExposure {
    function observationTimestamp(address wallet) external view returns (uint64);
    function financialHorizon(address) external view returns (uint64);
    function snapshot(address) external view returns (uint256, bool, uint64, uint64);
}

/// @notice Only the immutable parent membership records period/revision history.
/// No seat, money, role or recovery power is granted by this append-only index.
contract GovernanceTimeHistory {
    address public immutable membership;
    IGovernanceExposureJournal private immutable journal;
    address private governor;
    address private installedRegistry;

    struct RevisionTime {
        uint64 timestamp;
        uint64 revision;
    }

    struct Period {
        uint64 fromBlock;
        uint64 untilBlock;
        uint64 epoch;
        uint64 untilTimestamp;
    }
    RevisionTime[] private _revisions;
    mapping(address => uint64[]) private _starts;
    mapping(address => Period[]) private _periods;
    mapping(address => uint64) private _observed;
    mapping(address => mapping(uint256 => bool)) private _nativePeriod;
    error UnknownHistory();
    error InvalidBootstrapNomination();

    /// @dev A closed seat period proves departure, including an exclusion. An
    /// unclaimed replacement can hand on the same vacancy without creating a seat.
    function assertBootstrapReplacement(address departed, address replacement, uint8 oldNomination,
        uint8 newNomination, uint256 liveMandates) external view {
        ITimeMembership m = ITimeMembership(membership);
        uint256 historical = m.historicalSeat(departed);
        (,,,,,,,bool active) = m.seats(historical);
        bool closed = historical > 1 && !active;
        bool unclaimedReplacement = oldNomination == 2 && historical == 0;
        if (liveMandates >= 3 || oldNomination == 0 || !(closed || unclaimedReplacement)
            || replacement == address(0) || newNomination != 0 || replacement == m.founder()
            || replacement == m.companySafe() || m.historicalSeat(replacement) != 0)
            revert InvalidBootstrapNomination();
    }

    constructor(address journal_) {
        journal = IGovernanceExposureJournal(journal_);
        membership = msg.sender;
    }

    modifier onlyMembership() {
        require(msg.sender == membership);
        _;
    }

    function recordRevision(uint64 revision) external onlyMembership {
        require(_revisions.length == 0 || revision > _revisions[_revisions.length - 1].revision);
        _revisions.push(RevisionTime(uint64(block.timestamp), revision));
    }

    function advanceReference(address wallet, address source, bool valid)
        external
        onlyMembership
        returns (uint64 checkpointTime, bool changed)
    {
        checkpointTime = uint64(block.timestamp);
        (bool ok, bytes memory raw) =
            source.staticcall(abi.encodeWithSignature("observationTimestamp(address)", wallet));
        if (!ok || raw.length != 32 || abi.decode(raw, (uint64)) == 0) return (checkpointTime, true);
        checkpointTime = abi.decode(raw, (uint64));
        if (checkpointTime > block.timestamp) revert UnknownHistory();
        if (!valid) return (checkpointTime, true);
        if (checkpointTime <= _observed[wallet]) return (checkpointTime, false);
        _observed[wallet] = checkpointTime;
        return (checkpointTime, true);
    }

    function openPeriod(address wallet, uint64 epoch) external onlyMembership {
        Period[] storage list = _periods[wallet];
        require(list.length == 0 || list[list.length - 1].untilBlock != 0);
        _starts[wallet].push(uint64(block.timestamp));
        list.push(Period(uint64(block.number), 0, epoch, 0));
        if (wallet.code.length != 0) _nativePeriod[wallet][list.length] = true;
    }

    function closePeriod(address wallet, uint64 checkpointTime) external onlyMembership {
        Period[] storage list = _periods[wallet];
        if (list.length == 0) return;
        Period storage p = list[list.length - 1];
        if (p.untilBlock == 0) p.untilBlock = uint64(block.number);
        p.untilTimestamp = checkpointTime;
    }

    function periodCount(address wallet) external view returns (uint256) {
        return _periods[wallet].length;
    }

    function periodAt(address wallet, uint256 i) external view returns (Period memory) {
        return _periods[wallet][i];
    }

    function epochAtTime(address wallet, uint64 checkpointTime) external view returns (uint64) {
        uint256 i = _timePeriod(wallet, checkpointTime);
        if (i == 0) return 0;
        Period storage p = _periods[wallet][i - 1];
        return p.untilTimestamp != 0 && p.untilTimestamp <= checkpointTime ? 0 : p.epoch;
    }

    function nativeIdentityAtTime(address wallet, uint64 checkpointTime) external view returns (bool) {
        uint256 i = _timePeriod(wallet, checkpointTime);
        if (!_nativePeriod[wallet][i]) return false;
        uint64 closed = _periods[wallet][i - 1].untilTimestamp;
        return closed == 0 || closed > checkpointTime;
    }

    function _timePeriod(address wallet, uint64 checkpointTime) private view returns (uint256 lo) {
        uint64[] storage starts = _starts[wallet];
        uint256 hi = starts.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (starts[mid] < checkpointTime) lo = mid + 1;
            else hi = mid;
        }
    }

    function revisionAtTime(uint64 checkpointTime) external view returns (uint64) {
        uint256 lo;
        uint256 hi = _revisions.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_revisions[mid].timestamp <= checkpointTime) lo = mid + 1;
            else hi = mid;
        }
        return lo == 0 ? 0 : _revisions[lo - 1].revision;
    }

    function _blockPeriod(address wallet, uint64 from) private view returns (uint256 lo) {
        Period[] storage list = _periods[wallet];
        uint256 hi = list.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (list[mid].fromBlock < from) lo = mid + 1;
            else hi = mid;
        }
    }

    function eligibleThroughout(address wallet, uint64 from, uint64 until) external view returns (bool) {
        if (from > until || until >= block.number) revert UnknownHistory();
        uint256 i = _blockPeriod(wallet, from);
        if (i == 0) return false;
        Period storage p = _periods[wallet][i - 1];
        if (p.untilBlock != 0) return p.untilBlock > until;
        if (!ITimeMembership(membership).isEligibleMember(wallet)) revert UnknownHistory();
        return true;
    }

    function eligibleThroughoutPeriod(address wallet, uint64 fromBlock, uint64 untilBlock, uint64 from, uint64 until)
        external
        view
        returns (bool)
    {
        if (fromBlock > untilBlock || untilBlock >= block.number || from > until || until > block.timestamp) revert UnknownHistory();
        uint256 i = _blockPeriod(wallet, fromBlock);
        if (i == 0) return false;
        Period storage p = _periods[wallet][i - 1];
        if (p.untilBlock != 0) return p.untilBlock > untilBlock && (p.untilTimestamp == 0 || p.untilTimestamp > until);
        uint64 expiry = ITimeMembership(membership).effectiveFinancialExpiry(wallet);
        return expiry == 0 || until < expiry;
    }

    function eligibleThroughoutTime(address wallet, uint64 from, uint64 until) external view returns (bool) {
        if (from > until || until >= block.timestamp) revert UnknownHistory();
        uint256 lo = _timePeriod(wallet, from);
        if (lo == 0) return false;
        Period storage p = _periods[wallet][lo - 1];
        if (p.untilTimestamp != 0) return p.untilTimestamp > until;
        ITimeMembership m = ITimeMembership(membership);
        if (wallet == m.founder()) return true;
        address source = m.exposure();
        (bool ok, bytes memory raw) = source.staticcall(abi.encodeCall(ITimeExposure.financialHorizon, (wallet)));
        if (ok && raw.length == 32 && abi.decode(raw, (uint64)) < until) revert UnknownHistory();
        (, bool valid,,) = ITimeExposure(source).snapshot(wallet);
        if (!valid) revert UnknownHistory();
        uint64 expiry = m.effectiveFinancialExpiry(wallet);
        return expiry == 0 || until < expiry;
    }

    struct WalletClock {
        uint64 since;
        uint64 segment;
        uint64 creditedAtStart;
    }
    struct HandoffSegment { address wallet; uint64 from; uint64 until; }
    uint64 private clockCount;
    mapping(uint64 => WalletClock) public walletClocks;
    mapping(uint64 => HandoffSegment) public handoffSegments;
    error FinancialHistoryNeeded(address wallet, uint64 through);

    /// A predecessor may accrue confirmed debt independently of the current wallet's observations.
    function openingHorizon(address wallet) external view returns (uint64) {
        ITimeMembership m = ITimeMembership(membership);
        if (walletClocks[m.financialClock(wallet)].segment != 0) return 0;
        return ITimeExposure(address(journal)).observationTimestamp(wallet);
    }

    /// @dev Keep at most one unsettled predecessor. The transfer timestamp is fixed even
    /// when the remote chain proves it several days later.
    function startClock(address previous, uint64 previousClock, address replacement)
        external onlyMembership returns (uint64 id, uint64 baseline) {
        IGovernanceExposureJournal source = journal;
        address registry = installedRegistry;
        uint64 now_ = uint64(block.timestamp);
        uint64 segment;
        uint64 credited;
        if (previous != address(0)) {
            WalletClock memory clock = walletClocks[previousClock];
            uint64 remaining = _remaining(source, registry, clock);
            uint64 horizon = _horizon(source, previous);
            uint64 since = _starts[previous][_starts[previous].length - 1];
            if (since < clock.since) since = clock.since;
            if (horizon < since) horizon = since;
            uint64 lag = _uncovered(source, registry, previous, horizon, now_);
            if (remaining != 0) {
                HandoffSegment memory prior = handoffSegments[clock.segment];
                if (lag != 0) revert FinancialHistoryNeeded(prior.wallet, prior.until);
                segment = clock.segment;
                credited = _segmentCredit(source, registry, segment);
            } else if (lag != 0) {
                segment = clockCount + 1;
                handoffSegments[segment] = HandoffSegment(previous, horizon, now_);
            }
        }
        if (segment == 0 && _horizon(source, replacement) >= now_) {
            (,,, baseline) = source.snapshot(replacement);
            return (0, baseline);
        }
        id = ++clockCount;
        walletClocks[id] = WalletClock(now_, segment, credited);
    }

    function _horizon(IGovernanceExposureJournal source, address wallet) private view returns (uint64) {
        return ITimeExposure(address(source)).financialHorizon(wallet);
    }

    function _uncovered(IGovernanceExposureJournal source, address registry, address wallet, uint64 from, uint64 until)
        private view returns (uint64)
    {
        return from < until ? _financialHistory(source, registry, wallet, 0, from, until, 2) : 0;
    }

    function _remaining(IGovernanceExposureJournal source, address registry, WalletClock memory clock)
        private view returns (uint64)
    {
        if (clock.segment == 0) return 0;
        HandoffSegment memory s = handoffSegments[clock.segment];
        uint64 horizon = _horizon(source, s.wallet);
        if (horizon < s.from) horizon = s.from;
        return _uncovered(source, registry, s.wallet, horizon, s.until);
    }

    function _segmentCredit(IGovernanceExposureJournal source, address registry, uint64 segment)
        private view returns (uint64)
    {
        HandoffSegment memory s = handoffSegments[segment];
        uint64 amount = source.insufficientAtTime(s.wallet, s.until) - source.insufficientAtTime(s.wallet, s.from);
        if (amount == 0) return 0;
        return amount - _financialHistory(source, registry, s.wallet, 0, s.from, s.until, 0);
    }

    function _credit(IGovernanceExposureJournal source, address registry, WalletClock memory clock)
        private view returns (uint64)
    {
        if (clock.segment == 0) return 0;
        return _segmentCredit(source, registry, clock.segment) - clock.creditedAtStart;
    }

    /// @dev Both the predecessor and current wallet are charged at economic time.
    /// Late proofs of a period covered by a registry pause remain exempt.
    function virtualCounter(address wallet, uint64 id, uint64 raw) external view returns (uint64) {
        WalletClock memory clock = walletClocks[id];
        uint64 own = raw - journal.insufficientAtTime(wallet, clock.since);
        if (own != 0) own -= _financialHistory(journal, installedRegistry, wallet, 0, clock.since, uint64(block.timestamp), 0);
        return own + _credit(journal, installedRegistry, clock);
    }

    /// 0 ineligible, 1 recheck at opening, 2 valid through preparation.
    function openingCoverage(uint256 seat, address wallet, uint256 end, bool remote) external view returns (uint8) {
        GovernanceMembership m = GovernanceMembership(membership);
        uint256 until;
        if (!remote) {
            // The native counter can grow by at most one second per second since the last observation.
            GovernanceMembership.Qualification memory q = m.account(wallet);
            until = uint256(q.checkedAt) + 7 days - q.used;
        }
        if (until <= end) {
            uint64 used = m.toleranceUsed(wallet);
            if (used >= 7 days) return 0;
            uint256 horizon = block.timestamp;
            if (remote) {
                // A stored observation also covers wallets that change delegation between pages.
                horizon = m.openingHorizon(wallet);
            }
            until = horizon == 0 ? 0 : horizon + 7 days - used;
        }
        uint64 activeUntil = m.activityUntil(seat);
        if (activeUntil <= block.timestamp) return 0;
        if (until > activeUntil) until = activeUntil;
        return until > end ? 2 : 1;
    }

    function financialExempt(uint256 seat) external view returns (bool) {
        if (seat == 1) return true;
        IRegistrySourceAvailability history = IRegistrySourceAvailability(installedRegistry);
        if (installedRegistry == address(0)) return false;
        uint256 count = history.sourceAvailabilityCount();
        if (count == 0) return false;
        (uint64 from, uint64 until) = _pauseAt(history, count - 1);
        GovernanceMembership m = GovernanceMembership(membership);
        (address wallet,,uint64 admitted,,,,,) = m.seats(seat);
        if (admitted > from || (until != 0 && block.timestamp >= until)) return false;
        uint64 expiry = _financialEnd(m, wallet);
        return expiry == 0 || expiry > block.timestamp;
    }

    function _financialEnd(GovernanceMembership m, address wallet) private view returns (uint64) {
        GovernanceMembership.Qualification memory q = m.account(wallet);
        return financialExpiry(wallet, q.insufficientSeen + 7 days - q.used, q.checkedAt,
            uint64(block.timestamp), m.financialClock(wallet));
    }

    function effectiveExpiry(address wallet) external view returns (uint64 expiry) {
        GovernanceMembership m = GovernanceMembership(membership);
        uint256 id = m.memberSeat(wallet);
        if (id <= 1) return 0;
        (,,,,uint64 excluded,,,bool active) = m.seats(id);
        if (!active) return excluded;
        if (IAttendanceGovernance(governor).missedVotesForSeat(id) >= 5) {
            expiry = IAttendanceGovernance(governor).fifthMissedAt(id);
        }
        uint64 inactiveAt = m.activityUntil(id);
        if (block.timestamp >= inactiveAt && (expiry == 0 || inactiveAt < expiry)) expiry = inactiveAt;
        uint64 financialAt = _financialEnd(m, wallet);
        if (financialAt != 0 && (expiry == 0 || financialAt < expiry)) expiry = financialAt;
    }

    function financialExpiry(address wallet, uint64 target, uint64 from, uint64 until, uint64 id)
        public view returns (uint64)
    {
        if (id != 0) {
            WalletClock memory clock = walletClocks[id];
            target = _rawTarget(journal, installedRegistry, wallet, clock, target);
            if (target == 0) return clock.since;
            from = clock.since;
        }
        return _financialHistory(journal, installedRegistry, wallet, target, from, until, 1);
    }

    function _rawTarget(IGovernanceExposureJournal source, address registry, address wallet, WalletClock memory clock, uint64 target)
        private view returns (uint64)
    {
        if (clock.since == 0) return target;
        uint64 credit = _credit(source, registry, clock);
        if (credit >= target) return 0;
        return target - credit + source.insufficientAtTime(wallet, clock.since);
    }

    /// @dev The third attested observation fixes the recharge date. An uncertain
    /// predecessor can only be released when even its maximum charge leaves the seat eligible.
    function rechargeClock(address wallet, uint64 id, uint64 used, uint64 milestone)
        external onlyMembership returns (bool, uint64 next, uint64 afterMilestone) {
        IGovernanceExposureJournal source = journal;
        address registry = installedRegistry;
        WalletClock memory clock = walletClocks[id];
        uint64 horizon = _horizon(source, wallet);
        if (horizon < milestone) return (false, id, used);
        (,,, uint64 current) = source.snapshot(wallet);
        uint64 atMilestone = source.insufficientAtTime(wallet, milestone);
        afterMilestone = current - atMilestone;
        if (afterMilestone != 0) {
            afterMilestone -= _financialHistory(source, registry, wallet, 0, milestone, uint64(block.timestamp), 0);
        }
        uint64 before = used > afterMilestone ? used - afterMilestone : 0;
        if (uint256(before) + _remaining(source, registry, clock) >= 7 days) return (false, id, used);
        if (horizon < block.timestamp || milestone < block.timestamp) {
            next = ++clockCount;
            walletClocks[next].since = milestone;
        }
        return (true, next, afterMilestone);
    }

    function _requireCoverage(IGovernanceExposureJournal source, address registry, address wallet, uint64 target,
        uint64 id, uint64 from, uint64 until) private view {
        WalletClock memory clock = walletClocks[id];
        uint64 extra = _remaining(source, registry, clock);
        uint64 horizon = _horizon(source, wallet);
        if (horizon < until) {
            uint256 period = _timePeriod(wallet, until + 1);
            uint64 since = _starts[wallet][period - 1];
            if (since < clock.since) since = clock.since;
            if (horizon < since) horizon = since;
            extra += _uncovered(source, registry, wallet, horizon, until);
        }
        if (extra == 0) return;
        uint64 rawLimit = _rawTarget(source, registry, wallet, clock, target);
        uint64 known = source.insufficientAtTime(wallet, until);
        uint64 exempt = _financialHistory(source, registry, wallet, 0, clock.since == 0 ? from : clock.since, until, 0);
        if (uint256(known) + extra >= uint256(rawLimit) + exempt) {
            if (_remaining(source, registry, clock) != 0) {
                HandoffSegment memory prior = handoffSegments[clock.segment];
                revert FinancialHistoryNeeded(prior.wallet, prior.until);
            }
            revert FinancialHistoryNeeded(wallet, until);
        }
    }

    /// @dev Membership supplies its immutable journal and its installed registry. A zero
    /// registry is the bootstrap state before any financial exemption can exist.
    function financialHistory(IGovernanceExposureJournal source, address registry, address wallet,
        uint64 target, uint64 from, uint64 until, uint8 mode)
        external view onlyMembership returns (uint64)
    {
        return _financialHistory(source, registry, wallet, target, from, until, mode);
    }

    function _financialHistory(IGovernanceExposureJournal source, address registry, address wallet,
        uint64 target, uint64 from, uint64 until, uint8 mode) private view returns (uint64 result)
    {
        if (mode == 2) result = until - from;
        if (mode == 1) result = source.insufficiencyReachedAt(wallet, target);
        if (registry == address(0)) return result;
        IRegistrySourceAvailability history = IRegistrySourceAvailability(registry);
        uint256 count = history.sourceAvailabilityCount();
        uint256 lo;
        uint256 hi = count;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            (, uint64 end) = _pauseAt(history, mid);
            if (end != 0 && end <= from) lo = mid + 1;
            else hi = mid;
        }
        uint64 coveredUntil;
        for (uint256 i = lo; i < count; ++i) {
            (uint64 pauseFrom, uint64 pauseUntil) = _pauseAt(history, i);
            if (pauseFrom >= until) break;
            uint64 start = pauseFrom > from ? pauseFrom : from;
            if (start < coveredUntil) start = coveredUntil;
            uint64 end = pauseUntil == 0 || pauseUntil > until ? until : pauseUntil;
            if (end <= start) continue;
            if (mode == 1 && result != 0 && result <= start) return result;
            coveredUntil = end;
            if (mode == 2) {
                result -= end - start;
                continue;
            }
            uint64 exempt = source.insufficientAtTime(wallet, end) - source.insufficientAtTime(wallet, start);
            if (mode == 1) {
                target += exempt;
                result = source.insufficiencyReachedAt(wallet, target);
            } else {
                result += exempt;
            }
        }
    }

    function _pauseAt(IRegistrySourceAvailability history, uint256 index) private view returns (uint64 start, uint64 end) {
        (uint64 from, uint64 reopened) = history.sourceAvailabilityPeriods(index);
        return (from, reopened == 0 ? 0 : reopened + 21 days);
    }
    struct SeatBinding {
        address wallet;
        uint64 fromRevision;
        uint64 untilRevision;
        uint64 untilTimestamp;
        uint64 epoch;
    }

    struct BudgetCheckpoint {
        uint64 atRevision;
        uint64 atTimestamp;
        uint64 targetCounter;
        uint64 epoch;
        uint64 financialClock;
    }
    mapping(uint256 => SeatBinding[]) private _seatBindings;
    mapping(address => BudgetCheckpoint[]) private _budgets;

    function configure(address governor_, address registry_) external onlyMembership {
        governor = governor_;
        installedRegistry = registry_;
    }

    function bindSeat(uint256 seat, address wallet, uint64 revision_, uint64 epoch) external onlyMembership {
        _seatBindings[seat].push(SeatBinding(wallet, revision_, 0, 0, epoch));
    }
    function closeBinding(uint256 seat, uint64 revision_) external onlyMembership {
        SeatBinding[] storage bindings = _seatBindings[seat];
        bindings[bindings.length - 1].untilRevision = revision_;
    }
    function setSeatExpiry(uint256 seat, uint64 expiry) external onlyMembership {
        SeatBinding[] storage bindings = _seatBindings[seat];
        bindings[bindings.length - 1].untilTimestamp = expiry;
    }
    function writeBudget(address wallet, uint64 epoch, uint64 checkedAt, uint64 target, uint64 revision_, uint64 clock, bool newBinding)
        external onlyMembership returns (bool) {
        BudgetCheckpoint[] storage list = _budgets[wallet];
        if (!newBinding && list.length != 0 && list[list.length - 1].targetCounter == target && list[list.length - 1].epoch == epoch && list[list.length - 1].financialClock == clock) return false;
        list.push(BudgetCheckpoint(revision_, checkedAt, target, epoch, clock));
        _revisions.push(RevisionTime(uint64(block.timestamp), revision_));
        return true;
    }
    function eligibleAtSnapshot(uint256 id, uint64 atRevision, uint64 atTimestamp, uint64 closedOrder)
        external view returns (bool)
    {
        (address wallet,) = _eligibleBinding(id, atRevision, atTimestamp, closedOrder, 0);
        return wallet != address(0);
    }

    function eligibleBinding(uint256 id, uint64 atRevision, uint64 atTimestamp, uint64 closedOrder)
        external view returns (address, uint64) {
        return _eligibleBinding(id, atRevision, atTimestamp, closedOrder, 0);
    }

    function _eligibleBinding(uint256 id, uint64 atRevision, uint64 atTimestamp, uint64 closedOrder, uint64 requiredEpoch)
        private view returns (address, uint64)
    {
        SeatBinding[] storage bindings = _seatBindings[id];
        uint256 lo = _bindingIndex(bindings, atRevision);
        if (lo == 0) return (address(0), 0);
        unchecked { --lo; }
        SeatBinding storage binding = bindings[lo];
        if (requiredEpoch != 0 && binding.epoch != requiredEpoch) return (address(0), 0);
        if (id == 1) return binding.untilRevision == 0 || binding.untilRevision > atRevision
            ? (binding.wallet, binding.epoch) : (address(0), 0);
        if (
            (binding.untilRevision != 0 && binding.untilRevision <= atRevision)
                || (binding.untilTimestamp != 0 && binding.untilTimestamp <= atTimestamp)
                || (closedOrder != 0 && IAttendanceGovernance(governor).missedVotesForEpoch(id, binding.epoch, closedOrder) >= 5)
        ) return (address(0), 0);
        BudgetCheckpoint[] storage list = _budgets[binding.wallet];
        lo = 0;
        uint256 hi = list.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (list[mid].atRevision <= atRevision) lo = mid + 1;
            else hi = mid;
        }
        if (lo == 0 || list[lo - 1].epoch != binding.epoch) return (address(0), 0);
        BudgetCheckpoint storage budget = list[lo - 1];
        IGovernanceExposureJournal exposure = journal;
        address registry = installedRegistry;
        uint64 target = budget.targetCounter;
        uint64 since = budget.atTimestamp;
        if (budget.financialClock != 0) {
            WalletClock memory clock = walletClocks[budget.financialClock];
            since = clock.since;
            target = _rawTarget(exposure, registry, binding.wallet, clock, target);
            if (target == 0) return (address(0), 0);
        }
        uint64 expiry = _financialHistory(exposure, registry, binding.wallet, target, since, atTimestamp, 1);
        if (expiry != 0 && expiry <= atTimestamp) return (address(0), 0);
        if (requiredEpoch != 0) {
            _requireCoverage(exposure, registry, binding.wallet, budget.targetCounter,
                budget.financialClock, budget.atTimestamp, atTimestamp);
        }
        return (binding.wallet, binding.epoch);
    }

    /// @dev The opening snapshot already proved the same mandate eligible. Rotation requires
    /// a still-eligible seat, and a mandate that exhausts tolerance must end before recharging.
    function attendanceGroupAtClose(uint256 seat, uint64 epoch, uint64 revision_, uint64 until, uint64 closedOrder)
        external view returns (uint64) {
        (address wallet,) = _eligibleBinding(seat, revision_, until, closedOrder, epoch);
        return wallet == address(0) ? 0 : ITimeMembership(membership).attendanceGroup(seat, epoch);
    }

    function walletAtSnapshot(uint256 id, uint64 atRevision) external view returns (address) {
        (address wallet,) = bindingAtSnapshot(id, atRevision);
        return wallet;
    }

    function bindingAtSnapshot(uint256 id, uint64 atRevision) public view returns (address, uint64) {
        SeatBinding[] storage list = _seatBindings[id];
        uint256 lo = _bindingIndex(list, atRevision);
        if (lo == 0) return (address(0), 0);
        unchecked { --lo; }
        SeatBinding storage binding = list[lo];
        return (binding.wallet, binding.epoch);
    }

    function _bindingIndex(SeatBinding[] storage bindings, uint64 revision_) private view returns (uint256 lo) {
        uint256 hi = bindings.length;
        // lo <= hi, and mid < hi on every iteration.
        unchecked {
            while (lo < hi) {
                uint256 mid = lo + (hi - lo) / 2;
                if (bindings[mid].fromRevision <= revision_) lo = mid + 1;
                else hi = mid;
            }
        }
    }

}

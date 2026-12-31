// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {HedgeQueueAccounting} from "./HedgeQueueAccounting.sol";
import {GovernanceCapitalSnapshotBuilder} from "./GovernanceCapitalSnapshotBuilder.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import {GovernanceTypes} from "./GovernanceTypes.sol";
import {IGovernancePositionSource, IPoolCatalogue} from "./interfaces/IGovernanceIntegration.sol";
import {GovernanceCrossChainTypes as CrossChain} from "./multichain/GovernanceCrossChainTypes.sol";

interface ICatalogueGovernanceBinding {
    function governance() external view returns (address);
    function founder() external view returns (address);
}

interface ICompanySourceBinding {
    function companyInstalled(address vault) external view returns (bool);
}
interface IMultichainExposureHub {
    function localJournal()external view returns(address);
    function chainCount()external view returns(uint256);
    function snapshot(address)external view returns(uint256,bool,uint64,uint64);
    function votingRevision()external view returns(uint64);
    function votingCapitalAt(address,uint64,uint64)external view returns(uint256,bool);
    function insufficiencyReachedAt(address,uint64)external view returns(uint64);
    function insufficientAtTime(address,uint64)external view returns(uint64);
    function snapshotTime()external view returns(uint64);
    function snapshotValid(uint64)external view returns(bool);
    function observationTimestamp(address)external view returns(uint64);
    function financialHorizon(address)external view returns(uint64);
    function refreshAt(address,uint64,uint256)external returns(bool);
}

/// @notice Intrinsic share/credited-capital journal and short-lived NET USD NAV
/// observations. It proves sampled J0/J7/J14 eligibility, never continuous prices.
/// @dev Withdraw hooks make no external calls and do constant work. A quote is
/// carried at most thirty minutes; zero shares are known without any oracle.
contract GovernanceExposureJournal is ReentrancyGuard, HedgeQueueAccounting {
    function _isQueueSource(address vault) internal view override returns (bool) { return isSource[vault]; }
    GovernanceCapitalSnapshotBuilder public immutable capitalSnapshotBuilder = new GovernanceCapitalSnapshotBuilder();
    uint256 private constant UNIT = 1e27;
    uint64 public constant QUOTE_LIFE = 30 minutes;
    // Two confirmed low observations may span the six-hour cycle plus scheduling
    // drift. This does not extend the validity of a price or a voting checkpoint.
    uint64 private constant LOW_SAMPLE_GAP = 7 hours;
    uint256 public constant REFRESH_BATCH = 16;
    address public immutable bootstrap;
    IPoolCatalogue public catalogue;
    bool public installationSealed;
    IMultichainExposureHub public multichainHub;
    mapping(address => bool) public isSource;
    address[] public sources;

    struct Holding {
        uint256 shares;
        uint256 credited;
        uint256 price;
        uint256 contribution;
        uint64 expires;
    }

    struct Capital {
        uint256 credited;
        uint256 nonzero;
        uint256 value;
        uint64 validUntil;
        uint64 generation;
        uint64 lowSince;
        uint64 lowUntil;
        uint64 lowSeconds;
        uint64 revision;
        bool valid;
        bool low;
        uint64 zeroSeconds;
        uint64 zeroSince;
    }

    struct RefreshRound {
        uint256 cursor;
        uint256 value;
        uint64 revision;
        uint64 expires;
        bool valid;
        uint64 version;
    }

    struct Quote {
        uint256 price;
        uint256 contribution;
        uint64 expires;
        uint64 version;
    }
    // Two bounded buffers: a partial round never changes a committed holding.
    mapping(address => mapping(address => mapping(uint8 => Quote))) private _quotes;
    mapping(address => uint8) private _quoteSlot;
    mapping(address => uint64) private _roundVersion;
    mapping(address => uint64) private _committedVersion;
    mapping(address => mapping(address => uint64)) private _holdingVersion;
    mapping(address => Capital) private _capital;
    struct VotingCapital { uint256 matured; uint256 target; uint64 milestoneAt; uint8 stage; }
    struct VotingCheckpoint { uint64 revision; uint64 expires; uint128 matured; uint128 value; bool valid; }
    uint64 private _votingRevision;
    mapping(address => VotingCapital) public votingCapital;
    mapping(address => VotingCheckpoint[]) private _votingHistory;
    struct ExposureHistory {
        uint64 timestamp;
        uint64 expires;
        CrossChain.Exposure observation;
    }
    mapping(address => ExposureHistory[]) private _exposureHistory;
    mapping(address => uint256) private _votingValue;
    mapping(address => mapping(address => uint256)) private _votingPrice;
    mapping(address => mapping(address => uint256)) private _votingContribution;
    mapping(address => mapping(address => mapping(uint8 => uint256))) private _floorQuote;
    mapping(address => mapping(address => Holding)) public holdings;
    mapping(address => address[]) private _walletSources;
    mapping(address => mapping(address => bool)) private _seen;
    mapping(address => RefreshRound) public refreshRound;

    struct LowSegment {
        uint64 fromCounter;
        uint64 toCounter;
        uint64 fromAt;
        uint64 untilAt;
    }
    mapping(address => LowSegment[]) private _lowSegments;

    error Unauthorized();
    error InvalidSource();
    error AlreadySealed();
    event SourceAdded(address indexed source, bytes32 indexed instanceId);
    event ExposureRecorded(
        address indexed source, address indexed wallet, uint256 shares, uint256 creditedUsdE8, uint64 generation
    );
    event QuoteRefreshed(address indexed wallet, uint256 valueUsdE8, bool valid, uint64 expires);
    event InstallationSealed(address indexed catalogue);

    // The sealed catalogue's immutable founder is the company Safe, not seat 1.
    // Only future financial snapshots use a newly effective threshold.
    uint16 private _baseQuorumBps = 4000;
    uint16 private _announcedQuorumBps;
    uint64 private _quorumEffectiveAt;
    uint64 private _quorumChangeId;
    error InvalidSensitiveQuorum();
    error InvalidQuorumChange();
    event SensitiveQuorumScheduled(uint64 indexed changeId, uint16 currentBps, uint16 nextBps, uint64 effectiveAt);
    event SensitiveQuorumCancelled(uint64 indexed changeId);

    modifier onlyCompanySafe() {
        if (!installationSealed || msg.sender != ICatalogueGovernanceBinding(address(catalogue)).founder()) {
            revert Unauthorized();
        }
        _;
    }

    function sensitiveQuorumBps() public view returns (uint16) {
        return _quorumEffectiveAt != 0 && block.timestamp >= _quorumEffectiveAt
            ? _announcedQuorumBps : _baseQuorumBps;
    }

    function sensitiveQuorumPolicy() external view returns (
        uint16 currentBps, uint16 pendingBps, uint64 effectiveAt, uint64 changeId
    ) {
        currentBps = sensitiveQuorumBps();
        if (block.timestamp < _quorumEffectiveAt) {
            return (currentBps, _announcedQuorumBps, _quorumEffectiveAt, _quorumChangeId);
        }
    }

    function scheduleSensitiveQuorum(uint16 nextBps) external onlyCompanySafe {
        if (block.timestamp < _quorumEffectiveAt) revert InvalidQuorumChange();
        uint16 current = sensitiveQuorumBps();
        if (nextBps < 3300 || nextBps > 5000 || nextBps == current) revert InvalidSensitiveQuorum();
        _baseQuorumBps = current;
        _announcedQuorumBps = nextBps;
        _quorumEffectiveAt = uint64(block.timestamp) + 7 days;
        emit SensitiveQuorumScheduled(++_quorumChangeId, current, nextBps, _quorumEffectiveAt);
    }

    function cancelSensitiveQuorum(uint64 changeId) external onlyCompanySafe {
        if (changeId != _quorumChangeId || block.timestamp >= _quorumEffectiveAt) revert InvalidQuorumChange();
        delete _quorumEffectiveAt;
        delete _announcedQuorumBps;
        emit SensitiveQuorumCancelled(changeId);
    }

    constructor(address bootstrap_) {
        require(bootstrap_ != address(0));
        bootstrap = bootstrap_;
    }

    function configureCatalogue(IPoolCatalogue catalogue_) external {
        if (
            msg.sender != bootstrap || installationSealed || address(catalogue) != address(0)
                || address(catalogue_).code.length == 0
        ) revert Unauthorized();
        catalogue = catalogue_;
    }

    function configureMultichainHub(IMultichainExposureHub hub)external{
        if(msg.sender!=bootstrap||installationSealed||address(multichainHub)!=address(0)
            ||address(hub).code.length==0||hub.localJournal()!=address(this))revert Unauthorized();
        multichainHub=hub;
    }
    function _multichain()private view returns(bool){return address(multichainHub)!=address(0)&&multichainHub.chainCount()!=0;}
    function votingRevision()external view returns(uint64){if(_multichain())_hubRead();return _votingRevision;}
    function nativeVotingRevision()external view returns(uint64){return _votingRevision;}
    function snapshotTime()external view returns(uint64){if(_multichain())_hubRead();return uint64(block.timestamp);}
    function snapshotValid(uint64)external view returns(bool){if(_multichain())_hubRead();return true;}
    function observationTimestamp(address)external view returns(uint64){if(_multichain())_hubRead();return 0;}
    function financialHorizon(address)external view returns(uint64){if(_multichain())_hubRead();return uint64(block.timestamp);}

    /// @dev Fixed configured read-only target; only explicit financial facade
    /// selectors reach this function. No target/selector is supplied by callers.
    function _hubRead()private view{
        address target=address(multichainHub);
        assembly("memory-safe"){
            let p:=mload(0x40)
            calldatacopy(p,0,calldatasize())
            let ok:=staticcall(gas(),target,p,calldatasize(),0,0)
            let n:=returndatasize()
            if gt(n,128){revert(0,0)}
            returndatacopy(p,0,n)
            if iszero(ok){revert(p,n)}
            return(p,n)
        }
    }

    function addSource(address source, bytes32 instanceId) external {
        if (isSource[source] || source.code.length == 0) revert InvalidSource();
        if (!installationSealed && instanceId==bytes32(0)) {
            if (
                (msg.sender != bootstrap && msg.sender != ICatalogueGovernanceBinding(address(catalogue)).governance())

            ) revert Unauthorized();
        } else {
            address governor = ICatalogueGovernanceBinding(address(catalogue)).governance();
            if (instanceId == bytes32(0)) {
                if (msg.sender != governor || !ICompanySourceBinding(governor).companyInstalled(source)) {
                    revert Unauthorized();
                }
            } else {
                GovernanceTypes.InstanceAuthorization memory a = catalogue.authorization(instanceId);
                if (a.state != GovernanceTypes.InstanceState.Activated || a.vault != source) revert Unauthorized();
            }
        }
        if (IGovernancePositionSource(source).governanceExposureJournal() != address(this)) revert InvalidSource();
        isSource[source] = true;
        sources.push(source);
        emit SourceAdded(source, instanceId);
    }

    function sealInstallation() external {
        if (msg.sender != bootstrap || installationSealed || sources.length == 0 || address(catalogue) == address(0)) {
            revert Unauthorized();
        }
        installationSealed = true;
        emit InstallationSealed(address(catalogue));
    }

    /// @notice Mandatory after each real investment/withdrawal/emergency recovery.
    /// @dev USD is 1e8. No external call, pause, oracle or membership dependency.
    function recordExposure(address wallet, uint256 sharesAfter, uint256 creditedUsdE8, bool withdrawal)
        external
        nonReentrant
    {
        if (!isSource[msg.sender] || wallet == address(0)) revert Unauthorized();
        Capital storage a = _capital[wallet];
        Holding storage h = holdings[wallet][msg.sender];
        _accrue(wallet, a);
        uint64 committed = _committedVersion[wallet];
        if (_holdingVersion[wallet][msg.sender] != committed) {
            Quote storage q = _quotes[wallet][msg.sender][_quoteSlot[wallet]];
            h.price = q.version == committed ? q.price : 0;
            h.expires = q.version == committed ? q.expires : 0;
            h.contribution = q.version == committed ? q.contribution : 0;
            _votingPrice[wallet][msg.sender] = q.version == committed ? _floorQuote[wallet][msg.sender][_quoteSlot[wallet]] : 0;
            _votingContribution[wallet][msg.sender] = h.contribution;
            _holdingVersion[wallet][msg.sender] = committed;
        }
        if (!_seen[wallet][msg.sender]) {
            _seen[wallet][msg.sender] = true;
            _walletSources[wallet].push(msg.sender);
        }
        a.credited = a.credited - h.credited + creditedUsdE8;
        if (h.shares == 0 && sharesAfter != 0) ++a.nonzero;
        if (h.shares != 0 && sharesAfter == 0) --a.nonzero;
        // Keep the last complete aggregate usable only while every constituent
        // quote remains fresh. Rounding UP prevents false low classifications.
        uint256 oldValue = h.contribution;
        uint256 newValue = Math.mulDiv(sharesAfter, h.price, UNIT, Math.Rounding.Up);
        uint256 lower = Math.mulDiv(sharesAfter, _votingPrice[wallet][msg.sender], UNIT);
        uint256 oldLower = _votingContribution[wallet][msg.sender];
        if (_votingValue[wallet] >= oldLower) _votingValue[wallet] = _votingValue[wallet] - oldLower + lower;
        else a.valid = false;
        _votingContribution[wallet][msg.sender] = lower;
        if (a.value >= oldValue) a.value = a.value - oldValue + newValue;
        else a.valid = false;
        if (sharesAfter != 0 && (h.expires < block.timestamp || h.price == 0)) a.valid = false;
        h.shares = sharesAfter;
        h.credited = creditedUsdE8;
        h.contribution = newValue;
        if (withdrawal && a.credited < 500e8) ++a.generation;
        ++a.revision;
        delete refreshRound[wallet];
        _mode(a);
        VotingCapital storage voting = votingCapital[wallet];
        // Removing principal never transfers its age to the receiving wallet.
        voting.matured = Math.min(voting.matured, a.credited);
        voting.target = Math.min(voting.target, a.credited);
        _writeVoting(wallet, a);
        emit ExposureRecorded(msg.sender, wallet, sharesAfter, creditedUsdE8, a.generation);
    }

    /// @notice Refresh at most sixteen source positions; repeat when cursor!=0.
    /// A partial page never certifies an incomplete aggregate or earns a milestone.
    function refresh(address wallet) external nonReentrant {
        Capital storage a = _capital[wallet];
        RefreshRound storage r = refreshRound[wallet];
        if (r.cursor == 0 || r.revision != a.revision) {
            r.cursor = 0;
            r.value = 0;
            r.expires = type(uint64).max;
            r.valid = true;
            r.revision = a.revision;
            r.version = ++_roundVersion[wallet];
        }
        address[] storage list = _walletSources[wallet];
        uint256 end = Math.min(r.cursor + REFRESH_BATCH, list.length);
        for (uint256 i = r.cursor; i < end; ++i) {
            Holding storage h = holdings[wallet][list[i]];
            if (h.shares == 0) continue;
            IGovernancePositionSource s = IGovernancePositionSource(list[i]);
            try s.checkpointAccountingBusy() returns (bool busy) {
                if (busy) {
                    r.valid = false;
                    continue;
                }
            } catch {
                r.valid = false;
                continue;
            }
            // Refresh is best effort; a failed cache update cannot fabricate NAV.
            try s.rangeManager() returns (address range) {
                (bool ignored,) = range.call(abi.encodeWithSignature("refreshPriceCache()"));
                ignored;
            } catch {}
            try s.getCurrentPortfolioValue() returns (uint256 nav) {
                try s.totalShares() returns (uint256 total) {
                    if (total == 0 || h.shares > total) {
                        r.valid = false;
                        continue;
                    }
                    Quote storage q = _quotes[wallet][list[i]][1 - _quoteSlot[wallet]];
                    q.price = Math.mulDiv(nav, UNIT, total, Math.Rounding.Up);
                    _floorQuote[wallet][list[i]][1 - _quoteSlot[wallet]] = Math.mulDiv(nav, UNIT, total);
                    q.expires = uint64(block.timestamp) + QUOTE_LIFE;
                    q.version = r.version;
                    // The complete observation is rounded DOWN independently.
                    r.value += Math.mulDiv(nav, h.shares, total);
                    q.contribution = Math.mulDiv(nav, h.shares, total);
                    r.expires = uint64(Math.min(r.expires, q.expires));
                } catch {
                    r.valid = false;
                }
            } catch {
                r.valid = false;
            }
        }
        r.cursor = end;
        if (end != list.length) {
            // Keep the previous complete quote and its original expiry. Starting
            // a public page must not pause a known insufficiency interval.
            return;
        }
        // Only a *complete*, fresh second low mark can confirm the gap. A holding
        // change settles the previous interval in recordExposure and resets _mode.
        // Partial pages neither restart the clock nor extend a stale quotation.
        if (a.nonzero != 0 && a.low && r.valid && r.expires >= block.timestamp && r.value < 450e8
            && block.timestamp <= uint256(a.validUntil) + LOW_SAMPLE_GAP - QUOTE_LIFE) {
            a.lowUntil = uint64(block.timestamp);
        }
        _accrue(wallet, a);
        a.value = r.value;
        a.validUntil = r.expires;
        a.valid = r.valid && r.expires >= block.timestamp;
        _votingValue[wallet] = r.value;
        _quoteSlot[wallet] = 1 - _quoteSlot[wallet];
        _committedVersion[wallet] = r.version;
        delete refreshRound[wallet];
        _mode(a);
        _observeVoting(wallet, a);
        _writeVoting(wallet, a);
        emit QuoteRefreshed(wallet, a.value, a.valid || a.nonzero == 0, a.validUntil);
        if(_multichain())multichainHub.refreshAt(wallet,multichainHub.snapshotTime(),16);
    }

    /// @notice A fixed target is sampled at J0/J7/J14. Later increases wait for
    /// their own cycle; they cannot inherit an earlier deposit's age. No loop
    /// over lots is added to withdrawals, and invalid quotes earn no milestone.
    function _observeVoting(address wallet, Capital storage a) private {
        if (!a.valid || block.timestamp > a.validUntil) return;
        VotingCapital storage v = votingCapital[wallet];
        uint256 amount = Math.min(a.credited, _votingValue[wallet]);
        if (v.stage == 0) {
            if (amount <= v.matured) return;
            v.target = amount; v.stage = 1; v.milestoneAt = uint64(block.timestamp);
        } else if (block.timestamp >= uint256(v.milestoneAt) + 7 days) {
            v.target = Math.min(v.target, amount);
            v.milestoneAt = uint64(block.timestamp);
            if (++v.stage == 3) {
                v.matured = Math.max(v.matured, v.target);
                v.stage = 0;
                if (amount > v.matured) { v.target = amount; v.stage = 1; }
            }
        }
    }
    function _writeVoting(address wallet, Capital storage a) private {
        _votingHistory[wallet].push(VotingCheckpoint(++_votingRevision,
            a.nonzero == 0 ? type(uint64).max : a.validUntil,
            uint128(Math.min(votingCapital[wallet].matured, type(uint128).max)), uint128(Math.min(_votingValue[wallet], type(uint128).max)), a.nonzero == 0 || a.valid));
        _exposureHistory[wallet].push(ExposureHistory(uint64(block.timestamp),
            a.nonzero==0?type(uint64).max:a.validUntil,
            CrossChain.Exposure(uint64(block.timestamp),a.revision,a.generation,a.credited,
                a.nonzero==0?0:a.value,Math.min(votingCapital[wallet].matured,_votingValue[wallet]),a.nonzero==0||a.valid,a.zeroSeconds)));
    }

    /// @notice Frozen local history for a common Unix boundary. A later quote
    /// or withdrawal cannot change it. An expired quote is unknown, not zero.
    function historicalExposure(address wallet,uint64 timestamp) external view returns(CrossChain.Exposure memory x){
        require(timestamp!=0&&timestamp<=block.timestamp);
        ExposureHistory[] storage history=_exposureHistory[wallet];
        uint256 lo;uint256 hi=history.length;
        while(lo<hi){uint256 mid=(lo+hi)/2;if(history[mid].timestamp<=timestamp)lo=mid+1;else hi=mid;}
        if(lo==0)return CrossChain.Exposure(timestamp,0,0,0,0,0,true,timestamp);
        ExposureHistory storage c=history[lo-1];x=c.observation;x.checkpointTime=timestamp;x.valid=x.valid&&timestamp<=c.expires;
        if(x.valid&&c.expires==type(uint64).max)x.zeroSeconds+=timestamp-c.timestamp;
    }

    function exposureRevision(address wallet)external view returns(uint64){return _capital[wallet].revision;}
    function votingCapitalAt(address wallet,uint64 cutoff,uint64 timestamp)external view returns(uint256,bool){
        if(_multichain())_hubRead();
        return _nativeVotingCapitalAt(wallet,cutoff,timestamp);
    }
    function nativeVotingCapitalAt(address wallet,uint64 cutoff,uint64 timestamp)external view returns(uint256,bool){return _nativeVotingCapitalAt(wallet,cutoff,timestamp);}
    function _nativeVotingCapitalAt(address wallet,uint64 cutoff,uint64 timestamp)private view returns(uint256,bool){
        VotingCheckpoint[] storage list = _votingHistory[wallet];
        uint256 lo; uint256 hi = list.length;
        while (lo < hi) { uint256 mid = (lo + hi) / 2; if (list[mid].revision <= cutoff) lo = mid + 1; else hi = mid; }
        if (lo == 0) return (0, true); // No investment has ever been journaled.
        VotingCheckpoint storage c = list[lo - 1];
        return (Math.min(c.matured, c.value), c.valid && timestamp <= c.expires);
    }

    function snapshot(address wallet)external view returns(uint256,bool,uint64,uint64){
        if(_multichain())_hubRead();return _nativeSnapshot(wallet);
    }
    /// @notice Admission applications may start before the J0/J7/J14 history
    /// is complete, but require a fresh net position of at least 500 USD.
    function applicationFunded(address wallet) external view returns (bool) {
        uint256 value;
        bool valid;
        if (_multichain()) (value, valid,,) = multichainHub.snapshot(wallet);
        else (value, valid,,) = _nativeSnapshot(wallet);
        return valid && value >= 500e8;
    }
    function nativeSnapshot(address wallet)external view returns(uint256,bool,uint64,uint64){return _nativeSnapshot(wallet);}
    function _nativeSnapshot(address wallet)private view returns(uint256,bool,uint64,uint64){
        Capital storage a = _capital[wallet];
        return (
            a.nonzero == 0 ? 0 : a.value,
            a.nonzero == 0 || (a.valid && block.timestamp <= a.validUntil),
            a.generation,
            _counter(a)
        );
    }

    function capital(address wallet) external view returns (Capital memory) {
        return _capital[wallet];
    }

    function sourceCount() external view returns (uint256) {
        return sources.length;
    }

    function walletSourceCount(address wallet) external view returns (uint256) {
        return _walletSources[wallet].length;
    }

    function walletSourceAt(address wallet, uint256 index) external view returns (address) {
        return _walletSources[wallet][index];
    }

    /// @notice Exact timestamp of a reached ACCOUNTED counter, including the
    /// current uninterrupted low interval. Unknown market gaps never appear.
    function insufficiencyReachedAt(address wallet,uint64 target)external view returns(uint64){
        if(_multichain())_hubRead();return _nativeInsufficiencyReachedAt(wallet,target);
    }
    function nativeInsufficiencyReachedAt(address wallet,uint64 target)external view returns(uint64){return _nativeInsufficiencyReachedAt(wallet,target);}
    function _nativeInsufficiencyReachedAt(address wallet,uint64 target)private view returns(uint64){
        if (target == 0) return 0;
        LowSegment[] storage list = _lowSegments[wallet];
        uint256 lo;
        uint256 hi = list.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (list[mid].toCounter < target) lo = mid + 1;
            else hi = mid;
        }
        if (lo < list.length) return list[lo].fromAt + target - list[lo].fromCounter;
        Capital storage a = _capital[wallet];
        if (a.low && target > a.lowSeconds && target <= _counter(a)) return a.lowSince + target - a.lowSeconds;
        return 0;
    }

    function insufficientAtTime(address wallet,uint64 timestamp)external view returns(uint64){
        if(_multichain())_hubRead();return _nativeInsufficientAtTime(wallet,timestamp);
    }
    function nativeInsufficientAtTime(address wallet,uint64 timestamp)external view returns(uint64){return _nativeInsufficientAtTime(wallet,timestamp);}
    function _nativeInsufficientAtTime(address wallet,uint64 timestamp)private view returns(uint64){
        LowSegment[] storage list = _lowSegments[wallet];
        uint256 lo;
        uint256 hi = list.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (list[mid].fromAt <= timestamp) lo = mid + 1;
            else hi = mid;
        }
        uint64 counter;
        if (lo != 0) {
            LowSegment storage segment = list[lo - 1];
            counter =
                timestamp >= segment.untilAt ? segment.toCounter : segment.fromCounter + timestamp - segment.fromAt;
        }
        Capital storage a = _capital[wallet];
        if (a.low && timestamp >= a.lowSince) {
            uint64 until = uint64(Math.min(Math.min(timestamp, block.timestamp), a.lowUntil));
            if (until > a.lowSince) return a.lowSeconds + until - a.lowSince;
        }
        return counter;
    }

    function _counter(Capital storage a) private view returns (uint64 value) {
        value = a.lowSeconds;
        if (a.low) {
            uint64 until = uint64(Math.min(block.timestamp, a.lowUntil));
            if (until > a.lowSince) value += until - a.lowSince;
        }
    }

    function _accrue(address wallet, Capital storage a) private {
        if(a.nonzero==0)a.zeroSeconds+=uint64(block.timestamp)-a.zeroSince;
        a.zeroSince=uint64(block.timestamp);
        uint64 next = _counter(a);
        if (next > a.lowSeconds) {
            uint64 until = a.lowSince + next - a.lowSeconds;
            LowSegment[] storage list = _lowSegments[wallet];
            if (list.length != 0 && list[list.length - 1].untilAt == a.lowSince) {
                list[list.length - 1].toCounter = next;
                list[list.length - 1].untilAt = until;
            } else {
                list.push(LowSegment(a.lowSeconds, next, a.lowSince, until));
            }
        }
        a.lowSeconds = next;
        a.lowSince = uint64(block.timestamp);
    }

    function _mode(Capital storage a) private {
        a.low = a.nonzero == 0 || (a.valid && block.timestamp <= a.validUntil && a.value < 450e8);
        a.lowSince = uint64(block.timestamp);
        a.lowUntil = a.nonzero == 0 ? type(uint64).max : a.validUntil;
    }
    Book private _hedgeQueues;
    function _hedgeQueueBook() internal view override returns (Book storage) { return _hedgeQueues; }
}

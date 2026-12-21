// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceCrossChainTypes as C, ICanonicalExposureHistory} from "./GovernanceCrossChainTypes.sol";
import {FinalizedCheckpointReceiver} from "./FinalizedCheckpointReceiver.sol";
import {FinalizedStateProofVerifier} from "../FinalizedStateProofVerifier.sol";

/// @notice Financial boundary shared by membership and capital snapshots. Pool
/// hooks stay in the local journal and never call a remote dependency. Missing
/// proofs stop new observations/ballots; they cannot fabricate zero capital.
interface IFinalityRevision {
    function invalidationRevision() external view returns (uint64);
    function exposureInvalidationRevisionThrough(uint64 count) external view returns (uint64);
    function trackExposureChain(uint256 chain) external returns (uint64);
    function invalidations(uint256 chain, bytes32 network) external view returns (uint64);
}

interface IChainActivationGateBinding {
    function hub() external view returns(address);
    function stageChain(uint256, FinalizedCheckpointReceiver) external;
    function pendingReceiver(uint256) external view returns(FinalizedCheckpointReceiver);
}

contract MultichainExposureHub {
    uint256 public constant PAGE = 16;
    uint64 public constant MAX_REFERENCE_AGE = 10 days;
    ICanonicalExposureHistory public immutable localJournal;
    address public immutable bootstrap;
    address public admissions;
    address public activationGate;
    bool public installationSealed;
    uint64 public chainRevision;
    uint64 public votingRevision;
    uint64 public referenceTime;
    uint64 public activationTime;
    uint256[] public chainIds;
    mapping(uint256 => FinalizedCheckpointReceiver) public receivers;
    mapping(uint256 => uint64) public chainHorizon;


    struct RemoteObservation {
        C.Exposure value;
        bytes32 blockHash;
    }
    mapping(address => mapping(uint64 => mapping(uint256 => RemoteObservation))) private _remote;

    struct Epoch {
        uint64 revision;
        uint256 chains;
        bool complete;
    }
    address public finalitySource;
    bytes32 public finalityCodeHash;
    mapping(uint64 => uint64) public epochInvalidationRevision;
    mapping(uint64 => uint64) public epochPolicyCount;
    mapping(uint64 => Epoch) public epochs;
    mapping(uint64 => uint256) public epochCursor;
    mapping(uint64 => uint64) public epochFreshUntil;

    struct Aggregate {
        uint256 value;
        uint256 credited;
        uint256 matured;
        uint64 generation;
        uint64 localRevision;
        uint64 checkpointTime;
        uint64 expires;
        uint64 insufficient;
        bool valid;
        uint64 zeroSeconds;
    }

    struct Round {
        uint64 checkpointTime;
        uint64 revision;
        uint256 cursor;
        uint256 value;
        uint256 credited;
        uint256 matured;
        uint64 generation;
        bool valid;
        uint64 localRevision;
        uint64 localGeneration;
        uint64 startedAt;
        uint256 stableCredit;
        uint256 zeroDeltaSum;
    }
    mapping(address => Round) public rounds;
    mapping(address => Aggregate) private _accounts;
    mapping(address => mapping(uint64 => Aggregate)) private _history;
    mapping(address => mapping(uint64 => uint64)) private _writtenRevision;
    mapping(address => uint64[]) private _times;
    mapping(address => uint64) public observationTimestamp;
    mapping(address => uint64) private _globalGeneration;

    // Contract accounts have only a native identity. Once selected, that scope
    // is permanent even if EIP-7702 code is later removed. Affine offsets carry
    // every already-accounted global second/generation into the native scope.
    struct NativeScope {
        bool active;
        uint64 since;
        uint64 counter;
        uint64 nativeCounter;
        uint64 generation;
        uint64 nativeGeneration;
    }
    mapping(address => NativeScope) public nativeScopes;
    mapping(address => mapping(uint64 => bool)) public nativeEpoch;

    struct Segment {
        uint64 counter;
        uint64 from;
        uint64 until;
    }
    mapping(address => Segment[]) private _low;
    // The accounting baseline above may predate the first observed contract code.
    // Rebate identity needs the observation time to preserve earlier earned periods.
    mapping(address => uint64) public nativeIdentitySince;
    error Unavailable();
    error Unauthorized();
    event ChainAdded(uint256 indexed chain, address receiver, uint64 revision);
    event ExposureReceived(address indexed wallet, uint256 indexed chain, uint64 indexed checkpointTime, bytes32 finalizedBlock);
    event EpochSealed(uint64 indexed checkpointTime, uint64 chainRevision);
    event AggregateRecorded(address indexed wallet, uint64 indexed checkpointTime, uint256 value, bool valid);

    constructor(address bootstrap_, ICanonicalExposureHistory journal_) {
        require(bootstrap_ != address(0) && address(journal_).code.length != 0);
        bootstrap = bootstrap_;
        localJournal = journal_;
    }

    function configure(address admissions_) external {
        if (msg.sender != bootstrap || installationSealed || admissions != address(0) || admissions_.code.length == 0) {
            revert Unauthorized();
        }
        admissions = admissions_;
    }

    function configureActivationGate(address gate) external {
        if (msg.sender != bootstrap || installationSealed || activationGate != address(0)
            || gate.code.length == 0 || IChainActivationGateBinding(gate).hub() != address(this)) revert Unauthorized();
        activationGate = gate;
    }

    function sealInstallation() external {
        if (msg.sender != bootstrap || admissions == address(0) || installationSealed) revert Unauthorized();
        installationSealed = true;
    }

    function addChain(uint256 chain, FinalizedCheckpointReceiver receiver) external {
        // The gate is the only post-installation caller, after a paged proof
        // check. Bootstrap additions exist solely before installation seals.
        if (!((msg.sender == bootstrap && !installationSealed)
            || (msg.sender == activationGate && installationSealed))) revert Unauthorized();
        _assertNewChain(chain, receiver);
        _activateChain(chain, receiver);
    }

    function stageChain(uint256 chain, FinalizedCheckpointReceiver receiver) external {
        if (msg.sender != admissions || !installationSealed || activationGate == address(0)) revert Unauthorized();
        IChainActivationGateBinding(activationGate).stageChain(chain, receiver);
    }

    function _assertNewChain(uint256 chain, FinalizedCheckpointReceiver receiver) private view {
        if (chain == 0 || chain == block.chainid || address(receivers[chain]) != address(0)
            || receiver.sourceChain() != chain) revert Unauthorized();
    }

    function _bindFinality(FinalizedCheckpointReceiver receiver) private {
        address source = address(receiver.verifier().roots());
        if (finalitySource == address(0)) {
            finalitySource = source;
            finalityCodeHash = source.codehash;
            activationTime = uint64(block.timestamp);
        } else if (source != finalitySource || source.codehash != finalityCodeHash) {
            revert Unauthorized();
        }
    }

    function observedRoot(uint256 chain, address wallet, uint64 checkpointTime) external view returns (bytes32) {
        RemoteObservation storage observation = _remote[wallet][checkpointTime][chain];
        return observation.value.valid ? observation.blockHash : bytes32(0);
    }

    function _receiver(uint256 chain) private view returns (FinalizedCheckpointReceiver receiver) {
        receiver = receivers[chain];
        if (address(receiver) == address(0) && activationGate != address(0))
            receiver = IChainActivationGateBinding(activationGate).pendingReceiver(chain);
    }

    function _activateChain(uint256 chain, FinalizedCheckpointReceiver receiver) private {
        _bindFinality(receiver);
        _invalidationRevision();
        receivers[chain] = receiver;
        chainIds.push(chain);
        if (IFinalityRevision(finalitySource).trackExposureChain(chain) != chainIds.length) revert Unauthorized();
        ++chainRevision;
        emit ChainAdded(chain, address(receiver), chainRevision);
    }

    function chainCount() external view returns (uint256) {
        return chainIds.length;
    }

    function submitExposure(
        uint256 chain,
        address wallet,
        C.Exposure calldata x,
        FinalizedCheckpointReceiver.Proof calldata proof,
        FinalizedStateProofVerifier.State calldata account
    ) external returns (bool changed) {
        FinalizedCheckpointReceiver receiver = _receiver(chain);
        if (address(receiver) == address(0)) revert Unauthorized();
        bytes32 hash = receiver.assertExposure(wallet, x, proof, account);
        RemoteObservation storage old = _remote[wallet][x.checkpointTime][chain];
        if (old.value.checkpointTime != 0) {
            if (old.blockHash == hash) {
                if (keccak256(abi.encode(old.value)) != keccak256(abi.encode(x))) revert Unavailable();
                return false;
            }
            if (_rootValid(chain, old.blockHash)) {
                if (keccak256(abi.encode(old.value)) != keccak256(abi.encode(x))) revert Unavailable();
                return false;
            }
            // Replacement is possible only after objective root revocation.
            // An RPC/transport failure throws instead of rewriting history.
        }
        old.value = x;
        old.blockHash = hash;
        if (x.checkpointTime > chainHorizon[chain]) chainHorizon[chain] = x.checkpointTime;
        emit ExposureReceived(wallet, chain, x.checkpointTime, hash);
        return true;
    }

    /// @notice Public bounded preparation. This never opens a ballot. Every
    /// admitted chain must have reached this exact Unix boundary; no timeout.
    function sealEpoch(uint64 checkpointTime, uint256 maximum) external returns (bool complete) {
        if (
            chainIds.length == 0 || checkpointTime == 0 || checkpointTime % C.EPOCH != 0 || checkpointTime > block.timestamp
                || block.timestamp - checkpointTime > MAX_REFERENCE_AGE || maximum == 0 || maximum > PAGE
        ) revert Unavailable();
        Epoch storage e = epochs[checkpointTime];
        if (e.complete) {
            if (e.revision != chainRevision) revert Unavailable();
            return true;
        }
        if (e.revision != chainRevision) {
            e.revision = chainRevision;
            e.chains = chainIds.length;
            epochCursor[checkpointTime] = 0;
            epochFreshUntil[checkpointTime] = checkpointTime + MAX_REFERENCE_AGE;
            epochPolicyCount[checkpointTime] = uint64(e.chains);
            epochInvalidationRevision[checkpointTime] = _invalidationRevisionAt(checkpointTime);
        }
        if (epochInvalidationRevision[checkpointTime] != _invalidationRevisionAt(checkpointTime)) revert Unavailable();
        uint256 cursor = epochCursor[checkpointTime];
        uint256 end = cursor + maximum;
        if (end > e.chains) end = e.chains;
        for (uint256 i = cursor; i < end; ++i) {
            uint256 chain = chainIds[i];
            uint64 expiry = checkpointTime + receivers[chain].maxLag();
            if (chainHorizon[chain] < checkpointTime || block.timestamp > expiry) return false;
            if (expiry < epochFreshUntil[checkpointTime]) epochFreshUntil[checkpointTime] = expiry;
        }
        epochCursor[checkpointTime] = end;
        if (end == e.chains) {
            e.complete = true;
            if (checkpointTime > referenceTime) referenceTime = checkpointTime;
            emit EpochSealed(checkpointTime, e.revision);
            return true;
        }
    }

    function refresh(address wallet) external {
        localJournal.refresh(wallet);
    }

    function refreshAt(address wallet, uint64 checkpointTime, uint256 maximum) external returns (bool) {
        if (maximum == 0 || maximum > PAGE) revert Unavailable();
        return _refresh(wallet, checkpointTime, maximum);
    }

    function _refresh(address wallet, uint64 checkpointTime, uint256 maximum) private returns (bool) {
        if (wallet != address(0) && (nativeScopes[wallet].active || wallet.code.length != 0)) {
            return _refreshNative(wallet, checkpointTime);
        }
        Epoch memory epoch = epochs[checkpointTime];
        if (
            wallet == address(0) || !epoch.complete || epoch.revision != chainRevision || checkpointTime >= block.timestamp
                || block.timestamp - checkpointTime > MAX_REFERENCE_AGE || !snapshotValid(checkpointTime)
        ) return false;
        Aggregate storage previous = _accounts[wallet];
        if (previous.checkpointTime >= checkpointTime) return false;
        Round storage r = rounds[wallet];
        if (
            r.checkpointTime != 0 && r.checkpointTime != checkpointTime && r.revision == chainRevision
                && block.timestamp <= uint256(r.startedAt) + 30 minutes
        ) {
            return false;
        }
        C.Exposure memory local = localJournal.historicalExposure(wallet, checkpointTime);
        if (r.checkpointTime != checkpointTime || r.revision != chainRevision) {
            r.checkpointTime = checkpointTime;
            r.revision = chainRevision;
            r.cursor = 0;
            r.value = local.value;
            r.credited = local.credited;
            r.matured = local.matured;
            r.generation = 0;
            r.stableCredit = 0;
            r.zeroDeltaSum = 0;
            r.valid = local.valid;
            r.localRevision = local.revision;
            r.localGeneration = local.generation;
            r.startedAt = uint64(block.timestamp);
        }
        // Two bounded passes: sum the exact chain set, then assess ageing from
        // those totals. No per-chain state is committed by a partial round.
        uint256 cursor = r.cursor;
        uint256 end = cursor + maximum;
        uint256 count = epoch.chains;
        if (end > count * 2) end = count * 2;
        for (uint256 i = cursor; i < end; ++i) {
            uint256 chain = chainIds[i % count];
            RemoteObservation storage o = _remote[wallet][checkpointTime][chain];
            if (i < count) {
                if (
                    o.value.checkpointTime != checkpointTime || !o.value.valid || block.timestamp - checkpointTime > receivers[chain].maxLag()
                        || !_rootValid(chain, o.blockHash)
                ) {
                    delete rounds[wallet];
                    return false;
                }
                r.value += o.value.value;
                r.credited += o.value.credited;
                r.matured += o.value.matured;
            } else {
                C.Exposure storage old = _remote[wallet][previous.checkpointTime][chain].value;
                if (previous.checkpointTime != 0 && old.checkpointTime == previous.checkpointTime) {
                    r.zeroDeltaSum += _zeroDelta(o.value.zeroSeconds, old.zeroSeconds, checkpointTime - previous.checkpointTime);
                }
                if (previous.checkpointTime != 0 && old.checkpointTime == previous.checkpointTime) {
                    if (o.value.generation != old.generation) r.generation = 1;
                    else r.stableCredit += o.value.credited < old.credited ? o.value.credited : old.credited;
                }
            }
        }
        r.cursor = end;
        if (end != count * 2) return false;
        if (!r.valid || local.revision != r.localRevision || !snapshotValid(checkpointTime)) {
            delete rounds[wallet];
            return false;
        }
        // Changed chains may not hide each other's withdrawal/redeposit
        // cycles. Only principal on unchanged-generation chains, bounded by
        // min(previous,current), can preserve the global qualification age.
        C.Exposure memory oldLocal =
            localJournal.historicalExposure(wallet, previous.checkpointTime == 0 ? activationTime : previous.checkpointTime);
        if (previous.checkpointTime == 0) _globalGeneration[wallet] = oldLocal.generation;
        bool changed = r.generation != 0 || r.localGeneration != oldLocal.generation;
        if (r.localGeneration == oldLocal.generation) {
            r.stableCredit += local.credited < oldLocal.credited ? local.credited : oldLocal.credited;
        }
        bool reset = changed && r.stableCredit < 500e8;
        if (reset) ++_globalGeneration[wallet];
        uint64 counter = previous.checkpointTime == 0 ? _nativeBaseline(wallet) : previous.insufficient;
        uint64 duration;
        uint64 zeroDuration;
        if (previous.checkpointTime != 0) {
            uint64 elapsed = checkpointTime - previous.checkpointTime;
            r.zeroDeltaSum += _zeroDelta(local.zeroSeconds, oldLocal.zeroSeconds, elapsed);
            // For N chains, intersection >= sum(zero durations) - (N-1)*elapsed.
            // A dust deposit/withdraw cannot erase the rest of a proven week.
            uint256 excluded = epoch.chains * uint256(elapsed);
            if (r.zeroDeltaSum > excluded) zeroDuration = uint64(r.zeroDeltaSum - excluded);
            // The initial common reference may predate activation by days.
            // Its pre-activation interval is already included in the native
            // baseline; subtract it from the conservative zero intersection.
            uint64 beforeActivation =
                previous.checkpointTime < activationTime ? (checkpointTime < activationTime ? checkpointTime : activationTime) - previous.checkpointTime : 0;
            zeroDuration = zeroDuration > beforeActivation ? zeroDuration - beforeActivation : 0;
            duration = zeroDuration;
            // Same rule as the native journal. Bridge the normal six-hour cadence
            // only between finalized low totals with stable principal and scope.
            // A missing observation never extends a price or a voting right.
            if (previous.valid && previous.value < 450e8 && r.value < 450e8 && elapsed <= 7 hours
                && epochs[previous.checkpointTime].revision == chainRevision && snapshotValid(previous.checkpointTime)
                && (elapsed <= 30 minutes || (!changed && r.stableCredit == previous.credited && r.stableCredit == r.credited))) {
                duration = elapsed - beforeActivation;
            }
        }
        if (duration != 0) {
            counter += duration;
            _low[wallet].push(Segment(counter, checkpointTime - duration, checkpointTime));
        }
        Aggregate memory a = Aggregate(
            r.value,
            r.credited,
            r.matured,
            _globalGeneration[wallet],
            local.revision,
            checkpointTime,
            uint64(block.timestamp + 30 minutes),
            counter,
            true,
            previous.zeroSeconds + zeroDuration
        );
        _accounts[wallet] = a;
        _history[wallet][checkpointTime] = a;
        _times[wallet].push(checkpointTime);
        observationTimestamp[wallet] = checkpointTime;
        _writtenRevision[wallet][checkpointTime] = ++votingRevision;
        delete rounds[wallet];
        emit AggregateRecorded(wallet, checkpointTime, a.value, true);
        return true;
    }

    function snapshot(address wallet) external view returns (uint256, bool, uint64, uint64) {
        if (chainIds.length == 0) return localJournal.nativeSnapshot(wallet);
        if (nativeScopes[wallet].active || wallet.code.length != 0) return _nativeSnapshot(wallet);
        Aggregate memory a = _accounts[wallet];
        if (a.checkpointTime == 0) {
            (,, uint64 generation,) = localJournal.nativeSnapshot(wallet);
            return (0, false, generation, _nativeBaseline(wallet));
        }
        bool known = a.valid && epochs[a.checkpointTime].revision == chainRevision && block.timestamp <= a.expires
            && a.localRevision == localJournal.exposureRevision(wallet) && _accountRootsValid(wallet, a.checkpointTime);
        return (a.value, known, a.generation, a.insufficient);
    }

    function votingCapitalAt(address wallet, uint64 cutoff, uint64 checkpointTime) external view returns (uint256, bool) {
        if (chainIds.length == 0) return localJournal.nativeVotingCapitalAt(wallet, cutoff, checkpointTime);
        Aggregate memory a = _history[wallet][checkpointTime];
        return (
            a.matured < a.value ? a.matured : a.value,
            a.valid && _writtenRevision[wallet][checkpointTime] <= cutoff && _accountRootsValid(wallet, checkpointTime)
        );
    }

    function historicalExposure(address wallet, uint64 checkpointTime) external view returns (C.Exposure memory) {
        if (chainIds.length == 0) return localJournal.historicalExposure(wallet, checkpointTime);
        Aggregate memory a = _history[wallet][checkpointTime];
        return C.Exposure(
            checkpointTime,
            a.localRevision,
            a.generation,
            a.credited,
            a.value,
            a.matured,
            a.valid && _accountRootsValid(wallet, checkpointTime),
            a.zeroSeconds
        );
    }

    function exposureRevision(address wallet) external view returns (uint64) {
        return localJournal.exposureRevision(wallet);
    }

    function snapshotTime() external view returns (uint64) {
        if (chainIds.length == 0) return uint64(block.timestamp);
        return epochs[referenceTime].revision == chainRevision && block.timestamp <= epochFreshUntil[referenceTime]
            && snapshotValid(referenceTime)
            ? referenceTime
            : 0;
    }

    function financialHorizon(address wallet) external view returns (uint64) {
        return chainIds.length == 0 || nativeScopes[wallet].active || wallet.code.length != 0
            ? uint64(block.timestamp)
            : observationTimestamp[wallet];
    }

    function snapshotValid(uint64 checkpointTime) public view returns (bool) {
        if (chainIds.length == 0) return true;
        // New chains/new positive roots never rewrite an opened snapshot. A
        // proved revocation does invalidate it; an unavailable root provider
        // throws and cannot be mistaken for objective fraud.
        return epochs[checkpointTime].complete && epochInvalidationRevision[checkpointTime] == _invalidationRevisionAt(checkpointTime);
    }

    function _invalidationRevisionAt(uint64 checkpointTime) private view returns (uint64) {
        if (finalitySource.codehash != finalityCodeHash) revert Unavailable();
        return IFinalityRevision(finalitySource).exposureInvalidationRevisionThrough(epochPolicyCount[checkpointTime]);
    }

    function _invalidationRevision() private view returns (uint64) {
        if (finalitySource.codehash != finalityCodeHash) revert Unavailable();
        return IFinalityRevision(finalitySource).invalidationRevision();
    }

    function insufficiencyReachedAt(address wallet, uint64 target) external view returns (uint64) {
        if (chainIds.length == 0) return localJournal.nativeInsufficiencyReachedAt(wallet, target);
        NativeScope memory scope = _scope(wallet);
        if (scope.active && target > scope.counter) {
            return localJournal.nativeInsufficiencyReachedAt(wallet, scope.nativeCounter + target - scope.counter);
        }
        if (target <= _nativeBaseline(wallet)) return localJournal.nativeInsufficiencyReachedAt(wallet, target);
        Segment[] storage list = _low[wallet];
        uint256 lo;
        uint256 hi = list.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (list[mid].counter < target) lo = mid + 1;
            else hi = mid;
        }
        if (lo == list.length) return 0;
        Segment storage s = list[lo];
        return s.until - (s.counter - target);
    }

    function insufficientAtTime(address wallet, uint64 checkpointTime) external view returns (uint64) {
        if (chainIds.length == 0) return localJournal.nativeInsufficientAtTime(wallet, checkpointTime);
        NativeScope memory scope = _scope(wallet);
        if (scope.active && checkpointTime >= scope.since) {
            return scope.counter + localJournal.nativeInsufficientAtTime(wallet, checkpointTime) - scope.nativeCounter;
        }
        if (checkpointTime <= activationTime) return localJournal.nativeInsufficientAtTime(wallet, checkpointTime);
        Segment[] storage list = _low[wallet];
        uint256 lo;
        uint256 hi = list.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (list[mid].from < checkpointTime) lo = mid + 1;
            else hi = mid;
        }
        if (lo == 0) return _nativeBaseline(wallet);
        Segment storage s = list[lo - 1];
        return checkpointTime >= s.until ? s.counter : s.counter - (s.until - checkpointTime);
    }

    function _accountRootsValid(address wallet, uint64 checkpointTime) private view returns (bool) {
        Epoch memory e = epochs[checkpointTime];
        if (!e.complete) return false;
        if (nativeEpoch[wallet][checkpointTime]) return snapshotValid(checkpointTime);
        for (uint256 i; i < e.chains; ++i) {
            uint256 chain = chainIds[i];
            bytes32 hash = _remote[wallet][checkpointTime][chain].blockHash;
            if (hash == 0 || !_rootValid(chain, hash)) return false;
        }
        return true;
    }

    /// @notice A keeper can test a bounded page before paying gas. False
    /// includes unknown reads/proofs and no-op/idempotent work; no bounty exists
    /// for a proof page. The state transition repeats all checks atomically.
    function refreshWork(address wallet, uint64 checkpointTime, uint256 maximum) external view returns (bool) {
        Epoch memory e = epochs[checkpointTime];
        if (
            maximum == 0 || maximum > PAGE || wallet == address(0) || !e.complete || e.revision != chainRevision
                || checkpointTime >= block.timestamp || block.timestamp - checkpointTime > MAX_REFERENCE_AGE || !snapshotValid(checkpointTime)
                || _accounts[wallet].checkpointTime >= checkpointTime
        ) return false;
        if (nativeScopes[wallet].active || wallet.code.length != 0) {
            return localJournal.historicalExposure(wallet, checkpointTime).valid;
        }
        Round storage r = rounds[wallet];
        if (
            r.checkpointTime != 0 && r.checkpointTime != checkpointTime && r.revision == chainRevision
                && block.timestamp <= uint256(r.startedAt) + 30 minutes
        ) {
            return false;
        }
        C.Exposure memory local = localJournal.historicalExposure(wallet, checkpointTime);
        if (!local.valid) return false;
        uint256 cursor = r.checkpointTime == checkpointTime && r.revision == chainRevision ? r.cursor : 0;
        if (cursor != 0 && r.localRevision != local.revision) return false;
        uint256 end = cursor + maximum;
        if (end > e.chains * 2) end = e.chains * 2;
        for (uint256 i = cursor; i < end && i < e.chains; ++i) {
            uint256 chain = chainIds[i];
            RemoteObservation storage o = _remote[wallet][checkpointTime][chain];
            if (
                o.value.checkpointTime != checkpointTime || !o.value.valid || block.timestamp - checkpointTime > receivers[chain].maxLag()
                    || !_rootValid(chain, o.blockHash)
            ) return false;
        }
        return end > cursor;
    }

    function _nativeBaseline(address wallet) private view returns (uint64) {
        return activationTime == 0 ? 0 : localJournal.nativeInsufficientAtTime(wallet, activationTime);
    }

    function _scope(address wallet) private view returns (NativeScope memory s) {
        s = nativeScopes[wallet];
        if (s.active || wallet.code.length == 0) return s;
        Aggregate memory previous = _accounts[wallet];
        uint64 since = previous.checkpointTime > activationTime ? previous.checkpointTime : activationTime;
        if (since == 0) since = uint64(block.timestamp);
        C.Exposure memory old = localJournal.historicalExposure(wallet, since);
        uint64 counter = localJournal.nativeInsufficientAtTime(wallet, since);
        if (previous.checkpointTime != 0) {
            (,, uint64 nativeGeneration, uint64 nativeCounter) = localJournal.nativeSnapshot(wallet);
            // Do not retroactively charge native emptiness while the EOA's
            // remote positions still backed its global qualification. Already
            // accounted global debt survives, as do every local generation
            // change since that aggregate; only future native seconds accrue.
            return NativeScope(
                true,
                uint64(block.timestamp),
                previous.insufficient,
                nativeCounter,
                previous.generation + nativeGeneration - old.generation,
                nativeGeneration
            );
        }
        return NativeScope(true, since, counter, counter, old.generation, old.generation);
    }

    function _nativeSnapshot(address wallet)
        private
        view
        returns (uint256 value, bool valid, uint64 generation, uint64 counter)
    {
        (value, valid, generation, counter) = localJournal.nativeSnapshot(wallet);
        NativeScope memory s = _scope(wallet);
        generation = s.generation + generation - s.nativeGeneration;
        counter = s.counter + counter - s.nativeCounter;
    }

    function _refreshNative(address wallet, uint64 checkpointTime) private returns (bool changed) {
        if (!nativeScopes[wallet].active) {
            nativeScopes[wallet] = _scope(wallet);
            nativeIdentitySince[wallet] = uint64(block.timestamp);
            changed = true;
            delete rounds[wallet];
        }
        // This is a native quote, not elapsed time credited to a stale remote
        // observation. The journal independently bounds its validity to 30m.
        observationTimestamp[wallet] = uint64(block.timestamp);
        Epoch memory e = epochs[checkpointTime];
        if (
            checkpointTime == 0 || checkpointTime >= block.timestamp || !e.complete || e.revision != chainRevision || !snapshotValid(checkpointTime)
                || _accounts[wallet].checkpointTime >= checkpointTime
        ) return changed;
        C.Exposure memory x = localJournal.historicalExposure(wallet, checkpointTime);
        if (!x.valid) return changed;
        NativeScope memory s = nativeScopes[wallet];
        uint64 generation = checkpointTime < s.since ? x.generation : s.generation + x.generation - s.nativeGeneration;
        uint64 counter = localJournal.nativeInsufficientAtTime(wallet, checkpointTime);
        if (checkpointTime >= s.since) counter = s.counter + counter - s.nativeCounter;
        Aggregate memory a = Aggregate(
            x.value,
            x.credited,
            x.matured,
            generation,
            x.revision,
            checkpointTime,
            uint64(block.timestamp + 30 minutes),
            counter,
            true,
            x.zeroSeconds
        );
        _accounts[wallet] = a;
        _history[wallet][checkpointTime] = a;
        nativeEpoch[wallet][checkpointTime] = true;
        _times[wallet].push(checkpointTime);
        _writtenRevision[wallet][checkpointTime] = ++votingRevision;
        emit AggregateRecorded(wallet, checkpointTime, x.value, true);
        return true;
    }

    function _zeroDelta(uint64 current, uint64 previous, uint64 elapsed) private pure returns (uint64) {
        if (current < previous || current - previous > elapsed) revert Unavailable();
        return current - previous;
    }

    function _rootValid(uint256 chain, bytes32 hash) private view returns (bool) {
        FinalizedCheckpointReceiver receiver = _receiver(chain);
        (bytes32 root, uint64 checkpointTime) =
            receiver.verifier().roots().finalizedStateRoot(chain, receiver.sourceNetwork(), hash);
        return root != 0 && checkpointTime != 0;
    }
}

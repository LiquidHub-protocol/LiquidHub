// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    AggregatorV3Interface
} from "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

import {AutonomousRevenueLib} from "./AutonomousRevenueLib.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";

interface IFallbackTreasury {
    function rescueSafe() external view returns (address);
    function owner() external view returns (address);
    function company() external view returns (address);
    function configurationSealed() external view returns (bool);
    function assetSealed(address token) external view returns (bool);
    function swapFeeds(address token) external view returns (address);
    function swapFeedMaxAges(address token) external view returns (uint32);
    function conversionRouters(address token) external view returns (address);
    function conversionPath(address token) external view returns (bytes memory);
    function swapRouter() external view returns (address);
    function swapPoolFees(address token) external view returns (uint24);
    function sourceConversionLimits(address source, address token) external view returns (uint256, uint256, uint64);
}

interface IFallbackWrappedFeed {
    function underlyingFeed() external view returns (address);
    function sequencerUptimeFeed() external view returns (address);
    function gracePeriod() external view returns (uint256);
}

interface IFallbackRouter {
    function factory() external view returns (address);
}

interface IFallbackFactory {
    function getPool(address a, address b, uint24 fee) external view returns (address);
}

interface IFallbackPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
}

/// @notice Per-chain Treasury backups. Replacements use a public delay. Holds no funds or approvals.
contract TreasuryConversionFallback {
    error InvalidBackup();
    error OracleUnavailable();
    error InsufficientProbeGas();

    IFallbackTreasury public immutable treasury;
    address public immutable usdc;
    address public immutable stableMarketFeed;
    address private constant ARB_USDT0 = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;

    struct Backup {
        address usdFeed;
        address sequencer;
        uint32 grace;
        address router;
        uint24 fee;
    }
    struct Rotation {
        uint64 id;
        uint64 executableAt;
        address usdFeed;
        address router;
        uint24 fee;
        address corroboratingFeed;
    }

    uint64 public constant ROTATION_DELAY = 48 hours;
    uint64 public constant ORACLE_RECOVERY_DELAY = 7 days;
    struct RecoveryEvidence {
        address corroboratingFeed;
        bytes32 origins;
    }
    mapping(address => RecoveryEvidence) public recoveryEvidence;
    mapping(address => bytes32) public pendingRecoveryOrigins;
    uint64 private lastRotationId;
    mapping(address => Backup) public backups;
    mapping(address => Rotation) public pendingRotations;
    mapping(address => address) public primaryDirectMarket;
    mapping(address => address) public sealedPrimaryOrigin;
    mapping(address => address) private primaryUnderlying;
    mapping(address => mapping(address => bool)) private primaryLineage;
    mapping(address => bytes32) public approvedFallbackOrigins;
    address public stableCorroboratingFeed;

    event RotationScheduled(address indexed token, uint64 indexed id, uint64 executableAt, address usdFeed, address router, uint24 fee, address corroboratingFeed);
    event RotationCancelled(address indexed token, uint64 indexed id);
    event RotationExecuted(address indexed token, uint64 indexed id);
    event BackupApproved(address indexed token, address usdFeed, address router, uint24 fee);

    constructor(address settlement) {
        treasury = IFallbackTreasury(msg.sender);
        usdc = settlement;
        if (block.chainid == 42161 && settlement == 0xaf88d065e77c8cC2239327C5EDb3A432268e5831) {
            stableMarketFeed = AutonomousRevenueLib.createStableComposite();
        } else {
            stableMarketFeed = address(0);
        }
    }

    modifier onlyTreasury() {
        if (msg.sender != address(treasury)) revert InvalidBackup();
        _;
    }

    function approve(address token, address usdFeed, address router, uint24 fee) external onlyTreasury {
        if (router != address(0)) _recordPrimaryMarket(token);
        _validate(token, usdFeed, router, fee, address(0), false);
        if (usdFeed != address(0) && pendingRecoveryOrigins[token] != bytes32(0)) _cancel(token, pendingRotations[token].id);
        _install(token, usdFeed, router, fee, address(0));
    }

    /// @dev Bind a discoverable direct market when the asset is sealed or installed, before any outage.
    function recordPrimaryMarket(address token) external onlyTreasury {
        if (sealedPrimaryOrigin[token] == address(0)) _recordPrimaryOracle(token);
        _recordPrimaryMarket(token);
    }

    /// @dev Capture the sealed oracle trust boundary even if no backup has been approved.
    function _recordPrimaryOracle(address token) private {
        address primary = treasury.swapFeeds(token);
        Backup storage b = backups[token];
        uint256 grace = _readWord(primary, abi.encodeCall(IFallbackWrappedFeed.gracePeriod, ()));
        address sequencer = _addressAnswer(primary, abi.encodeCall(IFallbackWrappedFeed.sequencerUptimeFeed, ()));
        if (grace == 0) {
            // Legacy bare feeds have no sequencer fields. The two native L2s retain their canonical uptime checks.
            if (sequencer != address(0)) revert InvalidBackup();
            if (block.chainid == 42161) sequencer = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;
            if (block.chainid == 8453) sequencer = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
            grace = 1 hours;
        }
        if (grace < 1 hours || grace > 1 days) revert InvalidBackup();
        b.sequencer = sequencer;
        b.grace = uint32(grace);
        address feed = primary;
        for (uint256 i; i < 4; ++i) {
            primaryLineage[token][feed] = true;
            address next = _nextFeed(feed);
            if (i == 0) primaryUnderlying[token] = next == address(0) ? feed : next;
            if (next == address(0)) {
                sealedPrimaryOrigin[token] = feed;
                return;
            }
            if (next == feed || next.code.length == 0) revert InvalidBackup();
            feed = next;
        }
        revert InvalidBackup();
    }

    function _recordPrimaryMarket(address token) private {
        if (token == usdc || primaryDirectMarket[token] != address(0) || treasury.conversionPath(token).length == 66) return;
        address router = treasury.conversionRouters(token);
        if (router == address(0)) router = treasury.swapRouter();
        address factory = _addressAnswer(router, abi.encodeCall(IFallbackRouter.factory, ()));
        address pool = _market(factory, token, usdc, treasury.swapPoolFees(token));
        if (pool.code.length != 0) primaryDirectMarket[token] = pool;
    }

    function rescueSafe() public view returns (address) { return treasury.rescueSafe(); }

    modifier onlySealedTreasurySafe() {
        address safe = rescueSafe();
        if (msg.sender != safe || !treasury.configurationSealed() || treasury.owner() != safe || treasury.company() != safe)
            revert InvalidBackup();
        _;
    }

    function scheduleConversionFallbackRotation(address token, address usdFeed, address router, uint24 fee, address corroboratingFeed)
        external onlySealedTreasurySafe
    {
        if (pendingRotations[token].id != 0) revert InvalidBackup();
        _validate(token, usdFeed, router, fee, corroboratingFeed, true);
        _schedule(token, usdFeed, router, fee, corroboratingFeed, ROTATION_DELAY);
    }

    /// @notice Announce two independently sourced prices while the sealed primary is unavailable.
    function scheduleOracleRecovery(address token, address usdFeed, address corroboratingFeed) external onlySealedTreasurySafe {
        if (!treasury.assetSealed(token) || pendingRotations[token].id != 0
            || (backups[token].usdFeed == usdFeed && recoveryEvidence[token].corroboratingFeed == corroboratingFeed))
            revert InvalidBackup();
        pendingRecoveryOrigins[token] = _validateRecovery(token, usdFeed, corroboratingFeed, block.timestamp);
        _schedule(token, usdFeed, address(0), 0, corroboratingFeed, ORACLE_RECOVERY_DELAY);
    }

    function _schedule(address token, address usdFeed, address router, uint24 fee, address corroboratingFeed, uint64 delay) private {
        uint64 id = ++lastRotationId;
        uint64 executableAt = uint64(block.timestamp) + delay;
        pendingRotations[token] = Rotation(id, executableAt, usdFeed, router, fee, corroboratingFeed);
        emit RotationScheduled(token, id, executableAt, usdFeed, router, fee, corroboratingFeed);
    }

    function cancelConversionFallbackRotation(address token, uint64 rotationId) external onlySealedTreasurySafe {
        if (rotationId == 0 || pendingRotations[token].id != rotationId) revert InvalidBackup();
        _cancel(token, rotationId);
    }

    /// @notice Anyone can close a recovery if the primary publishes again during the notice.
    function cancelRecoveredOracle(address token, uint64 rotationId) external {
        Rotation storage r = pendingRotations[token];
        if (rotationId == 0 || r.id != rotationId || pendingRecoveryOrigins[token] == bytes32(0)) revert InvalidBackup();
        uint256 published = _publishedAt(treasury.swapFeeds(token), true);
        if (published == 0 || (block.timestamp - published > treasury.swapFeedMaxAges(token)
            && published <= r.executableAt - ORACLE_RECOVERY_DELAY)) revert InvalidBackup();
        _cancel(token, rotationId);
    }

    function _cancel(address token, uint64 rotationId) private {
        delete pendingRecoveryOrigins[token];
        delete pendingRotations[token];
        emit RotationCancelled(token, rotationId);
    }

    function executeConversionFallbackRotation(address token, uint64 rotationId) external {
        Rotation memory r = pendingRotations[token];
        if (rotationId == 0 || rotationId != r.id || block.timestamp < r.executableAt) revert InvalidBackup();
        bytes32 origins = pendingRecoveryOrigins[token];
        if (origins != bytes32(0)) {
            if (_validateRecovery(token, r.usdFeed, r.corroboratingFeed, r.executableAt - ORACLE_RECOVERY_DELAY) != origins)
                revert InvalidBackup();
            recoveryEvidence[token] = RecoveryEvidence(r.corroboratingFeed, origins);
            delete pendingRecoveryOrigins[token];
        } else {
            _validate(token, r.usdFeed, r.router, r.fee, r.corroboratingFeed, true);
            if (r.usdFeed != address(0)) delete recoveryEvidence[token];
        }
        delete pendingRotations[token];
        _install(token, r.usdFeed, r.router, r.fee, r.corroboratingFeed);
        emit RotationExecuted(token, rotationId);
    }

    function _install(address token, address usdFeed, address router, uint24 fee, address corroboratingFeed) private {
        Backup storage b = backups[token];
        if (usdFeed != address(0)) {
            if (sealedPrimaryOrigin[token] == address(0)) revert InvalidBackup();
            approvedFallbackOrigins[token] = _fallbackOrigins(token, usdFeed, corroboratingFeed);
            b.usdFeed = usdFeed;
            if (token == ARB_USDT0 && stableMarketFeed != address(0)) stableCorroboratingFeed = corroboratingFeed;
        }
        if (router != address(0)) {
            b.router = router;
            b.fee = fee;
        }
        emit BackupApproved(token, usdFeed, router, fee);
    }

    function _validate(address token, address usdFeed, address router, uint24 fee, address corroboratingFeed, bool rotation)
        private view
    {
        if (!treasury.assetSealed(token) || (usdFeed == address(0) && router == address(0))
            || (router == address(0)) != (fee == 0)) revert InvalidBackup();
        Backup storage b = backups[token];
        bool stablePair = usdFeed != address(0) && token == ARB_USDT0 && stableMarketFeed != address(0) && usdFeed != stableMarketFeed;
        if (stablePair != (corroboratingFeed != address(0))) revert InvalidBackup();
        if (usdFeed != address(0)) {
            if (rotation != (b.usdFeed != address(0))
                || (b.usdFeed == usdFeed && (!stablePair || corroboratingFeed == stableCorroboratingFeed))) revert InvalidBackup();
            address primary = treasury.swapFeeds(token);
            address canonical = _canonicalFeed(token);
            if (usdFeed.code.length == 0 || (!rotation && canonical != address(0) && canonical != usdFeed)
                || (stableMarketFeed != address(0) && _origin(usdFeed) == stableMarketFeed && (token != ARB_USDT0 || usdFeed != stableMarketFeed))
                || _origin(primary) == _origin(usdFeed)
                || AggregatorV3Interface(usdFeed).decimals() > 18) revert InvalidBackup();
            uint32 age = treasury.swapFeedMaxAges(token);
            if (!_fresh(primary, age) || (usdFeed != stableMarketFeed && !_fresh(usdFeed, age))) revert InvalidBackup();
            uint16 limit = rotationDeviationBps(token);
            uint256 expected = _usdPrice(primary, age);
            _checkDeviation(expected, _usdPrice(usdFeed, age), limit);
            if (stablePair) {
                _stablePairFeed(usdFeed, corroboratingFeed, age);
                _checkDeviation(expected, _usdPrice(corroboratingFeed, age), limit);
            }
        }
        if (router != address(0)) {
            if (rotation != (b.router != address(0)) || (b.router == router && b.fee == fee)
                || token == usdc || router.code.length == 0) revert InvalidBackup();
            address pool = IFallbackFactory(IFallbackRouter(router).factory()).getPool(token, usdc, fee);
            if (treasury.conversionPath(token).length != 66
                && (primaryDirectMarket[token] == address(0) || primaryDirectMarket[token] == pool)) revert InvalidBackup();
            (address a, address z) = token < usdc ? (token, usdc) : (usdc, token);
            if (pool.code.length == 0 || IFallbackPool(pool).token0() != a || IFallbackPool(pool).token1() != z
                || IFallbackPool(pool).fee() != fee || IERC20Metadata(usdc).balanceOf(pool) == 0) revert InvalidBackup();
        }
    }

    function _validateRecovery(address token, address proposed, address witness, uint256 announced)
        private view returns (bytes32 origins)
    {
        if (sealedPrimaryOrigin[token] == address(0)) revert InvalidBackup();
        uint32 age = treasury.swapFeedMaxAges(token);
        Backup storage backup = backups[token];
        _checkSequencer(backup.sequencer, backup.grace);
        uint256 published = _publishedAt(treasury.swapFeeds(token), true);
        if (published != 0 && (block.timestamp - published <= age || published > announced)) revert InvalidBackup();
        (origins,) = _recoveryPair(token, proposed, witness, age);

        // Previous and canonical references can be different. Use every independently admitted
        // reference that remains readable even when the installed backup has also disappeared.
        address canonical = _canonicalFeed(token);
        address previous = backup.usdFeed;
        if (previous != address(0)) {
            // An installed backup is a reference only while its approved origin and live checks hold.
            // A changed proxy must not veto two independently qualified replacements.
            if (gasleft() < 3_100_000) revert InsufficientProbeGas();
            try this.feedFor{gas: 3_000_000}(token) returns (address live) { previous = live; }
            catch { previous = address(0); }
        }
        if (canonical == backup.usdFeed && previous == address(0)) canonical = address(0);
        _checkKnownReference(token, previous, proposed, witness, age);
        if (canonical != previous) _checkKnownReference(token, canonical, proposed, witness, age);
    }

    function _checkKnownReference(address token, address known, address proposed, address witness, uint32 age) private view {
        if (known == address(0) || known == proposed || known == witness) return;
        (uint256 published, uint256 value) = _readRound(known, true);
        if (published == 0 || block.timestamp - published > age) return;
        // A still-ticking feed with unreadable precision no longer supplies a usable USD reference.
        if (gasleft() < 50_000) revert InsufficientProbeGas();
        bool ok;
        uint256 precision;
        assembly ("memory-safe") {
            mstore(0, shl(224, 0x313ce567))
            ok := staticcall(30000, known, 0, 4, 0, 32)
            ok := and(ok, eq(returndatasize(), 32))
            precision := mload(0)
        }
        if (!ok || precision > 18) return;
        uint256 factor = 10 ** (18 - precision);
        if (value > type(uint256).max / factor) return;
        uint256 price = value * factor;
        uint16 limit = rotationDeviationBps(token);
        _checkDeviation(price, _usdPrice(proposed, age), limit);
        _checkDeviation(price, _usdPrice(witness, age), limit);
    }

    function _recoveryPair(address token, address proposed, address witness, uint32 age)
        private view returns (bytes32 origins, address selected)
    {
        if (proposed.code.length == 0 || witness.code.length == 0) revert InvalidBackup();
        address left = _independentOrigin(token, proposed);
        address right = _independentOrigin(token, witness);
        // A known proxy can move to a new aggregator since sealing, even if its original wrapper is gone.
        address liveOrigin = _walkOrigin(address(0), primaryUnderlying[token], true);
        if (left == right || left == liveOrigin || right == liveOrigin || left == stableMarketFeed || right == stableMarketFeed)
            revert InvalidBackup();
        origins = keccak256(abi.encode(sealedPrimaryOrigin[token], left, right));
        if (!_fresh(proposed, age) || !_fresh(witness, age)) revert OracleUnavailable();
        _checkDeviation(_usdPrice(witness, age), _usdPrice(proposed, age), rotationDeviationBps(token));
        selected = token == ARB_USDT0 && stableMarketFeed != address(0) ? _stablePairFeed(proposed, witness, age) : proposed;
    }

    function _usdPrice(address feed, uint32 age) private view returns (uint256) {
        uint8 decimals = AggregatorV3Interface(feed).decimals();
        if (decimals > 18) revert InvalidBackup();
        (uint80 round, int256 value,, uint256 updated, uint80 answered) = AggregatorV3Interface(feed).latestRoundData();
        if (value <= 0 || answered < round || updated == 0 || updated > block.timestamp || block.timestamp - updated > age)
            revert OracleUnavailable();
        return uint256(value) * 10 ** (18 - decimals);
    }

    /// @dev The original USD₮0 composite uses two markets and the local USDC/USD anchor.
    /// Replacement feeds retain two independent observations, their spread and the same peg bounds.
    function _stablePairFeed(address first, address second, uint32 age) private view returns (address) {
        if (age > 1 hours) age = 1 hours;
        // Oracle proxies can change their underlying source after Safe approval.
        address left = _independentOrigin(ARB_USDT0, first);
        address right = _independentOrigin(ARB_USDT0, second);
        address primary = _walkOrigin(address(0), primaryUnderlying[ARB_USDT0], true);
        if (left == right || left == primary || right == primary || left == stableMarketFeed || right == stableMarketFeed)
            revert InvalidBackup();
        if (!_fresh(first, age) || !_fresh(second, age)) revert OracleUnavailable();
        address anchorFeed = feedFor(usdc);
        uint32 anchorAge = treasury.swapFeedMaxAges(usdc);
        if (anchorAge > 1 hours) anchorAge = 1 hours;
        if (!_fresh(anchorFeed, anchorAge)) revert OracleUnavailable();
        uint256 anchor = _usdPrice(anchorFeed, anchorAge);
        uint256 a = Math.mulDiv(_usdPrice(first, age), 1e18, anchor);
        uint256 b = Math.mulDiv(_usdPrice(second, age), 1e18, anchor);
        if (Math.min(a,b) < 995e15 || Math.max(a,b) > 1005e15 || Math.max(a,b) - Math.min(a,b) > 15e14)
            revert OracleUnavailable();
        return a >= b ? first : second;
    }

    /// @notice Inclusive maximum difference from the fresh primary at first approval, scheduling and activation.
    function rotationDeviationBps(address token) public view returns (uint16 bps) {
        return token == usdc || (token == ARB_USDT0 && stableMarketFeed != address(0)) ? 25 : 50;
    }

    function _checkDeviation(uint256 expected, uint256 proposed, uint16 bps) private pure {
        uint256 delta = Math.max(expected, proposed) - Math.min(expected, proposed);
        if (delta > Math.mulDiv(expected, bps, 10000)) revert InvalidBackup();
    }

    function _canonicalFeed(address token) private view returns (address) {
        if (block.chainid == 42161 && usdc == 0xaf88d065e77c8cC2239327C5EDb3A432268e5831) {
            if (token == ARB_USDT0) return stableMarketFeed;
            if (token == usdc) return 0x4BAD96DD1C7D541270a0C92e1D4e5f12EEEA7a57;
            if (token == 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1) return 0x197225B3B017eb9b72Ac356D6B3c267d0c04c57c;
        }
        if (block.chainid == 8453 && usdc == 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913) {
            if (token == usdc) return 0xDd87FD0FD6F68AcB6897d05fCf31F3AB1165a49F;
            if (token == 0x4200000000000000000000000000000000000006) return 0xe8D9FbC10e00ecc9f0694617075fDAF657a76FB2;
        }
        return address(0);
    }

    function _nextFeed(address feed) private view returns (address next) {
        next = _addressAnswer(feed, abi.encodeCall(IFallbackWrappedFeed.underlyingFeed, ()));
        if (next == address(0)) next = _addressAnswer(feed, abi.encodeWithSignature("aggregator()"));
    }

    function _optionalNext(address feed) private view returns (address next) {
        // A destroyed or broken primary must not disable its replacements. All identities discovered
        // at sealing are permanently excluded independent of what this optional live check returns.
        for (uint256 i; i < 2; ++i) {
            uint256 selector = i == 0 ? uint32(IFallbackWrappedFeed.underlyingFeed.selector) : uint32(bytes4(keccak256("aggregator()")));
            uint256 result;
            assembly ("memory-safe") {
                mstore(0, shl(224, selector))
                let ok := staticcall(30000, feed, 0, 4, 0, 32)
                if and(ok, eq(returndatasize(), 32)) { result := mload(0) }
            }
            if (result != 0 && result <= type(uint160).max) return address(uint160(result));
        }
    }

    function _origin(address feed) private view returns (address) {
        return _walkOrigin(address(0), feed, false);
    }

    function _independentOrigin(address token, address feed) private view returns (address) {
        return _walkOrigin(token, feed, false);
    }

    function _fallbackOrigins(address token, address feed, address corroboratingFeed) private view returns (bytes32) {
        address origin = _independentOrigin(token, feed);
        address corroboratingOrigin = corroboratingFeed == address(0)
            ? address(0) : _independentOrigin(token, corroboratingFeed);
        return keccak256(abi.encode(origin, corroboratingOrigin));
    }

    function _walkOrigin(address token, address feed, bool tolerateUnavailable) private view returns (address) {
        for (uint256 i; i < 4; ++i) {
            if (token != address(0) && primaryLineage[token][feed]) revert InvalidBackup();
            address next = tolerateUnavailable ? _optionalNext(feed) : _nextFeed(feed);
            if (next == address(0)) return feed;
            if (next == feed || next.code.length == 0) {
                if (tolerateUnavailable) return feed;
                revert InvalidBackup();
            }
            feed = next;
        }
        if (tolerateUnavailable) return feed;
        revert InvalidBackup();
    }

    function feedFor(address token) public view returns (address) {
        address primary = treasury.swapFeeds(token);
        Backup storage b = backups[token];
        if (b.usdFeed == address(0)) return primary;
        uint32 age = treasury.swapFeedMaxAges(token);
        RecoveryEvidence storage evidence = recoveryEvidence[token];
        if (_primaryFresh(token, primary, age)) return primary;
        _checkSequencer(b.sequencer, b.grace);
        if (evidence.corroboratingFeed != address(0)) {
            (bytes32 origins, address selected) = _recoveryPair(token, b.usdFeed, evidence.corroboratingFeed, age);
            if (origins != evidence.origins) revert InvalidBackup();
            return selected;
        }
        address corroboratingFeed = token == ARB_USDT0 ? stableCorroboratingFeed : address(0);
        if (_fallbackOrigins(token, b.usdFeed, corroboratingFeed) != approvedFallbackOrigins[token])
            revert InvalidBackup();
        // The composite validates the real timestamps and identities in latestRoundData;
        // its caller applies the sealed age again when pricing the swap.
        if (token == ARB_USDT0 && stableCorroboratingFeed != address(0))
            return _stablePairFeed(b.usdFeed, stableCorroboratingFeed, age);
        if (b.usdFeed != stableMarketFeed && !_fresh(b.usdFeed, age)) revert OracleUnavailable();
        return b.usdFeed;
    }

    function _checkSequencer(address sequencer, uint256 grace) private view {
        if (sequencer != address(0)) {
            (uint80 id, int256 state, uint256 started, uint256 updated, uint80 answered) =
                AggregatorV3Interface(sequencer).latestRoundData();
            if (
                state != 0 || answered < id || updated == 0 || updated > block.timestamp || started == 0
                    || started > block.timestamp || block.timestamp - started <= grace
            ) revert OracleUnavailable();
        }
    }

    function _primaryFresh(address token, address primary, uint32 age) private view returns (bool) {
        uint256 published = _publishedAt(primary, recoveryEvidence[token].corroboratingFeed != address(0));
        return published != 0 && block.timestamp - published <= age;
    }

    function previewLimit(address token, uint256 amount) external view returns (uint256) {
        if (
            token == ARB_USDT0 && amount > 100e6 && stableMarketFeed != address(0)
                && backups[token].usdFeed != address(0)
                && !_primaryFresh(token, treasury.swapFeeds(token), treasury.swapFeedMaxAges(token))
        ) return 100e6;
        return amount;
    }

    /// @dev Direct Treasury fees get an independent hourly tranche initially worth 100 USDC.
    function initialDirectLimit(address token) external view returns (uint256) {
        AggregatorV3Interface price = AggregatorV3Interface(feedFor(token));
        AggregatorV3Interface settlement = AggregatorV3Interface(feedFor(usdc));
        (, int256 tokenUsd,,,) = price.latestRoundData();
        (, int256 stableUsd,,,) = settlement.latestRoundData();
        uint256 numerator = uint256(stableUsd) * 10 ** (18 - settlement.decimals());
        uint256 denominator = uint256(tokenUsd) * 10 ** (18 - price.decimals());
        return Math.mulDiv(
            100 * 10 ** uint256(IERC20Metadata(token).decimals()), numerator, denominator, Math.Rounding.Up
        );
    }

    /// @dev A caller cannot manufacture an oracle outage by limiting transaction gas.
    function _fresh(address feed, uint32 age) private view returns (bool) {
        uint256 published = _publishedAt(feed, false);
        return published != 0 && block.timestamp - published <= age;
    }

    /// @dev Emergency decisions use a larger, fully funded probe. A permanently reverting or
    /// exhausted primary cannot prevent recovery. Limit return copying even on malformed feeds.
    function _publishedAt(address feed, bool recovery) private view returns (uint256 published) {
        (published,) = _readRound(feed, recovery);
    }

    function _readRound(address feed, bool recovery) private view returns (uint256 published, uint256 value) {
        uint256 stipend = recovery ? 500_000 : 175_000;
        uint256 available = gasleft();
        if (available < stipend + 35_000) revert InsufficientProbeGas();
        bytes memory raw = new bytes(160);
        bool ok;
        assembly ("memory-safe") {
            mstore(0, shl(224, 0xfeaf968c))
            ok := staticcall(stipend, feed, 0, 4, add(raw, 32), 160)
            ok := and(ok, eq(returndatasize(), 160))
        }
        if (!recovery && available - gasleft() > 170_000) revert InsufficientProbeGas();
        if (!ok) return (0, 0);
        (uint256 id, int256 answer,, uint256 updated, uint256 answered) = abi.decode(raw, (uint256, int256, uint256, uint256, uint256));
        if (id > type(uint80).max || answered > type(uint80).max || answered < id || answer <= 0 || updated > block.timestamp)
            return (0, 0);
        return (updated, uint256(answer));
    }

    function routeFor(address token) external view returns (address router, uint24 fee, bytes memory path) {
        return routeForSource(address(treasury), token);
    }

    function routeForSource(address source, address token) public view returns (address router, uint24 fee, bytes memory path) {
        router = treasury.conversionRouters(token);
        if (router == address(0)) router = treasury.swapRouter();
        fee = treasury.swapPoolFees(token);
        path = treasury.conversionPath(token);
        Backup storage b = backups[token];
        if (b.router == address(0)) return (router, fee, path);
        (, uint256 minimum,) = treasury.sourceConversionLimits(source, token);
        if (_primaryAvailable(token, router, fee, path, Math.max(1, minimum))) return (router, fee, path);
        // The Treasury applies the same live USD floor, recipient and full-input check to this direct swap.
        return (b.router, b.fee, bytes(""));
    }

    function _primaryAvailable(address token, address router, uint24 fee, bytes memory path, uint256 minimum)
        private
        view
        returns (bool)
    {
        if (router.code.length == 0) return false;
        address factory = _addressAnswer(router, abi.encodeCall(IFallbackRouter.factory, ()));
        if (factory.code.length == 0) return false;
        if (path.length == 0 || path.length == 43) {
            address market = _market(factory, token, usdc, fee);
            return market == primaryDirectMarket[token] && _outputBalance(market, usdc) >= minimum;
        }
        if (path.length != 66) revert InvalidBackup();
        address middle;
        uint24 first;
        uint24 second;
        assembly ("memory-safe") {
            first := shr(232, mload(add(path, 52)))
            middle := shr(96, mload(add(path, 55)))
            second := shr(232, mload(add(path, 75)))
        }
        address lastMarket = _market(factory, middle, usdc, second);
        if (_outputBalance(lastMarket, usdc) < minimum) return false;
        uint256 middleBalance = _outputBalance(_market(factory, token, middle, first), middle);
        if (middleBalance == 0) return false;
        // The spot (before fees or price impact) is the most favourable possible execution
        // price for the final hop. Inconclusive price data alone cannot force a switch.
        uint256 price = _probeWord(lastMarket, abi.encodeWithSignature("slot0()"), true);
        if (price == 0 || price > type(uint160).max) return true;
        uint256 unit = uint256(1) << 192;
        uint256 ratio;
        if (price <= type(uint128).max) ratio = price * price;
        else {
            unit = uint256(1) << 128;
            ratio = Math.mulDiv(price, price, uint256(1) << 64, middle < usdc ? Math.Rounding.Up : Math.Rounding.Down);
        }
        uint256 needed = middle < usdc ? Math.mulDiv(minimum, unit, ratio, Math.Rounding.Up)
                                      : Math.mulDiv(minimum, ratio, unit, Math.Rounding.Up);
        return middleBalance >= needed;
    }

    function _market(address factory, address a, address b, uint24 fee) private view returns (address) {
        return _addressAnswer(factory, abi.encodeCall(IFallbackFactory.getPool, (a, b, fee)));
    }

    function _outputBalance(address pool, address token) private view returns (uint256) {
        if (pool.code.length == 0) return 0;
        return _readWord(token, abi.encodeWithSignature("balanceOf(address)", pool));
    }

    function _addressAnswer(address target, bytes memory data) private view returns (address) {
        uint256 value = _readWord(target, data);
        return value <= type(uint160).max ? address(uint160(value)) : address(0);
    }

    function _readWord(address target, bytes memory data) private view returns (uint256 value) {
        return _probeWord(target, data, false);
    }

    function _probeWord(address target, bytes memory data, bool tuple) private view returns (uint256 value) {
        // Require enough gas to conduct a full probe. An exhausted probe is inconclusive and stops conversion.
        if (gasleft() < 100000) revert InsufficientProbeGas();
        uint256 start = gasleft();
        bool ok;
        assembly ("memory-safe") {
            ok := staticcall(65000, target, add(data, 32), mload(data), 0, 32)
            if and(ok, or(eq(returndatasize(), 32), and(tuple, gt(returndatasize(), 32)))) { value := mload(0) }
        }
        if (start - gasleft() > 63000) revert InsufficientProbeGas();
    }
}

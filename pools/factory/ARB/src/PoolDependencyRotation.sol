// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {FactoryTypes as F} from "./FactoryTypes.sol";
import {ExternalDependencyLib as D} from "liquidhub-governance/ExternalDependencyLib.sol";

import {FinalizedStateProofVerifier as Proof} from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {LiquidityRoutes} from "standard/interfaces/ILiquidityRoutes.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";

interface IRotationGate {
    function chainBindings() external view returns (F.ChainBindings memory);
    function sequencerFeed() external view returns (address);
    function routeCapacityKey(address, address, uint24, bytes calldata) external view returns (bytes32);
    function externalRouteEnvelopes(bytes32) external view returns (uint64, uint32, uint16);
}

interface IRotationPool {
    function isRegistered(address vault) external view returns (bool);
    function pauseController() external view returns (address);
    function rangeManager() external view returns (address);
    function installationSealed() external view returns (bool);
    function strategyEngine() external view returns (address);
    function swapRouter() external view returns (address);
    function checkpointMarketState() external;
    function oracleFeeds() external view returns (address, address);
    function factory() external view returns (address);
    function WETH9() external view returns (address);
    function coins(uint256) external view returns (address);
}

interface IRotationControl {
    function lifecycle() external view returns (uint8);
    function vault() external view returns (address);
    function safe() external view returns (address);
    function governanceRegistry() external view returns (address);
    function technicalGovernance() external view returns (address);
    function marketRiskGate() external view returns (address);
    function marketRiskConfiguration() external view returns (bytes memory);
    function applyReviewedDependency(uint8, address, bytes calldata, bytes calldata) external;
}

interface IRotationAuthority {
    function catalogue() external view returns (address);
    function externalAddressReview() external view returns (address);
    function approvedDependencies(bytes32) external view returns (bool);
    function suspendedDependencies(bytes32) external view returns (bool);
    function installationBook() external view returns (address);
    function rotationAuthority(bytes32) external view returns (address, bytes32, address, bool);
}

interface IRotationFeed {
    function decimals() external view returns (uint8);
    function underlyingFeed() external view returns (address);
    function sequencerUptimeFeed() external view returns (address);
    function gracePeriod() external view returns (uint256);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice One immutable module per validator. Each operation affects exactly one installed vault.
/// Roles 0/1 USD wrappers, 2 primary router, 3 Curve, 4 Fluid, 5 Augustus, 6..9 its four executors.
/// The original installation dossier remains historical. Current data lives in the pool and its risk gate.
contract PoolDependencyRotation is ReentrancyGuard {
    address public immutable validator;
    uint64 public constant NOTICE = 48 hours;

    struct Request {
        bytes32 id;
        address current;
        address replacement;
        address corroboratingFeed;
        uint64 executableAt;
        uint8 role;
        bytes32 evidenceDigest;
        bytes32 commitment;
    }
    mapping(address => Request) public pending;
    mapping(bytes32 => bytes32) public approvalBlock;
    /// Only the exact replacement route on the originating installed controller may retain capacity.
    mapping(address => bytes32) public reviewedRoute;

    struct Change {
        address installed;
        address active;
    }
    /// Original immutable receipt paired with the latest completed Safe replacement for keeper checks.
    mapping(address => mapping(uint8 => Change)) public changes;
    uint256 private _sequence;
    error Unauthorized();
    error InvalidReplacement();
    error MissingApproval(bytes32 key);
    error NotReady();
    event ReplacementScheduled(
        address indexed vault,
        bytes32 indexed id,
        uint8 indexed role,
        address current,
        address replacement,
        address corroboratingFeed,
        bytes32 evidenceDigest,
        uint64 executableAt,
        bytes32 commitment
    );
    event ReplacementCancelled(address indexed vault, bytes32 indexed id);
    event ReplacementExecuted(
        address indexed vault, bytes32 indexed id, uint8 indexed role, address previous, address replacement
    );
    event ApprovalRefreshed(bytes32 indexed key, bytes32 indexed blockHash);

    constructor() {
        validator = msg.sender;
    }

    function _bindings() private view returns (F.ChainBindings memory b) {
        b = IRotationGate(validator).chainBindings();
        if (msg.sender != b.localCompanySafe || b.localCompanySafe == address(0)) revert Unauthorized();
    }

    /// @dev The Arbitrum catalogue creates the review registry at nonce two (after admissionRegistry).
    /// Both mapping slots are regression-tested against the source deployment. Never trust a user-supplied registry.
    function refreshApproval(
        bytes32 key,
        Proof.State calldata state,
        bytes[] calldata approvalProof,
        bytes[] calldata suspensionProof
    ) external nonReentrant {
        if (block.chainid == 42161 || key == 0) revert InvalidReplacement();
        address governance = IRotationGate(validator).chainBindings().governance;
        (address catalogue, bytes32 network, address proofValidator, bool current) =
            IRotationAuthority(IRotationAuthority(governance).installationBook()).rotationAuthority(state.blockHash);
        address review = address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", catalogue, hex"02")))));
        if (
            state.account != review || state.chainId != 42161 || state.network != network || state.codeHash == 0
                || !current
        ) revert MissingApproval(key);
        Proof verifier = Proof(proofValidator);
        (uint256 approved,) = verifier.storageValue(state, keccak256(abi.encode(key, uint256(0))), approvalProof);
        (uint256 held,) = verifier.storageValue(state, keccak256(abi.encode(key, uint256(2))), suspensionProof);
        if (approved != 1 || held != 0) revert MissingApproval(key);
        approvalBlock[key] = state.blockHash;
        emit ApprovalRefreshed(key, state.blockHash);
    }

    function _requireKey(address governance, uint8 kind, address subject, address related, bytes32 context)
        private
        view
    {
        bytes32 key = D.dependencyKey(block.chainid, kind, subject, related, context);
        IRotationAuthority gov = IRotationAuthority(governance);
        if (block.chainid == 42161) {
            IRotationAuthority review = IRotationAuthority(IRotationAuthority(gov.catalogue()).externalAddressReview());
            if (!review.approvedDependencies(key) || review.suspendedDependencies(key)) revert MissingApproval(key);
        } else {
            IRotationAuthority book = IRotationAuthority(gov.installationBook());
            bytes32 root = approvalBlock[key];
            (,,, bool current) = book.rotationAuthority(root);
            if (root == 0 || book.suspendedDependencies(key) || !current) revert MissingApproval(key);
        }
    }

    function scheduleReplacement(
        address vault,
        uint8 role,
        address replacement,
        address corroboratingFeed,
        bytes32 evidenceDigest
    ) external nonReentrant returns (bytes32 id) {
        F.ChainBindings memory b = _bindings();
        if (pending[vault].id != 0 || evidenceDigest == 0) revert InvalidReplacement();
        Request memory q;
        q.role = role;
        q.replacement = replacement;
        q.corroboratingFeed = corroboratingFeed;
        q.evidenceDigest = evidenceDigest;
        q.executableAt = uint64(block.timestamp + NOTICE);
        (q.current, q.commitment,,) = _review(b, vault, q);
        id = keccak256(abi.encode(block.chainid, address(this), vault, ++_sequence, q));
        q.id = id;
        pending[vault] = q;
        emit ReplacementScheduled(
            vault, id, role, q.current, replacement, corroboratingFeed, evidenceDigest, q.executableAt, q.commitment
        );
    }

    function cancelReplacement(address vault, bytes32 id) external nonReentrant {
        _bindings();
        if (id == 0 || pending[vault].id != id) revert InvalidReplacement();
        delete pending[vault];
        emit ReplacementCancelled(vault, id);
    }

    function executeReplacement(address vault, bytes32 id) external nonReentrant {
        F.ChainBindings memory b = _bindings();
        Request memory q = pending[vault];
        if (id == 0 || q.id != id || block.timestamp < q.executableAt) revert NotReady();
        (address current, bytes32 commitment, IRotationControl control, F.PoolConfig memory c) = _review(b, vault, q);
        if (current != q.current || commitment != q.commitment) revert InvalidReplacement();
        delete pending[vault];
        Change storage change = changes[vault][q.role];
        if (change.installed == address(0)) change.installed = current;
        else if (change.active != current) revert InvalidReplacement();
        change.active = q.replacement;
        if (q.role >= 3) reviewedRoute[address(control)] = keccak256(c.liquidityRoutes);
        control.applyReviewedDependency(q.role, q.replacement, c.liquidityRoutes, abi.encode(c));
        if (q.role < 2) {
            IRotationPool(IRotationPool(IRotationPool(vault).rangeManager()).strategyEngine()).checkpointMarketState();
        }
        emit ReplacementExecuted(vault, id, q.role, current, q.replacement);
    }

    function _review(F.ChainBindings memory b, address vault, Request memory q)
        private
        view
        returns (address current, bytes32 commitment, IRotationControl control, F.PoolConfig memory c)
    {
        // A registered vault may need repair before the first mint. Retiring vaults cannot rotate.
        if (
            q.role > 9 || q.replacement.code.length == 0 || (q.role > 1 && q.corroboratingFeed != address(0))
                || !IRotationPool(b.registry).isRegistered(vault) || !IRotationPool(vault).installationSealed()
        ) revert InvalidReplacement();
        control = IRotationControl(IRotationPool(vault).pauseController());
        if (
            control.vault() != vault || control.lifecycle() != 0 || control.marketRiskGate() != validator
                || control.safe() != b.localCompanySafe || control.technicalGovernance() != b.governance
                || control.governanceRegistry() != b.registry
        ) revert InvalidReplacement();
        IRotationPool manager = IRotationPool(IRotationPool(vault).rangeManager());
        bytes memory raw = control.marketRiskConfiguration();
        c = abi.decode(raw, (F.PoolConfig));
        (address f0, address f1) = manager.oracleFeeds();
        if (f0 != c.feed0 || f1 != c.feed1) revert InvalidReplacement();
        bytes32 origin;
        if (q.role < 2) {
            current = q.role == 0 ? c.feed0 : c.feed1;
            origin = _checkFeed(b, c, q, current);
            if (q.role == 0) c.feed0 = q.replacement;
            else c.feed1 = q.replacement;
        } else if (q.role == 2) {
            current = manager.swapRouter();
            _requireKey(b.governance, 10, q.replacement, b.uniswapFactory, 0);
            address weth = IRotationPool(b.positionManager).WETH9();
            if (
                weth.code.length == 0 || IRotationPool(q.replacement).factory() != b.uniswapFactory
                    || IRotationPool(q.replacement).WETH9() != weth
            ) revert InvalidReplacement();
        } else {
            current = _replaceRoute(c, q, b.governance);
        }
        if (current == address(0) || current == q.replacement) revert InvalidReplacement();
        commitment = keccak256(abi.encode(control, manager, keccak256(raw), q.replacement.codehash, origin, c));
    }

    function _price(address feed, uint32 age) private view returns (uint256) {
        // A missing, reverting or malformed old wrapper must not disable the two-source recovery path.
        (bool ok, bytes memory data) = feed.staticcall{gas: 250000}(abi.encodeCall(IRotationFeed.latestRoundData, ()));
        if (!ok || data.length != 160) return 0;
        (uint256 round, int256 value,, uint256 updatedAt, uint256 answered) =
            abi.decode(data, (uint256, int256, uint256, uint256, uint256));
        if (
            round == 0 || answered > type(uint80).max || answered < round || value <= 0 || updatedAt == 0
                || updatedAt > block.timestamp || block.timestamp - updatedAt > age
        ) return 0;
        return uint256(value);
    }

    function _origin(address wrapper) private view returns (address source, bytes32 digest) {
        IRotationFeed feed = IRotationFeed(wrapper);
        address root = feed.underlyingFeed();
        if (
            root.code.length == 0 || feed.sequencerUptimeFeed() != IRotationGate(validator).sequencerFeed()
                || feed.gracePeriod() < 1 hours || feed.decimals() != 8
        ) revert InvalidReplacement();
        (bool ok, bytes memory result) = root.staticcall(abi.encodeWithSignature("aggregator()"));
        source = ok && result.length == 32 ? abi.decode(result, (address)) : root;
        if (source.code.length == 0) revert InvalidReplacement();
        digest =
            keccak256(abi.encode(wrapper.codehash, root, root.codehash, source, source.codehash, feed.gracePeriod()));
    }

    function _checkFeed(F.ChainBindings memory b, F.PoolConfig memory c, Request memory q, address old)
        private
        view
        returns (bytes32 origin)
    {
        address token = q.role == 0 ? c.token0 : c.token1;
        uint32 age = q.role == 0 ? c.maxAge0 : c.maxAge1;
        bytes32 context = keccak256(abi.encode(age, q.role == 0 ? c.decimals0 : c.decimals1));
        _requireKey(b.governance, 0, token, address(0), 0);
        _requireKey(b.governance, 1, token, q.replacement, context);
        (address source, bytes32 primary) = _origin(q.replacement);
        uint256 price = _price(q.replacement, age);
        uint256 refPrice = _price(old, age);
        uint256 tolerance = token == b.settlementUsdc || c.stableVotingBounds[0] != 0 ? 25 : 50;
        if (price == 0) revert InvalidReplacement();
        if (refPrice != 0) _compare(price, refPrice, tolerance);
        if (q.corroboratingFeed != address(0)) {
            _requireKey(b.governance, 1, token, q.corroboratingFeed, context);
            (address other, bytes32 second) = _origin(q.corroboratingFeed);
            if (source == other) revert InvalidReplacement();
            _compare(price, _price(q.corroboratingFeed, age), tolerance);
            return keccak256(abi.encode(primary, second));
        }
        if (refPrice == 0) revert InvalidReplacement();
        return primary;
    }

    function _compare(uint256 price, uint256 prior, uint256 tolerance) private pure {
        uint256 distance = price > prior ? price - prior : prior - price;
        if (prior == 0 || distance * 10000 > prior * tolerance) revert InvalidReplacement();
    }

    function _envelope(F.PoolConfig memory c) private view returns (uint64, uint32, uint16) {
        IRotationGate g = IRotationGate(validator);
        return g.externalRouteEnvelopes(g.routeCapacityKey(c.token0, c.token1, c.fee, c.liquidityRoutes));
    }

    function _replaceRoute(F.PoolConfig memory c, Request memory q, address gov) private view returns (address old) {
        LiquidityRoutes memory r = abi.decode(c.liquidityRoutes, (LiquidityRoutes));
        bytes32 pair = keccak256(abi.encode(c.token0, c.token1));
        address next = q.replacement;
        if (q.role == 3) {
            old = r.curve;
            r.curve = next;
            _requireKey(gov, 5, next, address(0), pair);
            if (IRotationPool(next).coins(0) != c.token0 || IRotationPool(next).coins(1) != c.token1) {
                revert InvalidReplacement();
            }
        } else if (q.role == 4) {
            old = r.fluid;
            r.fluid = next;
            (bool ok, bytes memory ret) = next.staticcall(abi.encodeWithSignature("constantsView()"));
            if (!ok || ret.length < 352) revert InvalidReplacement();
            address t0;
            address t1;
            assembly ("memory-safe") {
                t0 := mload(add(ret, 320))
                t1 := mload(add(ret, 352))
            }
            if (!((t0 == c.token0 && t1 == c.token1) || (t1 == c.token0 && t0 == c.token1))) {
                revert InvalidReplacement();
            }
            r.fluidToken0 = t0;
            _requireKey(gov, 6, next, t0, pair);
        } else {
            address[4] memory executors = [r.executor, r.executor2, r.executor3, r.executor4];
            if (q.role == 5) {
                old = r.augustus;
                r.augustus = next;
            } else {
                old = executors[q.role - 6];
                executors[q.role - 6] = next;
            }
            _requireKey(gov, 7, r.augustus, address(0), 0);
            for (uint256 i; i < 4; i++) {
                if (executors[i] != address(0)) {
                    for (uint256 j; j < i; j++) if (executors[i] == executors[j]) revert InvalidReplacement();
                    _requireKey(gov, 8, executors[i], r.augustus, 0);
                }
            }
            (r.executor, r.executor2, r.executor3, r.executor4) =
            (executors[0], executors[1], executors[2], executors[3]);
        }
        (uint64 previous,,) = _envelope(c);
        c.liquidityRoutes = abi.encode(r);
        (uint64 capital, uint32 limit, uint16 bps) = _envelope(c);
        if (capital != previous || r.maxExternalSwapUsd > limit || r.maxExternalTvlBps > bps) {
            revert InvalidReplacement();
        }
    }
}

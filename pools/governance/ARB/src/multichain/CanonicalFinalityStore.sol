// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {ICanonicalFinalizedRoots} from "../FinalizedStateProofVerifier.sol";
import {RollupStateOracle} from "./RollupStateOracle.sol";
import {
    GovernanceCCIPMessage,
    IGovernanceCCIPReceiverV2,
    IGovernanceCCIPReceiver
} from "../GovernanceChainReceiver.sol";

interface IReceivedFinalityProofClient {
    function rootStore() external view returns (address);
    function sourceChainId() external view returns (uint256);
    function sourceNetwork() external view returns (bytes32);
    function interfaceVersion() external view returns (bytes32);
}
interface IFinalityFounderRegistry {
    function founder() external view returns (address);
    function chains(uint256) external view returns (address, address, bytes32, address, bytes32);
}

/// @notice Receives only the fixed Ethereum observer, after its EIP-4788/MPT
/// proof. Per-network consensus policy is installed with the founder's initial
/// Safe/network registration, once. Neither a pool candidate nor a vote supplies
/// a state root, silently swaps that anchor, or restores a revoked root.
contract CanonicalFinalityStore is ICanonicalFinalizedRoots, IGovernanceCCIPReceiverV2 {
    uint64 public constant ETHEREUM_SELECTOR = 5009297550715157269;
    address public immutable bootstrap;
    address public immutable ethereumOracle;
    address public immutable router;
    bytes32 public immutable routerCodeHash;
    address public admissions;

    struct Entry {
        bytes32 root;
        uint64 timestamp;
        bool revoked;
    }
    mapping(uint256 => mapping(bytes32 => bytes32)) public policies;
    mapping(uint256 => mapping(bytes32 => mapping(bytes32 => Entry))) private _roots;
    mapping(uint256 => mapping(bytes32 => uint64)) public invalidations;
    mapping(bytes32 => bool) public received;
    uint64 public invalidationRevision;
    uint64 public policyCount;
    mapping(uint256 => uint64) public policyIndex;
    mapping(uint256 => bool) public receiptRootsIrrevocable;
    mapping(uint64 => uint64) private _invalidationTree;
    address public exposureHub;
    uint64 public exposureChainCount;
    mapping(uint256 => uint64) public exposureIndex;
    mapping(uint64 => uint64) private _exposureInvalidationTree;
    uint256 private constant CLIENT_GETTER_GAS = 100_000;
    bytes32 public constant CLIENT_INTERFACE_VERSION = keccak256("LIQUIDHUB_FINALITY_PROOF_CLIENT_V1");
    bytes32 public constant IRREVOCABLE_CLIENT_INTERFACE_VERSION = keccak256("LIQUIDHUB_FINALITY_PROOF_CLIENT_IRREVOCABLE_V2");

    struct Client {
        address verifier;
        bytes32 codeHash;
        bytes32 network;
    }
    mapping(uint256 => Client) public clients;
    mapping(uint256 => Client) public pinnedClients;
    struct LatestRollupBlock { uint64 number; bytes32 blockHash; }
    mapping(uint256 => mapping(bytes32 => LatestRollupBlock)) public latestRollupBlock;
    mapping(uint256 => bytes32) public pinnedInterfaceVersion;
    /// @notice Exact calldata of the remote coordinator's one-time initialize call.
    bytes32 public remoteBootstrapCallHash;
    event VerifierPolicyPinned(uint256 indexed chain, bytes32 indexed network, address indexed client, bytes32 codeHash);
    event VerifierPolicyInstalled(
        uint256 indexed chain, bytes32 indexed network, address indexed client, bytes32 codeHash
    );
    error Unauthorized();
    error InvalidRoot();
    /// @dev Objective candidate rejection shared with the admission registry.
    error InvalidPublication();
    error ClientUnavailable();
    event PolicyInstalled(uint256 indexed chain, bytes32 indexed network, bytes32 policy);
    event RootFinalized(uint256 indexed chain, bytes32 indexed network, bytes32 indexed blockHash, bytes32 stateRoot);
    event RootRevoked(uint256 indexed chain, bytes32 indexed network, bytes32 indexed blockHash);

    constructor(address bootstrap_, address oracle_, address router_) {
        require(bootstrap_ != address(0) && oracle_ != address(0) && router_.code.length != 0);
        bootstrap = bootstrap_;
        ethereumOracle = oracle_;
        router = router_;
        routerCodeHash = router_.codehash;
    }

    function configureAdmissions(address admissions_) external {
        _configureAdmissions(admissions_);
    }

    /// @notice Bind the complete prepared call in the builder's existing one-time handoff.
    /// Component addresses can depend on the coordinator's CREATE2 address.
    function configureRemoteAdmissions(address coordinator, bytes32 callHash) external {
        if (callHash == bytes32(0)) revert InvalidPublication();
        _configureAdmissions(coordinator);
        remoteBootstrapCallHash = callHash;
    }

    function _configureAdmissions(address admissions_) private {
        if (msg.sender != bootstrap || admissions != address(0) || admissions_.code.length == 0) revert Unauthorized();
        admissions = admissions_;
    }

    /// @notice One-time installation alongside the canonical exposure journal.
    function configureExposureHub(address hub) external {
        if (msg.sender != bootstrap || admissions != address(0) || exposureHub != address(0) || hub.code.length == 0) revert Unauthorized();
        exposureHub = hub;
    }

    /// @dev The hub activates a chain after its accounting admission, independently of proof-policy installation.
    function trackExposureChain(uint256 chain) external returns (uint64 index) {
        if (msg.sender != exposureHub || exposureIndex[chain] != 0) revert Unauthorized();
        exposureIndex[chain] = index = ++exposureChainCount;
    }

    function exposureInvalidationRevisionThrough(uint64 count) external view returns (uint64) {
        if (count > exposureChainCount) revert InvalidRoot();
        return _prefix(_exposureInvalidationTree, count);
    }

    function installPolicy(RollupStateOracle.Source calldata source) external {
        if (
            msg.sender != admissions || source.chain == 0 || source.network == 0 || source.anchor == address(0)
                || source.codeHash == 0 || source.kind > 2 || policyIndex[source.chain] != 0
        ) revert Unauthorized();
        policyIndex[source.chain] = ++policyCount;
        // OP claims can be invalidated after an observation. Nitro confirmed
        // assertions and Ethereum finalized headers have no revocation path
        // through the fixed observer.
        receiptRootsIrrevocable[source.chain] = source.kind != 1;
        policies[source.chain][source.network] = keccak256(abi.encode(source));
        emit PolicyInstalled(source.chain, source.network, policies[source.chain][source.network]);
    }

    function pinVerifierPolicy(uint256 chain, bytes32 network, address client, bytes32 hash, bytes32 version)
        external
    {
        if (pinnedClients[chain].verifier != address(0)) revert Unauthorized();
        if (msg.sender != admissions) {
            IFinalityFounderRegistry registry = IFinalityFounderRegistry(admissions);
            (address safe,,bytes32 receivedNetwork,,) = registry.chains(chain);
            if (msg.sender != registry.founder() || chain == block.chainid || safe == address(0)
                || receivedNetwork != network) revert Unauthorized();
        }
        _assertVerifierIdentity(chain, network, client, hash, version);
        pinnedClients[chain] = Client(client, hash, network);
        pinnedInterfaceVersion[chain] = version;
        emit VerifierPolicyPinned(chain, network, client, hash);
    }

    function assertVerifierPolicy(uint256 chain, bytes32 network, address client, bytes32 hash, bytes32 version)
        public view
    {
        _assertVerifierIdentity(chain, network, client, hash, version);
        Client memory pinned = pinnedClients[chain];
        if (pinned.verifier != client || pinned.codeHash != hash || pinned.network != network
            || pinnedInterfaceVersion[chain] != version) {
            revert InvalidPublication();
        }
    }

    function _assertVerifierIdentity(uint256 chain, bytes32 network, address client, bytes32 hash, bytes32 version)
        private view
    {
        if (
            chain == 0 || network == 0 || policyIndex[chain] != 0 || client.code.length == 0 || client.codehash != hash
                || (version != CLIENT_INTERFACE_VERSION && version != IRREVOCABLE_CLIENT_INTERFACE_VERSION)
        ) revert InvalidPublication();
        if (
            _clientWord(client, IReceivedFinalityProofClient.rootStore.selector)
                != bytes32(uint256(uint160(address(this))))
                || _clientWord(client, IReceivedFinalityProofClient.sourceChainId.selector) != bytes32(chain)
                || _clientWord(client, IReceivedFinalityProofClient.sourceNetwork.selector) != network
                || _clientWord(client, IReceivedFinalityProofClient.interfaceVersion.selector) != version
        ) revert InvalidPublication();
    }

    /// @dev A candidate getter's revert is not an objective Store rejection.
    /// Copy only the expected word so an untrusted client cannot return-bomb validation.
    function _clientWord(address client, bytes4 selector) private view returns (bytes32 word) {
        bytes memory query = abi.encodeWithSelector(selector);
        bytes memory response = new bytes(32);
        bool ok;
        uint256 size;
        assembly ("memory-safe") {
            ok := staticcall(CLIENT_GETTER_GAS, client, add(query, 32), mload(query), add(response, 32), 32)
            size := returndatasize()
        }
        if (!ok || size != 32) revert ClientUnavailable();
        word = abi.decode(response, (bytes32));
    }

    function installVerifierPolicy(uint256 chain, bytes32 network, address client, bytes32 hash, bytes32 version)
        external
    {
        if (msg.sender != admissions) revert Unauthorized();
        assertVerifierPolicy(chain, network, client, hash, version);
        policyIndex[chain] = ++policyCount;
        // The founder pins the exact client and its interface version before
        // admission. A V2 policy cannot later publish a revocation.
        receiptRootsIrrevocable[chain] = version == IRREVOCABLE_CLIENT_INTERFACE_VERSION;
        clients[chain] = Client(client, hash, network);
        policies[chain][network] = keccak256(abi.encode(client, hash, version));
        emit VerifierPolicyInstalled(chain, network, client, hash);
    }

    /// @notice Only a received autonomous proof client can publish its one
    /// source domain. Governance reviewed its code; getters alone are not a
    /// universal proof of its security. Existing clients/roots cannot be rotated.
    function acceptVerifiedRoot(
        uint256 chain,
        bytes32 network,
        bytes32 blockHash,
        bytes32 root,
        uint64 checkpointTime,
        bool revoked
    ) external {
        Client memory c = clients[chain];
        if (msg.sender != c.verifier || c.network != network || msg.sender.codehash != c.codeHash) revert Unauthorized();
        _record(chain, network, blockHash, root, checkpointTime, revoked);
    }

    /// @notice Prefix ancestry: a verifier admitted later cannot retroactively
    /// invalidate an epoch that did not include that consensus policy.
    function invalidationRevisionThrough(uint64 count) external view returns (uint64) {
        if (count > policyCount) revert InvalidRoot();
        return _prefix(_invalidationTree, count);
    }

    function _prefix(mapping(uint64 => uint64) storage tree, uint64 count) private view returns (uint64 result) {
        for (uint256 i = count; i != 0; i -= i & (~i + 1)) {
            result += tree[uint64(i)];
        }
    }

    function _invalidate(uint256 chain) private {
        ++invalidationRevision;
        _increment(_invalidationTree, policyIndex[chain]);
        uint64 index = exposureIndex[chain];
        if (index != 0) _increment(_exposureInvalidationTree, index);
    }

    function _increment(mapping(uint64 => uint64) storage tree, uint64 index) private {
        for (uint256 i = index; i <= type(uint64).max; i += i & (~i + 1)) {
            ++tree[uint64(i)];
        }
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IGovernanceCCIPReceiverV2).interfaceId || id == type(IGovernanceCCIPReceiver).interfaceId
            || id == 0x01ffc9a7;
    }

    function getCCVsAndFinalityConfig(uint64, bytes calldata)
        external
        pure
        returns (address[] memory, address[] memory, uint8, bytes4)
    {
        return (new address[](0), new address[](0), 0, bytes4(0));
    }

    function ccipReceive(GovernanceCCIPMessage.Inbound calldata message) external {
        if (
            msg.sender != router || msg.sender.codehash != routerCodeHash
                || message.sourceChainSelector != ETHEREUM_SELECTOR || message.sender.length != 32
                || abi.decode(message.sender, (address)) != ethereumOracle || message.messageId == 0
                || message.destTokenAmounts.length != 0 || message.data.length > 4096
        ) revert Unauthorized();
        if (received[message.messageId]) revert InvalidRoot();
        (uint256 destination, address recipient, RollupStateOracle.Root memory r) =
            abi.decode(message.data, (uint256, address, RollupStateOracle.Root));
        if (
            destination != block.chainid || recipient != address(this) || r.blockHash == 0 || r.stateRoot == 0
                || r.timestamp == 0 || r.timestamp > block.timestamp || r.observedAt > block.timestamp
                || policies[r.source.chain][r.source.network] == 0
                || keccak256(abi.encode(r.source)) != policies[r.source.chain][r.source.network]
        ) revert InvalidRoot();
        received[message.messageId] = true;
        _record(r.source.chain, r.source.network, r.blockHash, r.stateRoot, r.timestamp, r.revoked);
        LatestRollupBlock storage latest = latestRollupBlock[r.source.chain][r.source.network];
        if (!r.revoked && !_roots[r.source.chain][r.source.network][r.blockHash].revoked
            && r.number > latest.number) {
            latest.number = r.number;
            latest.blockHash = r.blockHash;
        }
    }

    function _record(uint256 chain, bytes32 network, bytes32 blockHash, bytes32 root, uint64 checkpointTime, bool revoked) private {
        if (
            policyIndex[chain] == 0 || policies[chain][network] == 0 || blockHash == 0 || root == 0 || checkpointTime == 0
                || checkpointTime > block.timestamp
        ) {
            revert InvalidRoot();
        }
        Entry storage old = _roots[chain][network][blockHash];
        if (revoked) {
            if (receiptRootsIrrevocable[chain]) revert InvalidRoot();
            if (!old.revoked) {
                old.revoked = true;
                ++invalidations[chain][network];
                _invalidate(chain);
                emit RootRevoked(chain, network, blockHash);
            }
            return;
        }
        if (old.revoked) return;
        if (old.root != 0) {
            if (old.root != root || old.timestamp != checkpointTime) revert InvalidRoot();
            return;
        }
        old.root = root;
        old.timestamp = checkpointTime;
        emit RootFinalized(chain, network, blockHash, root);
    }

    function finalizedStateRoot(uint256 chain, bytes32 network, bytes32 blockHash)
        external
        view
        returns (bytes32, uint64)
    {
        Entry storage r = _roots[chain][network][blockHash];
        return r.revoked ? (bytes32(0), uint64(0)) : (r.root, r.timestamp);
    }

    /// @notice Only roots whose admitted authority has no revocation path may
    /// authorize a one-way remote pool lifecycle transition.
    function irrevocableReceiptRoot(uint256 chain, bytes32 network, bytes32 blockHash) external view returns (bool) {
        Entry storage r = _roots[chain][network][blockHash];
        return receiptRootsIrrevocable[chain] && policies[chain][network] != 0
            && r.root != 0 && !r.revoked;
    }
}

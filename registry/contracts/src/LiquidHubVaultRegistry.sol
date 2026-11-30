// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "openzeppelin-contracts/contracts/access/Ownable2Step.sol";

interface ILiquidHubVaultRegistryTarget {
    function rangeManager() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function totalShares() external view returns (uint256);
}

interface ILiquidHubRangeManagerRegistryTarget {
    function vault() external view returns (address);
    function pool() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
}

interface IDexPoolRegistryTarget {
    function token0() external view returns (address);
    function token1() external view returns (address);
}

interface IRegistryGovernanceVault {
    function technicalGovernance() external view returns (address);
    function governanceRegistry() external view returns (address);
    function depositorVoting() external view returns (address);
    function governanceExposureJournal() external view returns (address);
    function installationSealed() external view returns (bool);
    function initialPositionEstablished() external view returns (bool);
    function minDepositUSD() external view returns (uint256);
    function minimumDepositQuote() external view returns (uint256 unitsWad, uint256 tokenIndex, uint256 price0, uint256 price1, uint256 headroomUsd8);
    function applyGovernanceLifecycle(uint8 action, bytes32 decisionId) external;
}

interface IRegistryStrategyEngine {
    function profile() external view returns (uint8);
    function rangeManager() external view returns (address);
    function depositorVoting() external view returns (address);
}

interface IRegistryStrategyManager {
    function strategyEngine() external view returns (address);
}

interface IRegistryChainGateway {
    function governance() external view returns (address);
    function registry() external view returns (address);
    function catalogue() external view returns (address);
}

interface IRegistryInstallationAuthority {
    function companyInstalled(address vault) external view returns (bool);
}

interface IAuthenticatedRemoteGovernor {
    function sourceChainId() external view returns (uint256);
    function registry() external view returns (address);
}

/**
 * @title LiquidHubVaultRegistry
 * @notice Chain-local discovery registry for Liquid Hub vault portfolio adapters.
 * @dev The registry never holds funds. Its sealed governance path manages lifecycle and discovery;
 *      only a Vault can report its Safe-triggered safety closure. Pagination retains inactive records.
 */
contract LiquidHubVaultRegistry is Ownable2Step {
    uint256 public constant REGISTRY_VERSION = 2;
    uint256 public constant MIN_ACTIVE_POOLS = 5;
    uint256 private constant FLOOR_SEARCH_WINDOW = 16;
    uint256 private constant EXPLICIT_FLOOR_PEER_GAS = 8_000_000;
    uint256 private constant SCANNED_FLOOR_PEER_GAS = 2_000_000;
    uint256 public constant MAX_PAGE_SIZE = 100;
    // Bounds the market-risk capacity read. This is per V3 market, not a
    // protocol-wide pool ceiling; terminal retirement frees the slot.
    uint256 public constant MAX_MARKET_ACCOUNTING_VAULTS = 64;
    uint256 public constant COMPANY_MARKET_RESERVE = 4;
    uint256 private constant ABI_WORD_SIZE = 32;

    bytes32 public constant PROTOCOL_UNISWAP_V3 = bytes32("UNISWAP_V3");
    bytes32 public constant STRATEGY_EXPOSED = bytes32("EXPOSED");
    bytes32 public constant STRATEGY_DELTA_NEUTRAL = bytes32("DELTA_NEUTRAL");
    bytes32 public constant STRATEGY_STABLE = bytes32("STABLE");

    struct VaultRecord {
        address vault;
        address rangeManager;
        address dexPool;
        address token0;
        address token1;
        bytes32 protocolId;
        bytes32 strategyId;
        uint32 interfaceVersion;
        uint64 registeredAtBlock;
        uint64 updatedAtBlock;
        bool active;
    }

    error ZeroAddress();
    error InvalidContract(address target);
    error InvalidMetadata();
    error InvalidInterfaceVersion();
    error VaultAlreadyRegistered(address vault);
    error MarketAccountingCapacity(address market);
    error VaultNotRegistered(address vault);
    error VaultInterfaceReadFailed(address target, bytes4 selector);
    error VaultBindingMismatch(address vault);
    error VaultStatusUnchanged(address vault, bool active);
    error PageSizeTooLarge(uint256 requested, uint256 maximum);
    error BlockNumberOverflow();
    error OwnershipRenunciationDisabled();

    event VaultRegistered(
        address indexed vault,
        uint256 indexed index,
        address indexed rangeManager,
        address dexPool,
        address token0,
        address token1,
        bytes32 protocolId,
        bytes32 strategyId,
        uint32 interfaceVersion
    );
    event VaultMetadataUpdated(address indexed vault, bytes32 protocolId, bytes32 strategyId, uint32 interfaceVersion);
    event VaultStatusChanged(address indexed vault, bool active);

    uint256 public immutable deploymentChainId;
    uint256 public activeVaultCount;

    address[] private _vaultAddresses;
    mapping(address => uint256) private _indexPlusOne;
    mapping(address => VaultRecord) private _records;
    mapping(address => address[]) private _marketVaults;
    mapping(address => address[]) private _marketAccountingVaults;
    mapping(address => uint256) private _marketAccountingIndexPlusOne;
    mapping(bytes32 => address) public poolForIdentity;
    error DuplicatePool(address registeredVault);

    /// Canonical storage key for a finalized proof from a registry of the same deployed family.
    function poolIdentitySlot(bytes32 identity) external pure returns(bytes32 slot) {
        assembly ("memory-safe") {
            mstore(0,identity)
            mstore(32,poolForIdentity.slot)
            slot := keccak256(0,64)
        }
    }

    function _poolIdentity(bytes32 protocol, bytes32 profile, address a, address b) private view returns (bytes32) {
        if (a > b) (a, b) = (b, a);
        return keccak256(abi.encode(deploymentChainId, protocol, profile, a, b));
    }

    function _claimIdentity(bytes32 key, address vault) private {
        address existing = poolForIdentity[key];
        if (existing != address(0)) revert DuplicatePool(existing);
        poolForIdentity[key] = vault;
    }
    event MarketAccountingSourceRemoved(address indexed market, address indexed vault);

    function marketVaultCount(address market) external view returns (uint256) {
        return _marketVaults[market].length;
    }

    function marketVaultAt(address market, uint256 index) external view returns (address) {
        return _marketVaults[market][index];
    }

    /// @notice Capital/depth accounting retains Active and Retiring sources.
    /// Only the source's authenticated terminal zero-position proof removes it.
    function marketAccountingVaultCount(address market) external view returns (uint256) {
        return _marketAccountingVaults[market].length;
    }

    function marketAccountingVaultAt(address market, uint256 index) external view returns (address) {
        return _marketAccountingVaults[market][index];
    }

    function _removeMarketAccountingSource(address vault) private {
        uint256 plusOne = _marketAccountingIndexPlusOne[vault];
        if (plusOne == 0) return;
        address market = _records[vault].dexPool;
        address[] storage list = _marketAccountingVaults[market];
        uint256 index = plusOne - 1;
        address last = list[list.length - 1];
        if (index != list.length - 1) {
            list[index] = last;
            _marketAccountingIndexPlusOne[last] = plusOne;
        }
        list.pop();
        delete _marketAccountingIndexPlusOne[vault];
        emit MarketAccountingSourceRemoved(market, vault);
    }

    struct GovernancePool {
        address engine;
        address hedge;
        bytes32 modelId;
        uint8 profile;
        uint8 lifecycle; // 0 Active, 1 Retiring, 2 Retired
        bool counted;
        bool safetyClosed;
    }

    address public localDepositorVoting;
    address public poolCatalogue;
    address public exposureJournal;
    bool public protocolConfigured;
    bool public protocolBootstrapSealed;
    bool private _everStarted;
    uint256 public investableSourceCount;

    // Preserve completed intervals too: a keeper can recover a closure and reopening
    // which both happened between two observations.
    struct SourceAvailabilityPeriod {
        uint64 closedAt;
        uint64 reopenedAt;
    }
    SourceAvailabilityPeriod[] public sourceAvailabilityPeriods;
    uint64 public noInvestableSourcesSince;
    uint64 public lastInvestableSourceReopenedAt;
    mapping(address => GovernancePool) public governancePools;

    struct ClosureReservation {
        bytes32 decisionId;
        uint64 revision;
    }
    uint64 public closureRevision = 1;
    uint256 public reservedClosures;
    uint256 public remoteReservedClosures;
    mapping(address => ClosureReservation) public closureReservations;
    mapping(bytes32 => bool) public closureDecisionSeen;
    address public chainGateway;

    struct RemotePool {
        uint256 chainId;
        address vault;
        bytes32 instanceId;
        bytes32 modelId;
        uint64 sourceRevision;
        uint8 lifecycle;
        bool counted;
    }
    mapping(bytes32 => RemotePool) public remotePools;
    mapping(bytes32 => bool) public remoteVaultRegistered;
    bytes32[] public remotePoolIds;
    mapping(bytes32 => ClosureReservation) public remoteClosureReservations;
    mapping(bytes32 => bool) public remoteClosureCommitted;
    mapping(address => uint64) public safetyClosureRevision;
    mapping(uint256 chain => uint256) public activePoolsOnChain;
    mapping(uint256 chain => uint256) public reservedRemoteOnChain;
    /// Earliest next collective capacity change, keyed by the actual chain-local vault.
    mapping(address vault => uint64) public nextCapacityChangeAt;
    mapping(address vault => address[5]) private _closureFloorPeers;
    error CapacityCooldown(uint64 nextAt);
    event RemotePoolRegistered(bytes32 indexed id, uint256 indexed chainId, address vault, bytes32 modelId);
    event RemotePoolLifecycle(bytes32 indexed id, uint8 lifecycle, bool safety, uint64 revision, bytes32 evidence);

    error ProtocolConfiguration();
    error GovernancePoolState();
    error ActivePoolFloor();
    event ProtocolConfigured(address voting, address catalogue, address journal);
    event PoolStarted(address indexed vault);
    event PoolRetiring(address indexed vault, bytes32 indexed decisionId, bool safety);
    event PoolRetired(address indexed vault);
    event ClosureReserved(address indexed vault, bytes32 indexed decisionId, uint64 revision);
    event ClosureReleased(address indexed vault, bytes32 indexed decisionId);

    function configureProtocol(address voting, address catalogue, address journal) external onlyOwner {
        if (
            protocolConfigured || _vaultAddresses.length != 0 || voting.code.length == 0 || catalogue.code.length == 0
                || journal.code.length == 0
        ) revert ProtocolConfiguration();
        localDepositorVoting = voting;
        poolCatalogue = catalogue;
        exposureJournal = journal;
        protocolConfigured = true;
        emit ProtocolConfigured(voting, catalogue, journal);
    }

    function sealProtocolBootstrap() external onlyOwner {
        if (!protocolConfigured || protocolBootstrapSealed) revert ProtocolConfiguration();
        protocolBootstrapSealed = true;
    }

    function configureChainGateway(address gateway) external onlyOwner {
        if (
            !protocolConfigured || protocolBootstrapSealed || chainGateway != address(0) || gateway.code.length == 0
                || IRegistryChainGateway(gateway).governance() != owner()
                || IRegistryChainGateway(gateway).registry() != address(this)
                || IRegistryChainGateway(gateway).catalogue() != poolCatalogue
        ) revert ProtocolConfiguration();
        chainGateway = gateway;
    }

    modifier onlyChainGateway() {
        if (msg.sender != chainGateway || chainGateway == address(0)) revert GovernancePoolState();
        _;
    }

    function remotePoolChain(bytes32 id) external view returns (uint256) {
        uint256 chain = remotePools[id].chainId;
        if (chain == 0) revert GovernancePoolState();
        return chain;
    }

    function remotePoolCount() external view returns (uint256) {
        return remotePoolIds.length;
    }

    function isRemoteCanonicalActive(bytes32 id) external view returns (bool) {
        RemotePool storage p = remotePools[id];
        return p.chainId != 0 && p.counted && p.lifecycle == 0;
    }

    function registerRemotePool(bytes32 id, uint256 chain, address vault, bytes32 instanceId, bytes32 modelId)
        external
        onlyChainGateway
    {
        if (
            chain == 0 || chain == block.chainid || vault == address(0) || instanceId == bytes32(0)
                || modelId == bytes32(0) || id != keccak256(abi.encode(chain, vault, instanceId))
                || remotePools[id].chainId != 0 || remoteVaultRegistered[keccak256(abi.encode(chain, vault))]
        ) revert GovernancePoolState();
        remoteVaultRegistered[keccak256(abi.encode(chain, vault))] = true;
        remotePools[id] = RemotePool(chain, vault, instanceId, modelId, 0, 0, false);
        remotePoolIds.push(id);
        _sourceAdded();
        emit RemotePoolRegistered(id, chain, vault, modelId);
    }

    function markRemotePoolStarted(bytes32 id) external onlyChainGateway {
        RemotePool storage p = remotePools[id];
        if (p.chainId == 0 || p.lifecycle != 0) revert GovernancePoolState();
        if (p.counted || remoteClosureCommitted[id]) return;
        p.counted = true;
        _everStarted = true;
        _incrementPoolCount(p.chainId);
        emit RemotePoolLifecycle(id, 0, false, p.sourceRevision, bytes32(0));
    }

    function reserveRemoteClosure(bytes32 id, bytes32 decisionId) external onlyChainGateway returns (uint64) {
        RemotePool storage p = remotePools[id];
        ClosureReservation storage r = remoteClosureReservations[id];
        if (
            !p.counted || p.lifecycle != 0 || decisionId == bytes32(0) || closureDecisionSeen[decisionId]
                || r.decisionId != bytes32(0)
        ) revert GovernancePoolState();
        if (activePoolsOnChain[p.chainId] <= MIN_ACTIVE_POOLS + reservedRemoteOnChain[p.chainId]) revert ActivePoolFloor();
        closureDecisionSeen[decisionId] = true;
        remoteClosureReservations[id] = ClosureReservation(decisionId, closureRevision);
        ++reservedClosures;
        ++remoteReservedClosures;
        ++reservedRemoteOnChain[p.chainId];
        return closureRevision;
    }

    function remoteClosureValid(bytes32 id, bytes32 decisionId, uint64 revision) public view returns (bool) {
        ClosureReservation storage r = remoteClosureReservations[id];
        RemotePool storage p = remotePools[id];
        bool committed = remoteClosureCommitted[id];
        return (p.counted || committed) && p.lifecycle == 0 && r.decisionId == decisionId && decisionId != bytes32(0)
            && r.revision == revision && revision == closureRevision
            && (committed ? activePoolsOnChain[p.chainId] >= MIN_ACTIVE_POOLS : activePoolsOnChain[p.chainId] > MIN_ACTIVE_POOLS);
    }

    /// @notice The first authenticated dispatch consumes its floor slot, before a remote effect can occur.
    function commitRemoteClosure(bytes32 id, bytes32 decisionId, uint64 revision) external onlyChainGateway {
        if (remoteClosureCommitted[id] || !remoteClosureValid(id,decisionId,revision)) revert GovernancePoolState();
        remoteClosureCommitted[id] = true;
        remotePools[id].counted = false;
        _decrementPoolCount(remotePools[id].chainId);
        _releaseRemoteSlot(remotePools[id].chainId);
    }

    function _releaseRemoteSlot(uint256 chain) private {
        --reservedClosures;
        --remoteReservedClosures;
        --reservedRemoteOnChain[chain];
    }

    /// @notice Records a final authenticated remote execution receipt, including
    /// a late acknowledgement after a concurrent Safe closure. Never grants a
    /// fresh permit from a stale revision; the Gateway must prove actual execution.
    function applyRemoteRetirement(bytes32 id, bytes32 decisionId, uint64 revision) external onlyChainGateway {
        ClosureReservation storage r = remoteClosureReservations[id];
        RemotePool storage p = remotePools[id];
        if (
            r.decisionId != decisionId || decisionId == bytes32(0) || r.revision != revision || p.chainId == 0
                || p.lifecycle == 2 || !remoteClosureCommitted[id]
        ) {
            revert GovernancePoolState();
        }
        delete remoteClosureReservations[id];
        delete remoteClosureCommitted[id];
        if (p.lifecycle == 0) --investableSourceCount;
        p.lifecycle = 1;
        _recordUnavailable();
        emit RemotePoolLifecycle(id, 1, false, p.sourceRevision, decisionId);
    }

    /// @notice No timeout or company cancellation can free an in-flight slot.
    /// A received adapter must prove its nonce irreversibly cannot execute.
    function acknowledgeRemoteNonExecution(bytes32 id, bytes32 decisionId, uint64 revision, bytes32 evidence)
        external
        onlyChainGateway
    {
        ClosureReservation storage r = remoteClosureReservations[id];
        if (r.decisionId != decisionId || decisionId == bytes32(0) || r.revision != revision || evidence == bytes32(0))
        {
            revert GovernancePoolState();
        }
        delete remoteClosureReservations[id];
        if (remoteClosureCommitted[id]) {
            delete remoteClosureCommitted[id];
            if (remotePools[id].lifecycle == 0) {
                remotePools[id].counted = true;
                _incrementPoolCount(remotePools[id].chainId);
            }
        } else {
            _releaseRemoteSlot(remotePools[id].chainId);
        }
        emit RemotePoolLifecycle(id, remotePools[id].lifecycle, false, remotePools[id].sourceRevision, evidence);
    }

    function notifyRemoteSafety(bytes32 id, uint64 revision, bytes32 evidence) external onlyChainGateway {
        RemotePool storage p = remotePools[id];
        if (p.chainId == 0 || evidence == bytes32(0)) revert GovernancePoolState();
        if (revision <= p.sourceRevision || p.lifecycle != 0) return;
        p.sourceRevision = revision;
        if (p.counted) {
            p.counted = false;
            _decrementPoolCount(p.chainId);
        }
        if (p.lifecycle == 0) --investableSourceCount;
        p.lifecycle = 1;
        ++closureRevision;
        reservedClosures = remoteReservedClosures;
        _recordUnavailable();
        emit RemotePoolLifecycle(id, 1, true, revision, evidence);
    }

    function finalizeRemoteRetirement(bytes32 id) external onlyChainGateway {
        RemotePool storage p = remotePools[id];
        if (p.lifecycle != 1) revert GovernancePoolState();
        p.lifecycle = 2;
        emit RemotePoolLifecycle(id, 2, false, p.sourceRevision, bytes32(0));
    }

    function registerBootstrapVault(
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 interfaceVersion
    ) external onlyOwner {
        if (!protocolConfigured || protocolBootstrapSealed) revert ProtocolConfiguration();
        _installGovernanceVault(vault, engine, hedge, modelId, profile, protocolId, interfaceVersion, false);
    }

    function installApprovedVault(
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 interfaceVersion
    ) external onlyOwner {
        if (!protocolConfigured) revert ProtocolConfiguration();
        _installGovernanceVault(vault, engine, hedge, modelId, profile, protocolId, interfaceVersion, true);
    }

    function _installGovernanceVault(
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 interfaceVersion,
        bool enforceCompanyReserve
    ) private {
        if (
            modelId == bytes32(0) || profile > 2 || engine.code.length == 0
                || (profile == 1 ? hedge.code.length == 0 : hedge != address(0))
        ) revert ProtocolConfiguration();
        bytes32 strategy = profile == 0 ? STRATEGY_EXPOSED : profile == 1 ? STRATEGY_DELTA_NEUTRAL : STRATEGY_STABLE;
        IRegistryGovernanceVault v = IRegistryGovernanceVault(vault);
        address manager = _readAddress(vault, ILiquidHubVaultRegistryTarget.rangeManager.selector);
        if (_readWord(vault, IRegistryGovernanceVault.installationSealed.selector) != 1
            || _readAddress(vault, IRegistryGovernanceVault.technicalGovernance.selector) != owner()
            || _readAddress(vault, IRegistryGovernanceVault.governanceRegistry.selector) != address(this)
            || _readAddress(vault, IRegistryGovernanceVault.depositorVoting.selector) != localDepositorVoting
            || _readAddress(vault, IRegistryGovernanceVault.governanceExposureJournal.selector) != exposureJournal
            || _readAddress(manager, IRegistryStrategyManager.strategyEngine.selector) != engine
            || _readWord(engine, IRegistryStrategyEngine.profile.selector) != profile
            || _readAddress(engine, IRegistryStrategyEngine.rangeManager.selector) != manager
            || _readAddress(engine, IRegistryStrategyEngine.depositorVoting.selector) != localDepositorVoting
        ) revert ProtocolConfiguration();
        _registerVault(vault, protocolId, strategy, interfaceVersion, false, enforceCompanyReserve);
        governancePools[vault] = GovernancePool(engine, hedge, modelId, profile, 0, false, false);
        _sourceAdded();
        v.applyGovernanceLifecycle(0, bytes32(0));
    }

    function _sourceAdded() private {
        if (investableSourceCount == 0 && _everStarted) {
            lastInvestableSourceReopenedAt = uint64(block.timestamp);
            uint256 length = sourceAvailabilityPeriods.length;
            if (length != 0 && sourceAvailabilityPeriods[length - 1].reopenedAt == 0) {
                sourceAvailabilityPeriods[length - 1].reopenedAt = uint64(block.timestamp);
            }
        }
        ++investableSourceCount;
    }

    function _emitRegistered(address vault, uint256 index) private {
        VaultRecord storage r = _records[vault];
        emit VaultRegistered(
            vault, index, r.rangeManager, r.dexPool, r.token0, r.token1, r.protocolId, r.strategyId, r.interfaceVersion
        );
    }

    function isDepositorVotingPool(address vault, address engine, address hedge, bytes32 modelId)
        external
        view
        returns (bool)
    {
        GovernancePool storage p = governancePools[vault];
        return protocolConfigured && _indexPlusOne[vault] != 0 && p.lifecycle != 2 && p.modelId == modelId
            && p.engine == engine && p.hedge == hedge;
    }

    function markPoolStarted(address vault) public {
        GovernancePool storage p = governancePools[vault];
        if (!protocolConfigured || _indexPlusOne[vault] == 0 || p.lifecycle != 0 || p.safetyClosed) {
            revert GovernancePoolState();
        }
        if (p.counted) return;
        if (!IRegistryGovernanceVault(vault).initialPositionEstablished()) revert GovernancePoolState();
        p.counted = true;
        _everStarted = true;
        _incrementPoolCount(deploymentChainId);
        emit PoolStarted(vault);
    }

    function _incrementPoolCount(uint256 chain) private {
        ++activeVaultCount;
        ++activePoolsOnChain[chain];
    }

    function _decrementPoolCount(uint256 chain) private {
        --activeVaultCount;
        --activePoolsOnChain[chain];
    }

    function isCanonicalActive(address vault) public view returns (bool) {
        GovernancePool storage p = governancePools[vault];
        return _indexPlusOne[vault] != 0 && p.counted && p.lifecycle == 0 && !p.safetyClosed;
    }

    /// Called atomically with the tier application by the governor or its chain-local coordinator.
    function recordCapacityChange(address vault) external onlyOwner {
        if (!protocolBootstrapSealed || !isCanonicalActive(vault)) revert GovernancePoolState();
        uint64 nextAt = nextCapacityChangeAt[vault];
        if (block.timestamp < nextAt) revert CapacityCooldown(nextAt);
        nextCapacityChangeAt[vault] = uint64(block.timestamp + 30 days);
    }

    function noInvestableSources() external view returns (bool) {
        return _everStarted && investableSourceCount == 0;
    }

    /// @notice Anyone can point to five other deposit-open pools if the registry's bounded
    /// look-up misses them. This confers no authority and their live state is rechecked.
    function provideClosureFloorPeers(address vault, address[5] calldata peers) external {
        if (!isCanonicalActive(vault)) revert GovernancePoolState();
        FloorQuote[5] memory budgets;
        for (uint256 i; i < peers.length; ++i) {
            if (!_addFloorPeer(vault, peers[i], EXPLICIT_FLOOR_PEER_GAS, budgets, i)) revert ActivePoolFloor();
            for (uint256 j; j < i; ++j) if (peers[i] == peers[j]) revert ActivePoolFloor();
        }
        _closureFloorPeers[vault] = peers;
    }

    struct FloorQuote {
        uint256 unitsWad;
        uint256 tokenIndex;
        uint256 price0;
        uint256 price1;
        uint256 headroom;
        address market;
    }

    // USD8. A legal whole-token amount may round up by less than one cent.
    uint256 public constant MAX_FLOOR_MINIMUM_USD8 = 100e8;

    function _addFloorPeer(address vault, address peer, uint256 limit, FloorQuote[5] memory selected, uint256 count)
        private view returns (bool) {
        if (peer == vault || !isCanonicalActive(peer)) return false;
        ClosureReservation storage r = closureReservations[peer];
        if (r.revision == closureRevision && r.decisionId != bytes32(0)) return false;
        (uint256 length, uint256 nominal) = _probeWord(peer, IRegistryGovernanceVault.minDepositUSD.selector, 30_000);
        if (length != 32 || nominal == 0 || nominal > MAX_FLOOR_MINIMUM_USD8) return false;
        FloorQuote memory quote = selected[count];
        bytes4 selector = IRegistryGovernanceVault.minimumDepositQuote.selector;
        bool valid;
        assembly ("memory-safe") {
            let available := shr(1, gas())
            if lt(available, limit) { limit := available }
            mstore(0, selector)
            let success := staticcall(limit, peer, 0, 4, quote, 160)
            valid := and(success, eq(returndatasize(), 160))
        }
        if (!valid || quote.unitsWad == 0 || quote.unitsWad > type(uint128).max || quote.tokenIndex > 1
            || quote.price0 == 0 || quote.price0 > type(uint128).max || quote.price1 == 0
            || quote.price1 > type(uint128).max) return false;
        uint256 unitPrice = quote.tokenIndex == 0 ? quote.price0 : quote.price1;
        if (quote.unitsWad * unitPrice >= (MAX_FLOOR_MINIMUM_USD8 + 1e6) * 1e18) return false;
        quote.market = _records[peer].dexPool;
        return _fitsMarket(selected, count, quote);
    }

    function _fitsMarket(FloorQuote[5] memory selected, uint256 count, FloorQuote memory quote)
        private pure returns (bool) {
        uint256 price0 = quote.price0;
        uint256 price1 = quote.price1;
        uint256 room = quote.headroom;
        for (uint256 i; i < count; ++i) {
            FloorQuote memory prior = selected[i];
            if (prior.market != quote.market) continue;
            if (prior.price0 > price0) price0 = prior.price0;
            if (prior.price1 > price1) price1 = prior.price1;
            if (prior.headroom < room) room = prior.headroom;
        }
        // Every member's minimum must fit whichever peer receives the last deposit.
        // Round each contribution up: adding to an existing queue can carry a fractional USD8.
        for (uint256 i; i <= count; ++i) {
            FloorQuote memory item = selected[i];
            if (item.market != quote.market) continue;
            uint256 value = (item.unitsWad * (item.tokenIndex == 0 ? price0 : price1) - 1) / 1e18 + 1;
            if (value > room) return false;
            room -= value;
        }
        return true;
    }

    /// Checked after applying an HF target, in the same transaction. An unavailable
    /// quote can never substitute for five other investable pools on this chain.
    function requireHfDepositFloor(address vault) external view {
        if (!isCanonicalActive(vault)) return;
        FloorQuote[5] memory quote;
        if (!_addFloorPeer(address(0), vault, EXPLICIT_FLOOR_PEER_GAS, quote, 0)) requireDepositFloor(vault);
    }

    function requireDepositFloor(address vault) public view {
        address[5] storage peers = _closureFloorPeers[vault];
        if (peers[0] != address(0)) {
            FloorQuote[5] memory suggested;
            uint256 i;
            while (i < peers.length && _addFloorPeer(vault, peers[i], EXPLICIT_FLOOR_PEER_GAS, suggested, i)) ++i;
            if (i == peers.length) return;
        }
        uint256 length = _vaultAddresses.length;
        uint256 stop = length > FLOOR_SEARCH_WINDOW ? length - FLOOR_SEARCH_WINDOW : 0;
        FloorQuote[5] memory scanned;
        uint256 open;
        while (length > stop) {
            if (_addFloorPeer(vault, _vaultAddresses[--length], SCANNED_FLOOR_PEER_GAS, scanned, open) && ++open == MIN_ACTIVE_POOLS) return;
        }
        revert ActivePoolFloor();
    }

    function sourceAvailabilityCount() external view returns (uint256) {
        return sourceAvailabilityPeriods.length;
    }

    function reserveClosure(address vault, bytes32 decisionId) external onlyOwner {
        ClosureReservation storage r = closureReservations[vault];
        if (decisionId == bytes32(0) || !isCanonicalActive(vault)) {
            revert GovernancePoolState();
        }
        // The current reservation is idempotent. A stale reservation for this
        // exact decision/vault may be received again after a Safe revision, but
        // a consumed or explicitly released decision has no remaining binding
        // and can never be replayed, moved to another vault or resurrected.
        if (r.decisionId == decisionId && r.revision == closureRevision) {
            requireDepositFloor(vault);
            return;
        }
        if (
            (closureDecisionSeen[decisionId] && r.decisionId != decisionId)
                || (r.decisionId != bytes32(0) && r.revision == closureRevision)
        ) revert GovernancePoolState();
        requireDepositFloor(vault);
        closureDecisionSeen[decisionId] = true;
        closureReservations[vault] = ClosureReservation(decisionId, closureRevision);
        ++reservedClosures;
        emit ClosureReserved(vault, decisionId, closureRevision);
    }

    function releaseClosure(address vault, bytes32 decisionId) external onlyOwner {
        ClosureReservation memory r = closureReservations[vault];
        if (r.decisionId != decisionId || decisionId == bytes32(0)) revert GovernancePoolState();
        if (r.revision == closureRevision) --reservedClosures;
        delete closureReservations[vault];
        // The released decision cannot be reused after the slot is returned.
        emit ClosureReleased(vault, decisionId);
    }

    function governanceRetire(address vault, bytes32 decisionId) external onlyOwner {
        GovernancePool storage p = governancePools[vault];
        if (!protocolConfigured || !isCanonicalActive(vault) || decisionId == bytes32(0)) {
            revert GovernancePoolState();
        }
        ClosureReservation memory reservation = closureReservations[vault];
        if (reservation.decisionId != decisionId || reservation.revision != closureRevision) {
            revert GovernancePoolState();
        }
        --reservedClosures;
        delete closureReservations[vault];
        _applyRetirement(vault, decisionId, p);
    }

    /// @notice The canonical remote coordinator has already proved the final
    /// Arbitrum decision. Recheck the destination count against any intervening Safe closure.
    /// This port never exists for Arbitrum's local governance and grants no
    /// Safe, owner rotation, Treasury or strategy-setting permission.
    function applyAuthenticatedRemoteRetirement(address vault, bytes32 decisionId) external onlyOwner {
        GovernancePool storage p = governancePools[vault];
        if (deploymentChainId == 42161 || !protocolConfigured || owner().code.length == 0
            || IAuthenticatedRemoteGovernor(owner()).sourceChainId() != 42161
            || IAuthenticatedRemoteGovernor(owner()).registry() != address(this)
            || decisionId == bytes32(0) || closureDecisionSeen[decisionId]
            || !isCanonicalActive(vault)) revert GovernancePoolState();
        closureDecisionSeen[decisionId] = true;
        _applyRetirement(vault, decisionId, p);
    }

    function _applyRetirement(address vault, bytes32 decisionId, GovernancePool storage p) private {
        requireDepositFloor(vault);
        _markLocalRetiring(vault, p);
        IRegistryGovernanceVault(vault).applyGovernanceLifecycle(1, decisionId);
        emit VaultStatusChanged(vault, false);
        emit PoolRetiring(vault, decisionId, false);
    }

    /// @notice The sealed Vault alone reports its Safe-triggered local safety closure.
    /// No external calls or remote acknowledgements can obstruct this notification.
    function notifySafetyClosure() external {
        if (!protocolConfigured || _indexPlusOne[msg.sender] == 0) return;
        GovernancePool storage p = governancePools[msg.sender];
        if (p.safetyClosed || p.lifecycle == 2) return;
        p.safetyClosed = true;
        safetyClosureRevision[msg.sender] = ++closureRevision;
        reservedClosures = remoteReservedClosures;
        _markLocalRetiring(msg.sender, p);
        emit VaultStatusChanged(msg.sender, false);
        emit PoolRetiring(msg.sender, bytes32(0), true);
    }

    function _markLocalRetiring(address vault, GovernancePool storage p) private {
        if (p.counted) {
            p.counted = false;
            _decrementPoolCount(deploymentChainId);
        }
        if (p.lifecycle == 0) --investableSourceCount;
        _recordUnavailable();
        p.lifecycle = 1;
        _records[vault].active = false;
        _records[vault].updatedAtBlock = _safeBlockNumber();
    }

    function _recordUnavailable() private {
        if (_everStarted && investableSourceCount == 0) {
            uint256 length = sourceAvailabilityPeriods.length;
            // Repeated authenticated safety revisions and delayed retirement
            // receipts must not create overlapping open intervals. Otherwise
            // reopening only the newest interval could leave an older one open.
            if (length != 0 && sourceAvailabilityPeriods[length - 1].reopenedAt == 0) return;
            noInvestableSourcesSince = uint64(block.timestamp);
            sourceAvailabilityPeriods.push(SourceAvailabilityPeriod(uint64(block.timestamp), 0));
        }
    }

    function governanceFinalizeRetired(address vault) external {
        GovernancePool storage p = governancePools[vault];
        if (_indexPlusOne[vault] == 0 || p.lifecycle != 1) revert GovernancePoolState();
        IRegistryGovernanceVault(vault).applyGovernanceLifecycle(2, bytes32(0));
        p.lifecycle = 2;
        VaultRecord storage record = _records[vault];
        delete poolForIdentity[_poolIdentity(record.protocolId, record.strategyId, record.token0, record.token1)];
        _removeMarketAccountingSource(vault);
        emit PoolRetired(vault);
    }

    constructor(address initialOwner) {
        if (initialOwner == address(0)) revert ZeroAddress();
        deploymentChainId = block.chainid;
        _transferOwnership(initialOwner);
    }

    function registerVault(address vault, bytes32 protocolId, bytes32 strategyId, uint32 interfaceVersion)
        external
        onlyOwner
    {
        if (protocolConfigured) revert ProtocolConfiguration();
        _registerVault(vault, protocolId, strategyId, interfaceVersion, true, false);
    }

    function _registerVault(
        address vault,
        bytes32 protocolId,
        bytes32 strategyId,
        uint32 interfaceVersion,
        bool countImmediately,
        bool enforceCompanyReserve
    ) private {
        if (vault == address(0)) revert ZeroAddress();
        if (_indexPlusOne[vault] != 0) revert VaultAlreadyRegistered(vault);
        _validateMetadata(protocolId, strategyId, interfaceVersion);

        (address rangeManager, address dexPool, address token0, address token1) = _validatedBindings(vault);
        _claimIdentity(_poolIdentity(protocolId, strategyId, token0, token1), vault);
        uint256 count = _marketAccountingVaults[dexPool].length;
        if (count >= MAX_MARKET_ACCOUNTING_VAULTS
            || (enforceCompanyReserve && count >= MAX_MARKET_ACCOUNTING_VAULTS - COMPANY_MARKET_RESERVE
                && !IRegistryInstallationAuthority(owner()).companyInstalled(vault)))
            revert MarketAccountingCapacity(dexPool);
        uint64 currentBlock = _safeBlockNumber();
        uint256 index = _vaultAddresses.length;

        _vaultAddresses.push(vault);
        _marketVaults[dexPool].push(vault);
        _marketAccountingVaults[dexPool].push(vault);
        _marketAccountingIndexPlusOne[vault] = _marketAccountingVaults[dexPool].length;
        _indexPlusOne[vault] = index + 1;
        _records[vault] = VaultRecord({
            vault: vault,
            rangeManager: rangeManager,
            dexPool: dexPool,
            token0: token0,
            token1: token1,
            protocolId: protocolId,
            strategyId: strategyId,
            interfaceVersion: interfaceVersion,
            registeredAtBlock: currentBlock,
            updatedAtBlock: currentBlock,
            active: true
        });
        if (countImmediately) {
            _incrementPoolCount(deploymentChainId);
        }

        _emitRegistered(vault, index);
    }

    function updateVaultMetadata(address vault, bytes32 protocolId, bytes32 strategyId, uint32 interfaceVersion)
        external
        onlyOwner
    {
        VaultRecord storage record = _registeredRecord(vault);
        if (
            protocolConfigured
                && (record.protocolId != protocolId
                    || record.strategyId != strategyId
                    || record.interfaceVersion != interfaceVersion)
        ) revert ProtocolConfiguration();
        _validateMetadata(protocolId, strategyId, interfaceVersion);

        if (record.protocolId != protocolId || record.strategyId != strategyId) {
            _claimIdentity(_poolIdentity(protocolId, strategyId, record.token0, record.token1), vault);
            delete poolForIdentity[_poolIdentity(record.protocolId, record.strategyId, record.token0, record.token1)];
        }
        record.protocolId = protocolId;
        record.strategyId = strategyId;
        record.interfaceVersion = interfaceVersion;
        record.updatedAtBlock = _safeBlockNumber();

        emit VaultMetadataUpdated(vault, protocolId, strategyId, interfaceVersion);
    }

    function setVaultActive(address vault, bool active) external onlyOwner {
        if (protocolConfigured) revert ProtocolConfiguration();
        VaultRecord storage record = _registeredRecord(vault);
        if (record.active == active) revert VaultStatusUnchanged(vault, active);

        if (active) {
            (address rangeManager, address dexPool, address token0, address token1) = _validatedBindings(vault);
            if (
                rangeManager != record.rangeManager || dexPool != record.dexPool || token0 != record.token0
                    || token1 != record.token1
            ) {
                revert VaultBindingMismatch(vault);
            }
            _incrementPoolCount(deploymentChainId);
        } else {
            _decrementPoolCount(deploymentChainId);
        }

        record.active = active;
        record.updatedAtBlock = _safeBlockNumber();
        emit VaultStatusChanged(vault, active);
    }

    function isRegistered(address vault) external view returns (bool) {
        return _indexPlusOne[vault] != 0;
    }

    function vaultCount() external view returns (uint256) {
        return _vaultAddresses.length;
    }

    function vaultAt(uint256 index) external view returns (address) {
        return _vaultAddresses[index];
    }

    function getVault(address vault) external view returns (VaultRecord memory) {
        if (_indexPlusOne[vault] == 0) revert VaultNotRegistered(vault);
        return _records[vault];
    }

    function getVaults(uint256 offset, uint256 limit) external view returns (VaultRecord[] memory page) {
        if (limit > MAX_PAGE_SIZE) revert PageSizeTooLarge(limit, MAX_PAGE_SIZE);

        uint256 length = _vaultAddresses.length;
        if (offset >= length || limit == 0) return new VaultRecord[](0);

        uint256 remaining = length - offset;
        uint256 pageLength = limit < remaining ? limit : remaining;
        page = new VaultRecord[](pageLength);
        for (uint256 i; i < pageLength; ++i) {
            page[i] = _records[_vaultAddresses[offset + i]];
        }
    }

    function transferOwnership(address newOwner) public override onlyOwner {
        if (protocolConfigured) revert ProtocolConfiguration();
        if (newOwner == address(0)) revert ZeroAddress();
        super.transferOwnership(newOwner);
    }

    function renounceOwnership() public pure override {
        revert OwnershipRenunciationDisabled();
    }

    function _registeredRecord(address vault) private view returns (VaultRecord storage record) {
        if (_indexPlusOne[vault] == 0) revert VaultNotRegistered(vault);
        return _records[vault];
    }

    function _validateMetadata(bytes32 protocolId, bytes32 strategyId, uint32 interfaceVersion) private pure {
        if (protocolId == bytes32(0) || strategyId == bytes32(0)) revert InvalidMetadata();
        if (interfaceVersion == 0) revert InvalidInterfaceVersion();
    }

    function _validatedBindings(address vault)
        private
        view
        returns (address rangeManager, address dexPool, address token0, address token1)
    {
        _requireContract(vault);

        rangeManager = _readAddress(vault, ILiquidHubVaultRegistryTarget.rangeManager.selector);
        token0 = _readAddress(vault, ILiquidHubVaultRegistryTarget.token0.selector);
        token1 = _readAddress(vault, ILiquidHubVaultRegistryTarget.token1.selector);
        _readWord(vault, ILiquidHubVaultRegistryTarget.totalShares.selector);

        if (token0 == token1) revert VaultBindingMismatch(vault);
        _requireContract(rangeManager);
        _requireContract(token0);
        _requireContract(token1);

        dexPool = _readAddress(rangeManager, ILiquidHubRangeManagerRegistryTarget.pool.selector);
        address managerVault = _readAddress(rangeManager, ILiquidHubRangeManagerRegistryTarget.vault.selector);
        _requireContract(dexPool);
        if (managerVault != vault || !_matchingPair(rangeManager, token0, token1) || !_matchingPair(dexPool, token0, token1)) {
            revert VaultBindingMismatch(vault);
        }
    }

    function _matchingPair(address component, address token0, address token1) private view returns (bool) {
        return _readAddress(component, IDexPoolRegistryTarget.token0.selector) == token0
            && _readAddress(component, IDexPoolRegistryTarget.token1.selector) == token1;
    }

    function _requireContract(address target) private view {
        if (target == address(0)) revert ZeroAddress();
        if (target.code.length == 0) revert InvalidContract(target);
    }

    function _readAddress(address target, bytes4 selector) private view returns (address value) {
        uint256 word = _readWord(target, selector);
        value = address(uint160(word));
        if (uint160(value) != word) revert VaultInterfaceReadFailed(target, selector);
        if (value == address(0)) revert ZeroAddress();
    }

    function _readWord(address target, bytes4 selector) private view returns (uint256 word) {
        uint256 length;
        (length, word) = _probeWord(target, selector, gasleft());
        if (length < ABI_WORD_SIZE) revert VaultInterfaceReadFailed(target, selector);
    }

    function _probeWord(address target, bytes4 selector, uint256 gasLimit) private view
        returns (uint256 length, uint256 word) {
        assembly ("memory-safe") {
            mstore(0, selector)
            let ok := staticcall(gasLimit, target, 0, 4, 0, 32)
            length := mul(ok, returndatasize())
            word := mload(0)
        }
    }

    function _safeBlockNumber() private view returns (uint64) {
        if (block.number > type(uint64).max) revert BlockNumberOverflow();
        return uint64(block.number);
    }
}

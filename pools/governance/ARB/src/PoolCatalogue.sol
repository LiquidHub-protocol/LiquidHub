// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard}from "./GovernanceTreasuryInstallationGuard.sol";
import {GovernanceExecutionLib} from "./GovernanceExecutionLib.sol";
import {GovernanceCatalogueSafetyLib} from "./GovernanceCatalogueSafetyLib.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {IApprovedPoolFactory, ITechnicalGovernance} from "./interfaces/IGovernanceIntegration.sol";
import {ElectorateSnapshots} from "./ElectorateSnapshots.sol";
import {GovernanceAdmissionRegistry} from "./GovernanceAdmissionRegistry.sol";
import {PoolExternalAddressReview} from "./PoolExternalAddressReview.sol";

/// @notice Independent founder publication lane, constitution-bound governed
/// publications and voted one-use pool authorizations.
/// No delegatecall or general execution role.
interface IProtectionGovernance is ITechnicalGovernance {
    function liveMandates() external view returns (uint256);
    function membership() external view returns (address);
    function createProtectionSnapshot() external returns (uint256);
    function electorateSnapshots() external view returns (address);
}

interface IMembershipSnapshot {
    function eligibleSeatAt(uint256 seat, uint64 atBlock) external view returns (bool);
    function hasBindingElectorate() external view returns (bool);
}

interface IChainReceiverBinding {
    function gateway() external view returns (address);
    function remoteChainId() external view returns (uint256);
}

interface IFounderSafeBinding {
    function founder() external view returns (address);
    function catalogue() external view returns (address);
}

interface IPreparingTreasuryFactory {
    function isPreparingSource(bytes32 instanceId, address vault) external view returns (bool);
}

contract PoolCatalogue {
    uint64 public constant START_BUDGET = 30 days;
    uint64 public constant INSTALL_BUDGET = 7 days;
    uint64 public constant PROTECTION_WINDOW = 1 days;
    uint64 public constant PROTECTION_LENGTH = T.PROTECTION_LENGTH;
    address public immutable founder;
    address public immutable bootstrap;
    address public governance;
    bool public installationSealed;
    GovernanceAdmissionRegistry public admissionRegistry;
    PoolExternalAddressReview public immutable externalAddressReview;
    mapping(bytes32=>bool)public sourceProofReceipts;
    mapping(bytes32 => bool) public governedModels;
    mapping(address => bool) public governedFactories;
    uint64 private _admissionNonce;

    struct PublishedModel {
        T.ModelPublication publication;
        uint64 admission;
        bool admitted;
        bool retired;
    }

    struct Factory {
        bytes32 codeHash;
        uint64 admission;
        bool published;
        bool admitted;
        bool retired;
    }

    struct Protection {
        bytes32 modelId;
        uint64 openedAt;
        uint64 startedAt;
        uint64 endedAt;
        uint256 electorate;
        uint256 approvals;
        uint256 epoch;
        uint64 snapshotBlock;
        uint256 snapshotId;
        bool used;
        bytes32 subject;
        bytes32 evidence;
        uint8 reason;
        bytes32 alternative;
    }
    mapping(bytes32 => PublishedModel) private _models;
    mapping(address => Factory) public factories;
    mapping(bytes32 => T.InstanceAuthorization) private _authorizations;
    mapping(bytes32 => address) public installationReceiver;
    mapping(bytes32 => bytes32) private _installationReceiverHash;
    bytes32[] public instanceIds;
    bytes32[] public modelIds;
    mapping(bytes32 => Protection) public protections;
    mapping(bytes32 => mapping(uint256 => uint256)) private _protectionApprovedEpoch;
    mapping(address => bool) public isActivatedVault;
    mapping(uint256 => address) public chainReceivers;
    mapping(uint256 => mapping(address => bytes32)) public receiverPublications;
    mapping(uint256 => bytes32) public receiverAdmissionHash;
    mapping(uint256 => uint64) public receiverAdmission;
    mapping(uint256 => uint64) private _canonicalPredecessorAdmission;
    mapping(uint256 => mapping(address => bool)) public retiredReceivers;
    address public chainGateway;
    mapping(bytes32 => uint256) private _incidentApprovals;
    mapping(bytes32 => bool) private _remoteActivatedVault;
    mapping(bytes32 => bool) public decisionConsumed;
    mapping(bytes32 => bytes) private _configurations;
    mapping(bytes32 => bytes32[]) private _groupModels;
    mapping(address => bytes32[]) private _factoryModels;
    mapping(uint256 => uint8) public supportedProfiles;
    mapping(bytes32 => bool) public quarantined;
    // Only a completed governance/registry installation proves a route.
    // A factory's self-attested activate() is not sufficient.
    mapping(bytes32 => uint256) public activatedModelCount;
    mapping(bytes32 => uint64) public installationFinalizedAt;
    /// @notice A finalized instance whose exact configuration can demonstrate model continuity.
    mapping(bytes32 => bytes32) public protectionWitness;

    /// Even epochs disable collective approvals. Every transition invalidates old ballot payloads.
    uint256 public dependencyVotingEpoch;
    event DependencyVotingChanged(bool enabled, uint256 indexed epoch);

    function setDependencyVoting(bool enabled) external {
        _changeDependencyVoting(enabled);
        if (enabled) {
            uint256[100] memory ids;
            for (uint256 i; i < 100; ++i) ids[i] = i + 1;
            if (!GovernanceExecutionLib.hasEligibleSeats(governance, ids)) revert InvalidState();
        }
    }

    function enableDependencyVotingWithSeats(uint256[100] calldata seatIds) external {
        _changeDependencyVoting(true);
        if (!GovernanceExecutionLib.hasEligibleSeats(governance, seatIds)) revert InvalidState();
    }

    function _requireFounder() private view {
        if (msg.sender != founder) revert Unauthorized();
    }

    function _changeDependencyVoting(bool enabled) private {
        _requireFounder();
        if (enabled == (dependencyVotingEpoch % 2 == 1) || (enabled && !installationSealed)) revert InvalidState();
        emit DependencyVotingChanged(enabled, ++dependencyVotingEpoch);
    }

    function _dependencyBallot(bytes calldata payload) private view returns (bytes32 modelId, bytes32 hash, bytes32 digest) {
        if (payload.length != 128) revert InvalidPublication();
        uint256 epoch;
        (modelId, hash, epoch, digest) = abi.decode(payload, (bytes32, bytes32, uint256, bytes32));
        if (epoch % 2 == 0 || epoch != dependencyVotingEpoch
            || IProtectionGovernance(governance).liveMandates() < 100) revert InvalidPublication();
        PublishedModel storage m = _models[modelId];
        if (!m.admitted || m.retired || !_factoryValid(m.publication.factory) || !_modelCodeValid(m.publication)
            || isQuarantined(modelId) || protectedNow(modelId)) revert InvalidPublication();
        GovernanceExecutionLib.validateDependencyDossier(m.publication, _configurations[hash]);
    }

    function finalizedInstallation(bytes32 id) external view returns (bool) {
        return installationFinalizedAt[id] != 0;
    }

    error Unauthorized();
    error InvalidPublication();
    error InvalidState();
    error Expired();
    error Suspended();
    event FactoryPublished(address indexed factory, bytes32 codeHash);
    event ModelPublished(
        bytes32 indexed modelId, bytes32 indexed fingerprint, address indexed factory, T.Profile profile
    );
    event AdmissionChanged(bytes32 indexed id, address indexed factory, bool admitted, uint64 admission);
    event InstanceAuthorized(
        bytes32 indexed instanceId, bytes32 indexed modelId, bytes32 indexed decisionId, uint64 eta
    );
    event InstanceReserved(bytes32 indexed instanceId, bytes32 indexed suiteId, address firstComponent);
    event InstanceActivated(bytes32 indexed instanceId, address indexed vault, bytes32 installationHash);
    event InstanceTerminated(bytes32 indexed instanceId, T.InstanceState state);
    event ProtectionApproved(bytes32 indexed fingerprint, uint256 indexed seat, uint256 count, uint256 threshold);
    event ProtectionStarted(bytes32 indexed fingerprint, uint64 startedAt, uint64 endedAt);
    event RiskReported(address indexed reporter, bytes32 indexed fingerprint, bytes32 evidenceDigest);
    event ConfigurationPublished(bytes32 indexed hash, bytes configuration);
    event ChainReceiverAdmitted(uint256 indexed chainId, address indexed receiver);
    event ModelQuarantine(bytes32 indexed modelId, bool blocked, uint8 reason, bytes32 evidence);

    constructor(address founder_, address bootstrap_,GovernanceTreasuryInstallationGuard treasuryGuard_) {
        require(founder_ != address(0) && bootstrap_ != address(0));
        founder = founder_;
        bootstrap = bootstrap_;
        admissionRegistry = new GovernanceAdmissionRegistry(bootstrap_, founder_, address(this),treasuryGuard_);
        externalAddressReview = GovernanceCatalogueSafetyLib.createExternalAddressReview(founder_);
    }

    function assertGovernedEconomics(address registry,address bounty,address vault,address engine,address hedge,bytes32 instanceId)
        external view {
        if(msg.sender!=governance)revert Unauthorized();
        admissionRegistry.treasuryInstallationGuard().assertAuthorizedPool(
            founder,governance,address(this),registry,bounty,vault,engine,hedge,instanceId);
    }

    function configureGovernance(address governance_) external {
        if (
            msg.sender != bootstrap || installationSealed || governance != address(0) || governance_.code.length == 0
                || IFounderSafeBinding(governance_).founder() != founder
                || IFounderSafeBinding(governance_).catalogue() != address(this)
        ) {
            revert Unauthorized();
        }
        governance = governance_;
    }

    function sealInstallation() external {
        if (msg.sender != bootstrap || installationSealed || governance == address(0)) revert Unauthorized();
        installationSealed = true;
    }

    function publishFactory(address factory) external {
        _requireFounder();
        if(factory.code.length==0)revert Unauthorized();
        Factory storage previous=factories[factory];
        if(previous.published)revert Unauthorized();
        admissionRegistry.assertFactoryBindings(factory);
        uint64 admission = ++_admissionNonce;
        factories[factory] = Factory(factory.codehash, admission, true, true, false);
        emit FactoryPublished(factory, factory.codehash);
        emit AdmissionChanged(bytes32(0), factory, true, admission);
    }

    function publishConfiguration(bytes calldata raw) external returns (bytes32 hash) {
        if (raw.length == 0 || raw.length > 16384) revert InvalidPublication();
        hash = keccak256(raw);
        if (_configurations[hash].length != 0) return hash;
        _configurations[hash] = raw;
        emit ConfigurationPublished(hash, raw);
    }

    function configuration(bytes32 hash) external view returns (bytes memory) {
        return _configurations[hash];
    }

    function configureChainGateway(address gateway) external {
        if (msg.sender != governance || installationSealed || chainGateway != address(0) || gateway.code.length == 0) {
            revert Unauthorized();
        }
        chainGateway = gateway;
    }

    function publishChainReceiver(uint256 chainId, address receiver, bytes32 codeHash) external {
        if (msg.sender != founder&&msg.sender!=address(admissionRegistry)) revert Unauthorized();
        if (
            chainId == 0 || chainId == block.chainid || receiver.code.length == 0
                || receiver.codehash != codeHash || receiverPublications[chainId][receiver] != bytes32(0)
                || retiredReceivers[chainId][receiver]
                || chainGateway == address(0) || IChainReceiverBinding(receiver).gateway() != chainGateway
                || IChainReceiverBinding(receiver).remoteChainId() != chainId
        ) revert InvalidPublication();
        receiverPublications[chainId][receiver] = codeHash;
        address previous = chainReceivers[chainId];
        if (previous != address(0)) retiredReceivers[chainId][previous] = true;
        // Automatic installation of the canonical adapter preserves the receiver
        // already approved for each outstanding dossier. A Safe rotation revokes it.
        _canonicalPredecessorAdmission[chainId] = msg.sender == address(admissionRegistry) ? receiverAdmission[chainId] : 0;
        receiverAdmission[chainId] = ++_admissionNonce;
        receiverAdmissionHash[chainId] = codeHash;
        chainReceivers[chainId] = receiver;
        emit ChainReceiverAdmitted(chainId, receiver);
    }

    function retireChainReceiver(uint256 chainId) external {
        _requireFounder();
        address receiver = chainReceivers[chainId];
        if (receiver == address(0) || supportedProfiles[chainId] != 0) revert InvalidState();
        retiredReceivers[chainId][receiver] = true;
        delete chainReceivers[chainId];
        delete receiverAdmissionHash[chainId];
        delete _canonicalPredecessorAdmission[chainId];
        emit ChainReceiverAdmitted(chainId, address(0));
    }

    /// @notice Stop outstanding, unstarted approvals that still rely on the pre-migration adapter.
    function revokePredecessorReceiver(uint256 chainId) external {
        _requireFounder();
        if(_canonicalPredecessorAdmission[chainId]==0)revert InvalidState();
        delete _canonicalPredecessorAdmission[chainId];
    }

    function receivedChainReceiver(uint256 chainId) external view returns (address receiver, bytes32 admittedCodeHash) {
        receiver = chainReceivers[chainId];
        admittedCodeHash = receiverAdmissionHash[chainId];
        if (receiver.codehash != admittedCodeHash) return (address(0), bytes32(0));
    }

    function validateAction(T.Action action, bytes calldata payload) external view {
        if (T.companyCodeAction(action)) revert Unauthorized();
        if (action == T.Action.ApproveDossierDependencies) {
            (bytes32 modelId, bytes32 hash, bytes32 digest) = _dependencyBallot(payload);
            if (externalAddressReview.dossierDependencyDigest(modelId, hash) != digest) revert InvalidPublication();
        } else if (_isPublication(action)) {
            admissionRegistry.validateCandidate(action, payload);
        } else if (action == T.Action.CancelInstance) {
            require(payload.length == 32);
            bytes32 id = abi.decode(payload, (bytes32));
            _assertCancellable(id);
        } else if (action == T.Action.AuthorizeInstance) {
            T.InstanceRequest memory r = abi.decode(payload, (T.InstanceRequest));
            require(payload.length == 288);
            GovernanceExecutionLib.validateInstanceRequest(
                _models, factories, _authorizations, _configurations, chainReceivers,
                receiverAdmissionHash, r, false
            );
        } else {
            revert InvalidPublication();
        }
    }

    function activatedInstallation(bytes32 id, address vault) external view returns (bytes32 modelId, uint8 profile) {
        T.InstanceAuthorization storage a = _authorizations[id];
        T.ModelPublication storage p = _models[a.request.modelId].publication;
        if (
            a.state != T.InstanceState.Activated || a.request.chainId != block.chainid || a.vault != vault
                || !IApprovedPoolFactory(p.factory).verifyInstallation(id, vault, a.request.installationHash)
        ) revert InvalidState();
        return (a.request.modelId, uint8(p.profile));
    }

    function publicationFingerprint(T.ModelPublication calldata p) external pure returns (bytes32) {
        return GovernanceExecutionLib.publicationFingerprint(p);
    }

    function publishModel(T.ModelPublication calldata p) external {
        _requireFounder();
        if (p.modelId == bytes32(0) || _models[p.modelId].publication.modelId != bytes32(0)) {
            revert Unauthorized();
        }
        Factory storage f = factories[p.factory];
        if (!_factoryValid(p.factory)) revert InvalidPublication();
        PublishedModel storage m = _models[p.modelId];
        GovernanceExecutionLib.recordModelPublication(
            m, p, f.published, f.codeHash, ++_admissionNonce, _groupModels, _factoryModels, supportedProfiles, modelIds
        );
    }

    function retireModel(bytes32 id, bytes32 alternative) external {
        if (msg.sender != founder || governedModels[id]) revert Unauthorized();
        _retireModel(id, alternative);
    }

    function _retireModel(bytes32 id, bytes32 alternative) private {
        PublishedModel storage m = _models[id];
        if (!m.admitted || m.retired) revert InvalidState();
        _assertRetirement(id, address(0), alternative);
        m.admitted = false;
        m.retired = true;
        GovernanceExecutionLib.untrackModel(_groupModels, _factoryModels, m.publication);
        emit AdmissionChanged(id, m.publication.factory, false, m.admission);
    }

    function retireFactory(address factory) external {
        if (msg.sender != founder || governedFactories[factory]) revert Unauthorized();
        _retireFactory(factory);
    }

    function _retireFactory(address factory) private {
        Factory storage f = factories[factory];
        if (!f.admitted || f.retired || factory.codehash != f.codeHash) revert InvalidState();
        _assertRetirement(bytes32(0), factory, bytes32(0));
        f.admitted = false;
        f.retired = true;
        emit AdmissionChanged(bytes32(0), factory, false, f.admission);
    }

    function model(bytes32 id)
        external
        view
        returns (T.ModelPublication memory publication, bool admitted, uint64 admission)
    {
        PublishedModel storage m = _models[id];
        return (m.publication, m.admitted && !m.retired, m.admission);
    }

    function authorization(bytes32 id) external view returns (T.InstanceAuthorization memory a) {
        T.InstanceAuthorization storage stored = _authorizations[id];
        a = stored;
        if (a.state == T.InstanceState.Available || a.state == T.InstanceState.Installing) {
            if (!_originValid(stored)) a.state = T.InstanceState.Invalidated;
            else if (_expired(stored)) a.state = T.InstanceState.Expired;
        }
    }

    function applyGovernanceAction(T.Action action, bytes calldata payload, bytes32 decisionId, uint64 eta) external {
        if (T.companyCodeAction(action)) revert Unauthorized();
        if (
            msg.sender != governance || !installationSealed || decisionConsumed[decisionId] || decisionId == bytes32(0)
                || block.timestamp < eta
        ) revert Unauthorized();
        decisionConsumed[decisionId] = true;
        if (action == T.Action.ApproveDossierDependencies) {
            (bytes32 modelId, bytes32 hash, bytes32 digest) = _dependencyBallot(payload);
            externalAddressReview.approveVotedDependencies(modelId, hash, digest);
        } else if (_isPublication(action)) {
            admissionRegistry.execute(action, payload);
        } else if (action == T.Action.AuthorizeInstance) {
            T.InstanceRequest memory request = abi.decode(payload, (T.InstanceRequest));
            PublishedModel storage m = _models[request.modelId];
            externalAddressReview.assertApproved(request.instanceId, request.modelId, request.configurationHash);
            GovernanceExecutionLib.validateInstanceRequest(
                _models, factories, _authorizations, _configurations, chainReceivers,
                receiverAdmissionHash, request, true
            );
            GovernanceExecutionLib.recordInstanceAuthorization(
                _authorizations[request.instanceId], request, decisionId, eta, m.admission,
                factories[m.publication.factory].admission,
                request.chainId == block.chainid ? 0 : receiverAdmission[request.chainId]
            );
            if (request.chainId != block.chainid) {
                installationReceiver[request.instanceId] = chainReceivers[request.chainId];
                _installationReceiverHash[request.instanceId] = receiverAdmissionHash[request.chainId];
            }
            instanceIds.push(request.instanceId);
            emit InstanceAuthorized(request.instanceId, request.modelId, decisionId, eta);
        } else if (action == T.Action.CancelInstance) {
            bytes32 id = abi.decode(payload, (bytes32));
            _assertCancellable(id);
            T.InstanceAuthorization storage a = _authorizations[id];
            a.state = T.InstanceState.Cancelled;
            emit InstanceTerminated(id, a.state);
        } else {
            revert InvalidState();
        }
    }

    function _isPublication(T.Action a) private pure returns (bool) {
        return a == T.Action.AdmitChainReceiver || a == T.Action.AdmitAssetConfiguration
            || a == T.Action.AdmitFinalityVerifier || a == T.Action.AdmitNetworkPolicy;
    }

    /// @dev A later political vote cannot cancel a usable approved instance.
    function _assertCancellable(bytes32 id) private view {
        T.InstanceAuthorization storage a = _authorizations[id];
        if (id == 0 || a.state != T.InstanceState.Available || a.startedAt != 0
            || (_originValid(a) && !_expired(a))) revert InvalidState();
    }

    function assertCanStart(bytes32 id) external view returns (T.InstanceAuthorization memory a) {
        T.InstanceAuthorization storage stored = _authorizations[id];
        _assertLocalUsable(stored, T.InstanceState.Available);
        return stored;
    }

    function assertCanContinue(bytes32 id) external view returns (T.InstanceAuthorization memory a) {
        T.InstanceAuthorization storage stored = _authorizations[id];
        _assertLocalUsable(stored, T.InstanceState.Installing);
        return stored;
    }

    function isPreparingTreasurySource(bytes32 id, address factory, address vault) external view returns (bool) {
        if (_models[_authorizations[id].request.modelId].publication.factory != factory || vault.code.length == 0)
            return false;
        try this.assertCanContinue(id) returns (T.InstanceAuthorization memory) {} catch { return false; }
        try IPreparingTreasuryFactory(factory).isPreparingSource(id, vault) returns (bool valid) {
            return valid;
        } catch {
            return false;
        }
    }

    function reserve(bytes32 id, bytes32 suiteId, address firstComponent) external {
        T.InstanceAuthorization storage a = _authorizations[id];
        _assertLocalUsable(a, T.InstanceState.Available);
        address factory = _models[a.request.modelId].publication.factory;
        if (
            msg.sender != factory || suiteId == bytes32(0) || firstComponent.code.length == 0
                || !IApprovedPoolFactory(factory).verifyFirstComponent(id, suiteId, firstComponent)
        ) revert Unauthorized();
        a.suiteId = suiteId;
        a.startedAt = uint64(block.timestamp);
        a.state = T.InstanceState.Installing;
        emit InstanceReserved(id, suiteId, firstComponent);
    }

    function activate(bytes32 id, address vault, bytes32 installationHash) external {
        T.InstanceAuthorization storage a = _authorizations[id];
        _assertLocalUsable(a, T.InstanceState.Installing);
        address factory = _models[a.request.modelId].publication.factory;
        if (
            msg.sender != factory || vault.code.length == 0 || isActivatedVault[vault]
                || installationHash != a.request.installationHash
                || !IApprovedPoolFactory(factory).verifyInstallation(id, vault, installationHash)
        ) revert Unauthorized();
        a.vault = vault;
        a.activatedAt = uint64(block.timestamp);
        a.state = T.InstanceState.Activated;
        isActivatedVault[vault] = true;
        emit InstanceActivated(id, vault, installationHash);
    }

    function recordFinalizedInstallation(bytes32 id, address vault) external {
        if (msg.sender != governance && msg.sender != chainGateway) revert Unauthorized();
        T.InstanceAuthorization storage a = _authorizations[id];
        if (a.state != T.InstanceState.Activated || a.vault != vault || installationFinalizedAt[id] != 0) revert InvalidState();
        if (a.request.chainId == block.chainid) {
            if (msg.sender != governance) revert Unauthorized();
        } else if (msg.sender != chainGateway) revert Unauthorized();
        installationFinalizedAt[id] = uint64(block.timestamp);
        ++activatedModelCount[a.request.modelId];
        if (protectionWitness[a.request.modelId] == 0) protectionWitness[a.request.modelId] = id;
    }

    /// @notice Anyone may restore an unusable continuity witness with a verified instance of the same model.
    function refreshProtectionWitness(bytes32 id) external {
        if (installationFinalizedAt[id] == 0) revert InvalidState();
        bytes32 modelId = _authorizations[id].request.modelId;
        GovernanceCatalogueSafetyLib.assertWitnessReplacement(modelId, protectionWitness[modelId], id);
        protectionWitness[modelId] = id;
    }

    function assertRemoteAuthorization(bytes32 id, bool continuing)
        external
        view
        returns (T.InstanceAuthorization memory a)
    {
        T.InstanceAuthorization storage stored = _authorizations[id];
        _assertRemoteUsable(stored, continuing ? T.InstanceState.Installing : T.InstanceState.Available);
        return stored;
    }

    function reserveRemote(bytes32 id, bytes32 suiteId, uint64 createdAt) external {
        if (msg.sender != chainGateway || chainGateway == address(0)) revert Unauthorized();
        T.InstanceAuthorization storage a = _authorizations[id];
        if (suiteId == bytes32(0) || a.startedAt == 0 || createdAt < a.startedAt || createdAt > block.timestamp) revert InvalidState();
        if(sourceProofReceipts[id])_assertHistoricalReceipt(a,T.InstanceState.Available);
        else _assertRemoteUsable(a, T.InstanceState.Available);
        a.suiteId = suiteId;
        // This timestamp is a source fact. Receiving its finalized proof never
        // grants another execution budget or rewrites the dispatch identity.
        a.state = T.InstanceState.Installing;
        emit InstanceReserved(id, suiteId, address(0));
    }

    /// @notice Atomically lock the authorization before its first remote send.
    /// This closes the CREATE/acknowledgement gap without a trusted operator.
    function lockRemoteDispatch(bytes32 id,bool independentlyFinalized) external {
        if (msg.sender != chainGateway || chainGateway == address(0)) revert Unauthorized();
        T.InstanceAuthorization storage a = _authorizations[id];
        _assertRemoteUsable(a, T.InstanceState.Available);
        if (a.startedAt == 0) {
            a.startedAt = uint64(block.timestamp);
            sourceProofReceipts[id]=independentlyFinalized;
        }else if(sourceProofReceipts[id]!=independentlyFinalized)revert InvalidState();
    }

    function activateRemote(bytes32 id, address vault, bytes32 installationHash) external {
        if (msg.sender != chainGateway || chainGateway == address(0)) revert Unauthorized();
        T.InstanceAuthorization storage a = _authorizations[id];
        if(sourceProofReceipts[id]){
            _assertHistoricalReceipt(a,T.InstanceState.Installing);
            if(a.suiteId==0)revert InvalidState();
        }else _assertRemoteUsable(a, T.InstanceState.Installing);
        bytes32 origin = keccak256(abi.encode(a.request.chainId, vault));
        if (vault == address(0) || _remoteActivatedVault[origin] || installationHash != a.request.installationHash) {
            revert InvalidState();
        }
        _remoteActivatedVault[origin] = true;
        a.vault = vault;
        a.activatedAt = uint64(block.timestamp);
        a.state = T.InstanceState.Activated;
        emit InstanceActivated(id, vault, installationHash);
    }

    function _assertRemoteUsable(T.InstanceAuthorization storage a,T.InstanceState expected)private view{
        if(a.request.chainId==block.chainid)revert InvalidState();_assertUsable(a,expected);
    }

    /// @notice Only constructor-proven source endpoints enforce their own
    /// seven-day execution clock and global eta+57d limit. Legacy message
    /// adapters retain the original wall-clock receipt checks.
    function _assertHistoricalReceipt(T.InstanceAuthorization storage a,T.InstanceState expected)private view{
        if(a.request.chainId==block.chainid||(a.state!=expected&&a.state!=T.InstanceState.Expired)
            ||a.startedAt==0||!_originValid(a))revert InvalidState();
    }

    function materializeExpiry(bytes32 id) external returns (bool changed) {
        T.InstanceAuthorization storage a = _authorizations[id];
        if (a.state != T.InstanceState.Available && a.state != T.InstanceState.Installing) return false;
        if (!_originValid(a)) a.state = T.InstanceState.Invalidated;
        else if (_expired(a)) a.state = T.InstanceState.Expired;
        else return false;
        emit InstanceTerminated(id, a.state);
        return true;
    }

    function reportRisk(bytes32 fingerprint, bytes32 evidenceDigest) external {
        require(fingerprint != bytes32(0) && evidenceDigest != bytes32(0));
        emit RiskReported(msg.sender, fingerprint, evidenceDigest);
    }

    // Both paths can activate a hold. Check current eligibility even when
    // a pending exclusion has not yet reduced the number of live mandates.
    // Active holds and the Safe's independent quarantine never use this gate.
    function _requireProtectionElectorate() private view {
        if (!IMembershipSnapshot(IProtectionGovernance(governance).membership()).hasBindingElectorate())
            revert InvalidState();
    }

    /// @notice A member's direct approval cannot be submitted by a keeper or
    /// administrator. Founder has one seat; snapshot is fixed at first approval.
    function approveProtection(bytes32 modelId, bytes32 alternative, bytes32 subject, uint8 reason, bytes32 evidence) external {
        _requireProtectionElectorate();
        GovernanceCatalogueSafetyLib.recordProtectionApproval(
            _models, protections, _protectionApprovedEpoch, _incidentApprovals, governance, installationSealed, modelId, PROTECTION_WINDOW, subject, reason, evidence, alternative
        );
        _tryProtection(modelId,alternative,subject,reason,evidence);
    }

    function processProtection(bytes32 modelId, uint256 maximum, bytes32 alternative, bytes32 subject, uint8 reason, bytes32 evidence) external returns (bool progressed) {
        if (!_models[modelId].admitted || _models[modelId].retired) revert InvalidPublication();
        Protection storage p = protections[_models[modelId].publication.technicalFingerprint];
        if (p.modelId != modelId || p.openedAt == 0 || p.used
            || block.timestamp >= uint256(p.openedAt) + PROTECTION_WINDOW) {
            revert InvalidState();
        }
        _requireProtectionElectorate();
        IProtectionGovernance g = IProtectionGovernance(governance);
        ElectorateSnapshots snapshots = ElectorateSnapshots(g.electorateSnapshots());
        bool unfinished = snapshots.processProtectionPage(p.snapshotId, maximum);
        _tryProtection(modelId,alternative,subject,reason,evidence);
        return unfinished || p.used;
    }

    function protectionInfo(bytes32 modelId) external view returns (Protection memory) {
        return protections[_models[modelId].publication.technicalFingerprint];
    }

    function protectedNow(bytes32 modelId) public view returns (bool) {
        Protection storage p = protections[_models[modelId].publication.technicalFingerprint];
        return p.startedAt != 0 && block.timestamp < p.endedAt;
    }

    function instanceCount() external view returns (uint256) {
        return instanceIds.length;
    }

    function modelCount() external view returns (uint256) {
        return modelIds.length;
    }

    function _assertLocalUsable(T.InstanceAuthorization storage a,T.InstanceState expected)private view{
        if(a.request.chainId!=block.chainid)revert InvalidState();_assertUsable(a,expected);
    }
    function _assertUsable(T.InstanceAuthorization storage a,T.InstanceState expected)private view{
        if(a.state!=expected||block.timestamp<a.eta||!_originValid(a))revert InvalidState();
        if(_expired(a))revert Expired();
        if(protectedNow(a.request.modelId)||isQuarantined(a.request.modelId))revert Suspended();
        externalAddressReview.assertInstallationApproved(a.request.modelId,a.request.configurationHash);
    }

    function isQuarantined(bytes32 id) public view returns (bool) {
        return quarantined[id] || (governedModels[id] && admissionRegistry.isQuarantined(id));
    }

    function setModelQuarantine(bytes32 id, bool blocked, uint8 reason, bytes32 evidence) external {
        if (
            msg.sender != founder || _models[id].publication.modelId == 0 || quarantined[id] == blocked || reason < 1
                || reason > 3 || evidence == 0
        ) revert Unauthorized();
        GovernanceCatalogueSafetyLib.setQuarantine(quarantined,id,blocked,governedModels[id]);
        emit ModelQuarantine(id, blocked, reason, evidence);
    }

    function _assertRetirement(bytes32 id, address factory, bytes32 alternative) private view {
        GovernanceCatalogueSafetyLib.assertCatalogueContinuity(
            _models, factories, _groupModels, _factoryModels, chainReceivers,
            receiverAdmissionHash, protections, governedModels, activatedModelCount,
            id, factory, alternative
        );
    }

    function _tryProtection(bytes32 modelId,bytes32 alternative,bytes32 subject,uint8 reason,bytes32 evidence) private {
        GovernanceCatalogueSafetyLib.tryProtection(
            _models, factories, _groupModels, chainReceivers, receiverAdmissionHash, protections,
            protectionWitness, modelId, alternative, governance, subject, reason, evidence,PROTECTION_LENGTH
        );
    }

    function _factoryValid(address f) private view returns (bool) {
        Factory storage factory = factories[f];
        return factory.admitted && !factory.retired && f.codehash == factory.codeHash;
    }

    function _modelCodeValid(T.ModelPublication storage p) private view returns (bool) {
        return p.validator.codehash == p.validatorCodeHash && p.factory.codehash == p.factoryCodeHash;
    }

    function _originValid(T.InstanceAuthorization storage a) private view returns (bool) {
        PublishedModel storage m = _models[a.request.modelId];
        Factory storage f = factories[m.publication.factory];
        if (!_modelCodeValid(m.publication) || m.publication.modelId == bytes32(0)) return false;
        if (a.request.chainId != block.chainid) {
            address receiver = installationReceiver[a.request.instanceId];
            if (receiver == address(0) || receiver.codehash != _installationReceiverHash[a.request.instanceId]) return false;
        }
        // A voted deprecation only prevents new authorizations. An exact,
        // already approved instance may start until its original deadline;
        // code integrity, receiver identity and emergency checks still apply.
        if (a.startedAt != 0) return true;
        return m.admission == a.modelAdmission && f.admission == a.factoryAdmission
            && (a.request.chainId == block.chainid
                || (a.receiverAdmission != 0 && a.receiverAdmission == _canonicalPredecessorAdmission[a.request.chainId])
                || (chainReceivers[a.request.chainId] == installationReceiver[a.request.instanceId]
                    && a.receiverAdmission == receiverAdmission[a.request.chainId]));
    }

    /// Count each intersecting collective hold. No hold can revive an expired clock.
    function _cutoff(bytes32 modelId, uint64 from, uint64 budget) private view returns (uint64) {
        bytes32 fingerprint = _models[modelId].publication.technicalFingerprint;
        if (protections[fingerprint].startedAt == 0) return from + budget;
        return admissionRegistry.treasuryInstallationGuard().protectionDeadline(fingerprint, from, budget);
    }

    /// The start budget runs from the original execution time even if authorization is recorded later.
    function startDeadline(bytes32 modelId, uint64 eta) public view returns (uint64) {
        return _cutoff(modelId, eta, START_BUDGET);
    }

    function instanceDeadline(bytes32 id) external view returns (uint64) {
        T.InstanceAuthorization storage a = _authorizations[id];
        if (a.eta == 0) return 0;
        return a.startedAt == 0 ? startDeadline(a.request.modelId, a.eta) : _installationDeadline(a);
    }

    function _installationDeadline(T.InstanceAuthorization storage a) private view returns (uint64) {
        if (a.request.chainId != block.chainid && sourceProofReceipts[a.request.instanceId]) return a.eta + T.MAX_INSTALLATION_WINDOW;
        return _cutoff(a.request.modelId, a.startedAt, INSTALL_BUDGET);
    }

    function _expired(T.InstanceAuthorization storage a) private view returns (bool) {
        if (a.eta == 0 || block.timestamp < a.eta) return false;
        if (a.startedAt == 0) return block.timestamp >= startDeadline(a.request.modelId, a.eta);
        // Dispatch or local reservation already checked the start clock atomically.
        return block.timestamp >= _installationDeadline(a);
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as T} from "./GovernanceTypes.sol";

interface IRemoteCatalogue {
    function receivedChainReceiver(uint256 chainId) external view returns (address, bytes32);
    function installationReceiver(bytes32 id) external view returns(address);
    function assertRemoteAuthorization(bytes32 id, bool continuing)
        external
        view
        returns (T.InstanceAuthorization memory);
    function reserveRemote(bytes32 id, bytes32 suiteId, uint64 createdAt) external;
    function lockRemoteDispatch(bytes32 id,bool independentlyFinalized) external;
    function activateRemote(bytes32 id, address vault, bytes32 installationHash) external;
    function recordFinalizedInstallation(bytes32 id, address vault) external;
}
interface IRemoteCommandJournal { function commandJournal() external view returns (address); }
interface IAdmissionDirectoryCatalogue {function admissionRegistry()external view returns(address);}
interface IRemoteAdmissionDirectory {
    function assertRecoveryAuthority(uint256 chain,address receiver)external view returns(address);
    function networkAdmissions()external view returns(address);}

interface IRemoteLifecycleRegistry {
    function registerRemotePool(
        bytes32 canonicalId,
        uint256 chainId,
        address vault,
        bytes32 instanceId,
        bytes32 modelId
    ) external;
    function markRemotePoolStarted(bytes32 canonicalId) external;
    function reserveRemoteClosure(bytes32 canonicalId, bytes32 decisionId) external returns (uint64);
    function commitRemoteClosure(bytes32 id,bytes32 decisionId,uint64 revision) external;
    function remoteClosureValid(bytes32 canonicalId, bytes32 decisionId, uint64 revision) external view returns (bool);
    function acknowledgeRemoteNonExecution(bytes32 id, bytes32 decisionId, uint64 revision, bytes32 evidence) external;
    function applyRemoteRetirement(bytes32 canonicalId, bytes32 decisionId, uint64 revision) external;
    function notifyRemoteSafety(bytes32 canonicalId, uint64 sourceRevision, bytes32 evidence) external;
    function finalizeRemoteRetirement(bytes32 canonicalId) external;
    function remotePoolChain(bytes32 canonicalId) external view returns (uint256);
    function remotePools(bytes32 canonicalId)
        external
        view
        returns (uint256 chainId, address vault, bytes32 instanceId, bytes32 modelId, uint64 sourceRevision, uint8 lifecycle, bool counted);
    function remoteClosureReservations(bytes32 canonicalId) external view returns (bytes32 decisionId, uint64 revision);
}

interface IReceivedChainAdapter {
    function gateway() external view returns (address);
    function remoteChainId() external view returns (uint256);
    function dispatch(bytes calldata envelope, address feePayer) external payable;
    function verifyReceipt(bytes32 envelopeHash, bytes32 receiptHash, bytes calldata proof) external view returns (bool);
    function verifySafety(bytes32 poolId, uint64 revision, bytes32 evidence, bytes calldata proof)
        external
        view
        returns (bool);
}

interface IReceivedObjectiveIncident {
    function verifyObjectiveClearance(bytes32 pool,uint8 reason,bytes32 evidence) external view returns(bool);
    function verifyObjectiveIncident(bytes32 canonicalId,uint8 category,bytes32 evidence) external view returns(bool);
    function currentObjectiveIncident(bytes32 canonicalId,uint8 category) external view returns(bytes32);
}

interface IReceivedRecoveryProof {
    function verifyReceiverRecovery(uint8 kind,bytes32 subject,bytes32 stateHash,address replacement,bytes calldata proof)
        external view returns(bool);
}

interface IFoundingGovernance {
    function founder() external view returns (address);
}

interface ICompanyInstallationProof {
    /// Proof must authenticate the received chain's sealed Registry, Journal,
    /// Voting, Treasury and rebate bindings, not a company/EOA assertion alone.
    function verifyCompanyInstallation(
        uint256 chain,
        address vault,
        bytes32 modelId,
        bytes32 installationHash,
        bytes calldata proof
    ) external view returns (bool);
}

/// @notice Typed extension port for subsequently received chains. No remote adapter is active at bootstrap.
/// @dev Existing pools may move only to a catalogue-admitted adapter after a
/// Safe call and authenticated source-chain cutover proof. An EOA signature is
/// not a bridge receipt.
contract GovernanceChainGateway {
    address public immutable governance;
    IRemoteCatalogue public immutable catalogue;
    IRemoteLifecycleRegistry public immutable registry;
    uint64 public nonce;
    bool private _entered;
    enum Kind {
        Installation,
        Retirement
    }

    struct Envelope {
        Kind kind;
        uint256 sourceChainId;
        uint256 targetChainId;
        bytes32 decisionId;
        bytes32 instanceId;
        bytes32 modelId;
        bytes32 configurationHash;
        bytes32 canonicalPoolId;
        uint64 nonce;
        uint64 notBefore;
        uint64 expiresAt;
        uint64 revision;
    }

    struct Receipt {
        uint8 status; // 0 CREATE; 1 activation; 2 first mint; 3 retirement; 4 retired; 5 final non-execution
        address vault;
        bytes32 suiteId;
        bytes32 installationHash;
        uint64 createdAt;
        uint64 sourceRevision;
    }
    mapping(bytes32 => Envelope) public envelopes;
    mapping(bytes32 => bytes32) public instanceEnvelope;
    mapping(bytes32 => uint8) public receiptStage;
    mapping(bytes32 => bool) public dispatched;
    mapping(bytes32 => address) public receiverAtRequest;
    mapping(bytes32 => bytes32) public receiverCodeHashAtRequest;
    mapping(bytes32 => address) public createdVault;
    mapping(bytes32 => bytes32) public createdSuite;
    mapping(bytes32 => uint64) public createdAt;
    mapping(bytes32 => bytes32) public poolInstallationEnvelope;
    mapping(uint256 => address) public companyReceivers;
    mapping(uint256 => bytes32) public companyReceiverCodeHash;
    mapping(bytes32 => address) public companyPoolReceiver;
    mapping(bytes32 => bytes32) public companyPoolReceiverCodeHash;
    mapping(bytes32 => bytes32) public companyPoolInstallationHash;
    mapping(bytes32 => address) public recoveredPoolReceiver;
    mapping(bytes32 => bytes32) public recoveredPoolReceiverCodeHash;
    mapping(bytes32 => address) public recoveredEnvelopeReceiver;
    mapping(bytes32 => bytes32) public recoveredEnvelopeReceiverCodeHash;
    mapping(bytes32 => bytes32) private _retirementByDecision;
    mapping(bytes32 => uint64) private _retirementConfirmedAt;
    mapping(bytes32 => bytes32) public poolRetirementEnvelope;
    mapping(bytes32 => uint64) public recoveryEpoch;
    mapping(bytes32 => uint64) public installationRecoveryEpoch;
    error Unauthorized();
    error InvalidEnvelope();
    error EvidenceUnavailable();
    error InvalidReceipt();
    event EnvelopePrepared(bytes32 indexed digest, uint256 indexed chainId, Kind kind, bytes32 decisionId);
    event EnvelopeDispatched(bytes32 indexed digest, address adapter);
    event ReceiptApplied(bytes32 indexed digest, uint8 status, bytes32 canonicalPoolId, bytes32 proofHash);
    event CompanyReceiverConfigured(uint256 indexed chain, address indexed receiver, bytes32 codeHash);
    event CompanyRemotePoolIntegrated(
        bytes32 indexed poolId, uint256 indexed chain, address indexed vault, bytes32 modelId, bytes32 installationHash
    );
    event PoolReceiverRecovered(bytes32 indexed poolId, uint256 indexed chainId, address indexed receiver, bytes32 stateHash);
    event InstallationReceiverRecovered(bytes32 indexed instanceId, bytes32 indexed digest, address indexed receiver, bytes32 stateHash);
    modifier nonReentrant() {
        if (_entered) revert Unauthorized();
        _entered = true;
        _;
        _entered = false;
    }

    constructor(address governance_, address catalogue_, address registry_) {
        require(governance_.code.length != 0 && catalogue_.code.length != 0 && registry_.code.length != 0);
        governance = governance_;
        catalogue = IRemoteCatalogue(catalogue_);
        registry = IRemoteLifecycleRegistry(registry_);
    }

    function getEnvelope(bytes32 digest) external view returns (Envelope memory) {
        return envelopes[digest];
    }

    function canonicalPoolId(uint256 chain, address vault, bytes32 instanceId) public pure returns (bytes32) {
        return keccak256(abi.encode(chain, vault, instanceId));
    }

    /// Independent company installation lane. Changing the receiver for future
    /// additions cannot replace the proof authority of an existing pool.
    function configureCompanyReceiver(uint256 chain, address receiver) external {
        if (
            msg.sender != IFoundingGovernance(governance).founder() || chain == 0 || chain == block.chainid
                || receiver.code.length == 0 || IReceivedChainAdapter(receiver).gateway() != address(this)
                || IReceivedChainAdapter(receiver).remoteChainId() != chain
        ) revert Unauthorized();
        companyReceivers[chain] = receiver;
        companyReceiverCodeHash[chain] = receiver.codehash;
        emit CompanyReceiverConfigured(chain, receiver, receiver.codehash);
    }

    function registerCompanyRemotePool(
        uint256 chain,
        address vault,
        bytes32 modelId,
        bytes32 installationHash,
        bytes calldata proof
    ) external nonReentrant returns (bytes32 poolId) {
        if (
            msg.sender != IFoundingGovernance(governance).founder() || vault == address(0) || modelId == 0
                || installationHash == 0 || proof.length == 0 || proof.length > 65536
        ) revert Unauthorized();
        address receiver = companyReceivers[chain];
        _recoveryAuthority(chain,receiver);
        if (
            receiver.code.length == 0 || receiver.codehash != companyReceiverCodeHash[chain]
                || !ICompanyInstallationProof(receiver)
                    .verifyCompanyInstallation(chain, vault, modelId, installationHash, proof)
        ) revert InvalidReceipt();
        bytes32 instanceId = keccak256(abi.encode("company-manual", chain, vault));
        poolId = canonicalPoolId(chain, vault, instanceId);
        if (companyPoolReceiver[poolId] != address(0)) revert InvalidReceipt();
        companyPoolReceiver[poolId] = receiver;
        companyPoolReceiverCodeHash[poolId] = receiver.codehash;
        companyPoolInstallationHash[poolId] = installationHash;
        registry.registerRemotePool(poolId, chain, vault, instanceId, modelId);
        emit CompanyRemotePoolIntegrated(poolId, chain, vault, modelId, installationHash);
    }

    function markCompanyRemotePoolStarted(bytes32 poolId, bytes calldata proof) external nonReentrant {
        address receiver = _poolAdapter(poolId);
        if (
            companyPoolReceiver[poolId] == address(0) || msg.sender != receiver || proof.length == 0
                || proof.length > 65536
                || !IReceivedChainAdapter(receiver)
                    .verifyReceipt(
                        poolId, keccak256(abi.encode("first-mint", poolId, companyPoolInstallationHash[poolId])), proof
                    )
        ) revert InvalidReceipt();
        registry.markRemotePoolStarted(poolId);
    }

    /// @notice Emergency cutover for a registered remote pool. The pre-existing
    /// recovery authority must prove the old source authority was revoked and
    /// reconcile every in-flight command before this local pin can change.
    /// The Safe cannot select an arbitrary new adapter or fabricate a receipt.
    function recoverPoolReceiver(bytes32 poolId, bytes calldata proof) external nonReentrant {
        if (msg.sender != IFoundingGovernance(governance).founder() || proof.length == 0 || proof.length > 65536) {
            revert Unauthorized();
        }
        uint256 chain = registry.remotePoolChain(poolId);
        address receiver = _adapter(chain);
        bytes32 codeHash = receiver.codehash;
        (address previous,) = _pinnedPoolReceiver(poolId);
        if (receiver == previous) revert Unauthorized();
        bytes32 stateHash = recoveryStateHash(poolId);
        if (!_independentRecoveryAuthority(chain,receiver).verifyReceiverRecovery(0,poolId,stateHash,receiver,proof)) revert InvalidReceipt();
        recoveredPoolReceiver[poolId] = receiver;
        recoveredPoolReceiverCodeHash[poolId] = codeHash;
        bytes32 installation = poolInstallationEnvelope[poolId];
        if (installation != bytes32(0)) {
            recoveredEnvelopeReceiver[installation] = receiver;
            recoveredEnvelopeReceiverCodeHash[installation] = codeHash;
        }
        bytes32 retirement = poolRetirementEnvelope[poolId];
        if (retirement != bytes32(0)) {
            recoveredEnvelopeReceiver[retirement] = receiver;
            recoveredEnvelopeReceiverCodeHash[retirement] = codeHash;
        }
        ++recoveryEpoch[poolId];
        emit PoolReceiverRecovered(poolId, chain, receiver, stateHash);
    }

    /// @notice Exact local state that a finalized remote cutover must bind.
    /// A change to a pending receipt or safety revision invalidates stale proof.
    function recoveryStateHash(bytes32 poolId) public view returns (bytes32) {
        (
            uint256 chain, address vault, bytes32 instanceId, bytes32 modelId,
            uint64 sourceRevision, uint8 lifecycle, bool counted
        ) = registry.remotePools(poolId);
        if (chain == 0 || vault == address(0)) revert Unauthorized();
        (address previous, bytes32 previousHash) = _pinnedPoolReceiver(poolId);
        bytes32 installation = poolInstallationEnvelope[poolId];
        bytes32 retirement = poolRetirementEnvelope[poolId];
        (bytes32 closureDecision, uint64 closureRevision) = registry.remoteClosureReservations(poolId);
        return keccak256(abi.encode(
            block.chainid, address(this), poolId, chain, vault, instanceId, modelId,
            sourceRevision, lifecycle, counted, companyPoolInstallationHash[poolId],
            installation, receiptStage[installation], retirement, receiptStage[retirement],
            dispatched[retirement], closureDecision, closureRevision,
            previous, previousHash, recoveryEpoch[poolId], _recoveryTarget(chain)
        ));
    }

    /// @notice Rebind an already-dispatched installation before its pool is
    /// registered. The remote cutover must revoke the old command authority
    /// and prove the exact stage, created suite and pending envelope.
    function recoverInstallationReceiver(bytes32 instanceId, bytes calldata proof) external nonReentrant {
        if (msg.sender != IFoundingGovernance(governance).founder() || proof.length == 0 || proof.length > 65536) {
            revert Unauthorized();
        }
        bytes32 digest = instanceEnvelope[instanceId];
        Envelope memory e = envelopes[digest];
        if (digest == bytes32(0) || e.kind != Kind.Installation || e.instanceId != instanceId
            || !dispatched[digest] || receiptStage[digest] >= 2) revert Unauthorized();
        address receiver = _adapter(e.targetChainId);
        bytes32 codeHash = receiver.codehash;
        address previous = recoveredEnvelopeReceiver[digest];
        if (previous == address(0)) previous = receiverAtRequest[digest];
        if (receiver == previous) revert Unauthorized();
        bytes32 stateHash = installationRecoveryStateHash(instanceId);
        if (!_independentRecoveryAuthority(e.targetChainId,receiver).verifyReceiverRecovery(1,digest,stateHash,receiver,proof)) {
            revert InvalidReceipt();
        }
        recoveredEnvelopeReceiver[digest] = receiver;
        recoveredEnvelopeReceiverCodeHash[digest] = codeHash;
        ++installationRecoveryEpoch[digest];
        emit InstallationReceiverRecovered(instanceId, digest, receiver, stateHash);
    }

    function installationRecoveryStateHash(bytes32 instanceId) public view returns (bytes32) {
        bytes32 digest = instanceEnvelope[instanceId];
        Envelope memory e = envelopes[digest];
        if (digest == bytes32(0) || e.kind != Kind.Installation || e.instanceId != instanceId
            || !dispatched[digest] || receiptStage[digest] >= 2) revert Unauthorized();
        address previous = recoveredEnvelopeReceiver[digest];
        bytes32 previousHash = recoveredEnvelopeReceiverCodeHash[digest];
        if (previous == address(0)) {
            previous = receiverAtRequest[digest];
            previousHash = receiverCodeHashAtRequest[digest];
        }
        return keccak256(abi.encode(
            block.chainid, address(this), instanceId, digest, e,
            receiptStage[digest], dispatched[digest], createdVault[digest],
            createdSuite[digest], createdAt[digest], previous, previousHash,
            installationRecoveryEpoch[digest], _recoveryTarget(e.targetChainId)
        ));
    }

    function requestInstallation(bytes32 id) external nonReentrant returns (bytes32 digest) {
        if (instanceEnvelope[id] != bytes32(0)) revert InvalidEnvelope();
        T.InstanceAuthorization memory a = catalogue.assertRemoteAuthorization(id, false);
        address receiver=catalogue.installationReceiver(id);
        if(IReceivedChainAdapter(receiver).gateway()!=address(this)||IReceivedChainAdapter(receiver).remoteChainId()!=a.request.chainId)revert Unauthorized();
        _recoveryAuthority(a.request.chainId,receiver);
        Envelope memory e = Envelope(
            Kind.Installation,
            block.chainid,
            a.request.chainId,
            a.decisionId,
            id,
            a.request.modelId,
            a.request.configurationHash,
            bytes32(0),
            ++nonce,
            a.eta,
            a.eta + T.MAX_INSTALLATION_WINDOW - 1, // Wire expiry is the last valid second, like retirement.
            0
        );
        digest = _storeWithReceiver(e,receiver);
        instanceEnvelope[id] = digest;
    }

    mapping(bytes32=>uint8) public retirementReason;
    mapping(bytes32=>bytes32) public retirementEvidence;

    function assertRetirementEvidence(bytes32 canonicalId,uint8 reason,bytes32 evidence) public view {
        address receiver=_poolAdapter(canonicalId);
        // A future received transport must authenticate a source-chain fixed
        // verifier incident. Missing/legacy transport proof is never a fallback.
        if(reason<1||reason>3||evidence==bytes32(0))revert Unauthorized();
        IReceivedObjectiveIncident source=IReceivedObjectiveIncident(receiver);
        if(source.verifyObjectiveIncident(canonicalId,reason,evidence))return;
        if(source.verifyObjectiveClearance(canonicalId,reason,evidence))revert Unauthorized();
        revert EvidenceUnavailable();
    }

    /// @notice Current source-authenticated evidence for a remote pool, for
    /// public discovery. A missing or cleared incident is never returned.
    function currentObjectiveIncident(bytes32 canonicalId,uint8 reason) external view returns(bytes32 evidence) {
        if(reason<1||reason>3)revert Unauthorized();
        address receiver=_poolAdapter(canonicalId);
        evidence=IReceivedObjectiveIncident(receiver).currentObjectiveIncident(canonicalId,reason);
        if(evidence!=bytes32(0)
            && !IReceivedObjectiveIncident(receiver).verifyObjectiveIncident(canonicalId,reason,evidence))
            return bytes32(0);
    }

    function requestRetirement(bytes32 canonicalId, bytes32 decisionId, uint8 reason, bytes32 evidence, uint64 eta)
        external
        nonReentrant
        returns (bytes32 digest)
    {
        if (msg.sender != governance || decisionId == bytes32(0)) revert Unauthorized();
        if (reason < 1 || reason > 3 || evidence == bytes32(0)) revert InvalidEnvelope();
        if (block.timestamp < eta || block.timestamp >= uint256(eta) + 7 days) revert InvalidEnvelope();
        assertRetirementEvidence(canonicalId,reason,evidence);
        uint256 chain = registry.remotePoolChain(canonicalId);
        address receiver = _poolAdapter(canonicalId);
        uint64 revision = registry.reserveRemoteClosure(canonicalId, decisionId);
        Envelope memory e = Envelope(
            Kind.Retirement,
            block.chainid,
            chain,
            decisionId,
            bytes32(0),
            bytes32(0),
            keccak256(abi.encode(canonicalId, reason, evidence)),
            canonicalId,
            ++nonce,
            uint64(block.timestamp),
            // The receiver checks the last valid second inclusively.
            eta + 30 days - 1,
            revision
        );
        digest = _storeWithReceiver(e, receiver);
        _retirementByDecision[decisionId] = digest;
        poolRetirementEnvelope[canonicalId] = digest;
        retirementReason[digest]=reason;
        retirementEvidence[digest]=evidence;
    }

    /// A delayed acknowledgement is distinct from a decision that was never sent.
    function retirementProgress(bytes32 decisionId)
        external view returns (bytes32 digest, uint64 deadline, bool sent, uint8 stage)
    {
        digest = _retirementByDecision[decisionId];
        if (digest != 0) deadline = envelopes[digest].expiresAt + 1;
        sent = dispatched[digest];
        stage = receiptStage[digest];
    }

    /// @notice Wait (0), count (1) or waive (2) attendance using the authenticated destination receipt.
    function retirementAttendance(bytes32 decisionId, uint64 nextEnd) external view returns (uint8) {
        bytes32 digest = _retirementByDecision[decisionId];
        uint64 deadline = envelopes[digest].expiresAt + 1;
        if (nextEnd != 0 && nextEnd < deadline) deadline = nextEnd;
        uint64 confirmedAt = _retirementConfirmedAt[digest];
        if (confirmedAt != 0) return confirmedAt < deadline ? 1 : 2;
        if (receiptStage[digest] == 3 || block.timestamp >= deadline) return 2;
        return 0;
    }

    function relayEnvelope(bytes32 digest) external payable nonReentrant {
        Envelope memory e = envelopes[digest];
        if (!authorizationStillValid(digest)) revert InvalidEnvelope();
        if (e.kind == Kind.Installation && receiptStage[digest] == 0) catalogue.lockRemoteDispatch(e.instanceId,sourceProofReceipts(e.instanceId));
        address adapter = _envelopeAdapter(digest);
        // Replays may retransmit the same message after a lost relay. They cannot create another permit.
        if(!dispatched[digest] && e.kind==Kind.Retirement)
            registry.commitRemoteClosure(e.canonicalPoolId,e.decisionId,e.revision);
        dispatched[digest] = true;
        IReceivedChainAdapter(adapter).dispatch{value: msg.value}(abi.encode(e), msg.sender);
        emit EnvelopeDispatched(digest, adapter);
    }

    /// @notice Free an unused closure reservation once its evidence has
    /// expired or been cleared. A dispatched command still needs a proven
    /// source-chain nonexecution receipt; it can never be cancelled locally.
    function cancelUnrelayedRetirement(bytes32 digest) external nonReentrant {
        Envelope memory e = envelopes[digest];
        if(e.kind!=Kind.Retirement||e.nonce==0||dispatched[digest]||receiptStage[digest]!=0
            ||poolRetirementEnvelope[e.canonicalPoolId]!=digest)revert InvalidEnvelope();
        if(block.timestamp<=e.expiresAt && registry.remoteClosureValid(e.canonicalPoolId,e.decisionId,e.revision)
            && !IReceivedObjectiveIncident(_poolAdapter(e.canonicalPoolId)).verifyObjectiveClearance(
                e.canonicalPoolId,retirementReason[digest],retirementEvidence[digest]))revert InvalidEnvelope();
        registry.acknowledgeRemoteNonExecution(e.canonicalPoolId,e.decisionId,e.revision,
            keccak256(abi.encode("UNRELAYED_RETIREMENT_CANCELLED",digest)));
        receiptStage[digest]=3;
        delete poolRetirementEnvelope[e.canonicalPoolId];
    }

    function authorizationStillValid(bytes32 digest) public view returns (bool) {
        Envelope memory e = envelopes[digest];
        if (e.nonce == 0 || block.timestamp < e.notBefore || block.timestamp > e.expiresAt) return false;
        if (e.kind == Kind.Retirement) {
            if(!registry.remoteClosureValid(e.canonicalPoolId,e.decisionId,e.revision))return false;
            try this.assertRetirementEvidence(e.canonicalPoolId,retirementReason[digest],retirementEvidence[digest]) {return true;}
            catch {return false;}
        }
        try catalogue.assertRemoteAuthorization(e.instanceId, receiptStage[digest] != 0) returns (
            T.InstanceAuthorization memory a
        ) {
            return a.decisionId == e.decisionId && a.request.configurationHash == e.configurationHash
                && a.request.chainId == e.targetChainId;
        } catch {
            return false;
        }
    }

    function deliverReceipt(bytes32 digest, Receipt calldata r, bytes calldata proof) external nonReentrant {
        Envelope memory e = envelopes[digest];
        address receiver = _envelopeAdapter(digest);
        if (e.nonce == 0 || proof.length == 0 || proof.length > 65536 || msg.sender != receiver) {
            revert Unauthorized();
        }
        if (!IReceivedChainAdapter(msg.sender).verifyReceipt(digest, keccak256(abi.encode(r)), proof)) {
            revert InvalidReceipt();
        }
        uint8 stage = receiptStage[digest];
        bytes32 poolId = e.canonicalPoolId;
        if (e.kind == Kind.Installation) {
            poolId = canonicalPoolId(e.targetChainId, r.vault, e.instanceId);
            if (r.vault == address(0)) revert InvalidReceipt();
            if (r.status == 0) {
                if (
                    stage != 0 || !dispatched[digest] || r.suiteId == bytes32(0) || r.createdAt < e.notBefore
                        || r.createdAt > e.expiresAt || r.createdAt > block.timestamp
                ) revert InvalidReceipt();
                createdVault[digest] = r.vault;
                createdSuite[digest] = r.suiteId;
                createdAt[digest] = r.createdAt;
                catalogue.reserveRemote(e.instanceId, r.suiteId, r.createdAt);
                receiptStage[digest] = 1;
            } else if (r.status == 1) {
                if (
                    stage != 1 || r.vault != createdVault[digest] || r.suiteId != createdSuite[digest]
                        || r.createdAt != createdAt[digest] || (!_finalizedSource(e.instanceId)&&!authorizationStillValid(digest))
                ) revert InvalidReceipt();
                catalogue.activateRemote(e.instanceId, r.vault, r.installationHash);
                registry.registerRemotePool(poolId, e.targetChainId, r.vault, e.instanceId, e.modelId);
                catalogue.recordFinalizedInstallation(e.instanceId, r.vault);
                poolInstallationEnvelope[poolId] = digest;
                address recovered = recoveredEnvelopeReceiver[digest];
                if (recovered != address(0)) {
                    recoveredPoolReceiver[poolId] = recovered;
                    recoveredPoolReceiverCodeHash[poolId] = recoveredEnvelopeReceiverCodeHash[digest];
                }
                receiptStage[digest] = 2;
            } else if (r.status == 2) {
                if (
                    stage != 2 || r.vault != createdVault[digest] || r.suiteId != createdSuite[digest]
                        || poolInstallationEnvelope[poolId] != digest
                ) revert InvalidReceipt();
                registry.markRemotePoolStarted(poolId);
                receiptStage[digest] = 3;
            } else {
                revert InvalidReceipt();
            }
        } else {
            if (r.status == 3) {
                if (
                    stage != 0 || !dispatched[digest] || r.createdAt < e.notBefore || r.createdAt > e.expiresAt
                        || r.createdAt > block.timestamp
                ) revert InvalidReceipt();
                registry.applyRemoteRetirement(poolId, e.decisionId, e.revision);
                _retirementConfirmedAt[digest] = uint64(block.timestamp);
                receiptStage[digest] = 1;
            } else if (r.status == 4) {
                if (stage != 1) revert InvalidReceipt();
                registry.finalizeRemoteRetirement(poolId);
                receiptStage[digest] = 2;
                delete poolRetirementEnvelope[poolId];
            } else if (r.status == 5) {
                if (stage != 0) revert InvalidReceipt();
                registry.acknowledgeRemoteNonExecution(
                    poolId, e.decisionId, e.revision, keccak256(abi.encode(r, proof))
                );
                receiptStage[digest] = 3;
                delete poolRetirementEnvelope[poolId];
            } else {
                revert InvalidReceipt();
            }
        }
        emit ReceiptApplied(digest, r.status, poolId, keccak256(proof));
    }

    function _finalizedSource(bytes32 id)private view returns(bool){return sourceProofReceipts(id);}
    function sourceProofReceipts(bytes32 id)public view returns(bool){
        bytes32 digest=instanceEnvelope[id];if(digest==0)return false;
        address registry_=IAdmissionDirectoryCatalogue(address(catalogue)).admissionRegistry();
        address module=IRemoteAdmissionDirectory(registry_).networkAdmissions();if(module==address(0))return false;
        (bool ok,bytes memory raw)=module.staticcall(abi.encodeWithSignature("canonicalReceiptAdapters(uint256)",envelopes[digest].targetChainId));
        return ok&&raw.length==32&&abi.decode(raw,(address))!=address(0)&&abi.decode(raw,(address))==receiverAtRequest[digest];
    }

    function reportRemoteSafety(bytes32 poolId, uint64 revision, bytes32 evidence, bytes calldata proof)
        external
        nonReentrant
    {
        address receiver = _poolAdapter(poolId);
        if (
            evidence == bytes32(0) || proof.length == 0 || proof.length > 65536 || msg.sender != receiver
                || !IReceivedChainAdapter(msg.sender).verifySafety(poolId, revision, evidence, proof)
        ) revert Unauthorized();
        registry.notifyRemoteSafety(poolId, revision, evidence);
    }

    function _storeWithReceiver(Envelope memory e, address receiver) private returns (bytes32 digest) {
        digest = keccak256(abi.encode(address(this), e));
        envelopes[digest] = e;
        receiverAtRequest[digest] = receiver;
        receiverCodeHashAtRequest[digest] = receiver.codehash;
        emit EnvelopePrepared(digest, e.targetChainId, e.kind, e.decisionId);
    }

    /// The command journal is bound by the sealed network admission module.
    function capacityJournal() external view returns (address) {
        address registry_ = IAdmissionDirectoryCatalogue(address(catalogue)).admissionRegistry();
        return IRemoteCommandJournal(IRemoteAdmissionDirectory(registry_).networkAdmissions()).commandJournal();
    }

    /// Uses the same per-pool pin, code hash and authenticated rotation as emergency receipts.
    function capacityReceiptAdapter(bytes32 poolId) external view returns (address) {
        return _poolAdapter(poolId);
    }

    function _poolAdapter(bytes32 poolId) private view returns (address receiver) {
        bytes32 hash;
        (receiver, hash) = _pinnedPoolReceiver(poolId);
        if (receiver.code.length == 0 || receiver.codehash != hash
            || IReceivedChainAdapter(receiver).gateway() != address(this)
            || IReceivedChainAdapter(receiver).remoteChainId() != registry.remotePoolChain(poolId)) revert Unauthorized();
    }

    function _pinnedPoolReceiver(bytes32 poolId) private view returns (address receiver, bytes32 hash) {
        receiver = recoveredPoolReceiver[poolId];
        if (receiver != address(0)) return (receiver, recoveredPoolReceiverCodeHash[poolId]);
        receiver = companyPoolReceiver[poolId];
        if (receiver != address(0)) return (receiver, companyPoolReceiverCodeHash[poolId]);
        bytes32 installation = poolInstallationEnvelope[poolId];
        if (installation == bytes32(0) || envelopes[installation].targetChainId != registry.remotePoolChain(poolId)) {
            revert Unauthorized();
        }
        return (receiverAtRequest[installation], receiverCodeHashAtRequest[installation]);
    }

    function _envelopeAdapter(bytes32 digest) private view returns (address receiver) {
        receiver = recoveredEnvelopeReceiver[digest];
        bytes32 hash = recoveredEnvelopeReceiverCodeHash[digest];
        if (receiver == address(0)) {
            receiver = receiverAtRequest[digest];
            hash = receiverCodeHashAtRequest[digest];
        }
        if (receiver == address(0) || receiver.code.length == 0 || receiver.codehash != hash
            || IReceivedChainAdapter(receiver).gateway() != address(this)
            || IReceivedChainAdapter(receiver).remoteChainId() != envelopes[digest].targetChainId) revert Unauthorized();
    }

    function _recoveryTarget(uint256 chain) private view returns(bytes32) {
        (address target,bytes32 hash)=catalogue.receivedChainReceiver(chain);
        return keccak256(abi.encode(target,hash));
    }
    function _recoveryAuthority(uint256 chain,address receiver) private view returns(IReceivedRecoveryProof) {
        address directory=IAdmissionDirectoryCatalogue(address(catalogue)).admissionRegistry();
        return IReceivedRecoveryProof(IRemoteAdmissionDirectory(directory).assertRecoveryAuthority(chain,receiver));
    }
    function _independentRecoveryAuthority(uint256 chain,address receiver) private view returns(IReceivedRecoveryProof authority) {
        authority=_recoveryAuthority(chain,receiver);
        if(address(authority)==receiver)revert InvalidReceipt();
    }
    function _adapter(uint256 chain) private view returns (address receiver) {
        if (chain == 0 || chain == block.chainid) revert Unauthorized();
        bytes32 hash;
        (receiver, hash) = catalogue.receivedChainReceiver(chain);
        if (
            receiver.code.length == 0 || receiver.codehash != hash
                || IReceivedChainAdapter(receiver).gateway() != address(this)
                || IReceivedChainAdapter(receiver).remoteChainId() != chain
        ) revert Unauthorized();
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceExecutionLib, ICompanyVault} from "liquidhub-governance/GovernanceExecutionLib.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {GovernanceChainGateway as Gateway} from "liquidhub-governance/GovernanceChainGateway.sol";
import {RemoteNetworkTypes as N} from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {CanonicalComponentDeployer} from "liquidhub-governance/multichain/CanonicalComponentDeployer.sol";
import {CanonicalFinalityStore} from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {RollupStateOracle} from "liquidhub-governance/multichain/RollupStateOracle.sol";
import {FinalizedStateProofVerifier} from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {GovernanceExposureJournal} from "liquidhub-governance/GovernanceExposureJournal.sol";
import {GovernanceAdmissionRegistry} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {RemoteTreasuryInstallationGuard}from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {GovernanceEligibilityMirror} from "liquidhub-governance/multichain/GovernanceEligibilityMirror.sol";
import {FinalizedCheckpointReceiver} from "liquidhub-governance/multichain/FinalizedCheckpointReceiver.sol";
import {GovernanceCheckpointJournal} from "liquidhub-governance/multichain/GovernanceCheckpointJournal.sol";
import {IPoolCatalogue,IGovernanceLifecycleRegistry,IApprovedPoolFactory} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {IObjectivePoolSafety} from "liquidhub-governance/interfaces/IObjectivePoolSafety.sol";
import {FactoryTypes as F,IPoolSuiteValidator} from "../FactoryTypes.sol";
import {ApprovedPoolFactory} from "../ApprovedPoolFactory.sol";
import {PoolSuiteInstaller} from "../PoolSuiteInstaller.sol";

import "./RemotePoolInterfaces.sol";
import {RemoteNetworkValidation}from "./RemoteNetworkValidation.sol";
import {RemoteInstallationValidation}from "./RemoteInstallationValidation.sol";
import {RemoteInstallationBook}from "./RemoteInstallationBook.sol";
/// @notice Chain-local, non-upgradeable executor of independently finalized
/// Arbitrum decisions. No administrator may supply a command or replace a link.
/// Pool construction and its custody/economics stay in the native suite.
interface IRemoteCapacityWitness {
    function capacityWitness(bytes32 pool, uint64 order, uint8 tier, uint64 eta) external returns (bytes32);
}

contract RemotePoolCoordinator {
    mapping(bytes32=>bytes32)public commitments; // Proof ABI: STORAGE SLOT ZERO.
    RemoteNetworkValidation public immutable networkValidation;
    RemoteInstallationValidation public immutable installationValidation;
    bytes32 private immutable _installationValidationCodeHash;
    RemoteInstallationBook public immutable installationBook;
    RemoteTreasuryInstallationGuard public immutable treasuryInstallationGuard;
    N.Config private _config;
    N.Components private _components;
    bool public installationSealed;
    bool private _entered;
    mapping(bytes32=>bool)public finalizedInstallation;
    mapping(address=>bool)public installationFinalized;
    mapping(address=>bool)public companyInstalled;
    mapping(bytes32=>address)public poolVault;
    mapping(bytes32=>uint64)public quarantineUntil;
    mapping(bytes32=>bool)public quarantineUsed;
    mapping(bytes32=>bool)public consumedRetirements;
    mapping(bytes32=>Gateway.Receipt)private _retirementReceipts;
    mapping(bytes32=>bytes32)public companyInstallationHash;
    error Unauthorized();
    error InvalidCommand();
    error InvalidComponent();
    error Expired();
    event NetworkPublished(bytes32 indexed key,bytes32 commitment,N.Config config,N.Components components);
    event InstallationImported(bytes32 indexed digest,bytes32 indexed instance,address factory,bytes configuration);
    event RemoteReceiptPublished(bytes32 indexed digest,uint8 indexed status,Gateway.Receipt receipt);
    event CompanyPoolIntegrated(address indexed vault,bytes32 indexed model,bytes32 commitment);
    modifier nonReentrant(){if(_entered)revert Unauthorized();_entered=true;_;_entered=false;}
    constructor(N.Config memory c){
        // An independently constructed reference authenticates the deployer
        // runtime including its immutable root, not candidate getters.
        CanonicalComponentDeployer referenceDeployer=new CanonicalComponentDeployer(c.creationRoot);
        if(c.componentDeployer.codehash!=address(referenceDeployer).codehash)revert InvalidComponent();
        _assertHelper(c,bytes32("REMOTE_NETWORK_VALIDATION"),c.networkValidation,c.networkValidationCreationHash);
        _assertHelper(c,bytes32("REMOTE_INSTALL_VALIDATION"),c.installationValidation,c.installationValidationCreationHash);
        networkValidation=RemoteNetworkValidation(c.networkValidation);
        installationValidation=RemoteInstallationValidation(c.installationValidation);
        _installationValidationCodeHash=c.installationValidation.codehash;
        installationBook=new RemoteInstallationBook(c.networkValidation,c.installationValidation);
        bytes memory guardCode = networkValidation.guardCodeForConfiguration(c);
        address guard;
        assembly ("memory-safe") { guard := create(0, add(guardCode, 32), mload(guardCode)) }
        if(guard.code.length==0)revert InvalidComponent();
        treasuryInstallationGuard=RemoteTreasuryInstallationGuard(guard);
        _config=c;
    }
    function configuration()external view returns(N.Config memory){return _config;}
    function networkComponents()external view returns(N.Components memory){return _components;}
    function sourceChainId()external view returns(uint256){return _config.sourceChainId;}
    function founder()external view returns(address){return _config.founder;}
    function companySafe()external view returns(address){return _config.companySafe;}
    function governance()external view returns(address){return address(this);}
    function catalogue()external view returns(address){return address(this);}
    function registry()external view returns(address){return _components.registry;}
    function localVoting()external view returns(address){return _components.voting;}
    function exposure()external view returns(address){return _components.exposure;}
    function bounty()external view returns(address){return _components.treasury;}
    function admissionRegistry()external view returns(address){return _components.admissionGuard;}
    /// @notice Company-only code-family extension. Ballots and public callers
    /// cannot add code; approved exact models keep the fixed installation checks.
    function approveCompanyModel(G.ModelPublication calldata) external {
        if(msg.sender!=_config.companySafe||!installationSealed)revert Unauthorized();
        (bytes32 modelHash,bytes32 approval)=abi.decode(_callBook(),(bytes32,bytes32));
        commitments[N.companyModelKey(modelHash)]=approval;
    }
    function _assertHelper(N.Config memory c,bytes32 role,address component,bytes32 prefixHash)private view{
        if(component.code.length==0||CanonicalComponentDeployer(c.componentDeployer).commitments(bytes32(uint256(uint160(component))))
            !=keccak256(abi.encode(role,component,prefixHash,keccak256(""))))revert InvalidComponent();
    }
    function admittedDependencies(bytes32)external view returns(bool){_bookRead();}
    function externalDependenciesApproved(bytes32,bytes calldata)external view returns(bool){_bookRead();}
    function instanceEnvelope(bytes32)external view returns(bytes32){_bookRead();}
    function commandHash(bytes32)external view returns(bytes32){_bookRead();}
    function suiteCreatedAt(bytes32)external view returns(uint64){_bookRead();}
    function sourceReservedAt(bytes32)external view returns(uint64){_bookRead();}
    /// @dev Fixed immutable read-only book. Only the listed view selectors
    /// reach this path; callers cannot choose a target, mutate state or relay
    /// value. Return copying is bounded by the maximum configuration payload.
    function _bookRead()private view{_readFrom(address(installationBook));}
    function _readFrom(address target)private view{
        assembly("memory-safe"){
            let data:=mload(0x40)
            if gt(calldatasize(),32768){revert(0,0)}
            calldatacopy(data,0,calldatasize())
            let ok:=staticcall(gas(),target,data,calldatasize(),0,0)
            let size:=returndatasize()
            if gt(size,32768){revert(0,0)}
            returndatacopy(data,0,size)
            if iszero(ok){revert(data,size)}
            return(data,size)
        }
    }
    function eligibleThroughoutPeriod(address,uint64,uint64,uint64,uint64)external view returns(bool){
        _readFrom(_components.eligibilityMirror);
    }
    function initialize(N.Components calldata c,N.ComponentCertificate[]calldata certificates,RollupStateOracle.Source calldata homePolicy)
        external nonReentrant
    {
        if(installationSealed)revert Unauthorized();
        if (keccak256(msg.data) != CanonicalFinalityStore(_config.finalityStore).remoteBootstrapCallHash()) {
            revert InvalidComponent();
        }
        bytes32[3]memory templates=networkValidation.assertNetwork(address(this),_config,c,certificates,homePolicy);
        installationBook.configureTemplates(templates);
        _components=c;
        if(address(installationValidation).codehash != _installationValidationCodeHash) revert InvalidComponent();
        bytes memory bootstrapCall = abi.encodeCall(RemoteInstallationValidation.bootstrap,(address(this),_config,c,homePolicy));
        // Only the certified, runtime-pinned helper can initialize components as this coordinator.
        // The selector and arguments are fixed here; initialize is atomic and seals on success.
        // forge-lint: disable-next-line(controlled-delegatecall)
        (bool initialized,bytes memory reason)=address(installationValidation).delegatecall(bootstrapCall);
        if(!initialized){assembly("memory-safe"){revert(add(reason,32),mload(reason))}}
        installationSealed=true;
        bytes32 key=N.networkKey(block.chainid,_config.network,address(this));bytes32 value=keccak256(abi.encode(_config,c));
        commitments[key]=value;emit NetworkPublished(key,value,_config,c);
    }
    function packageCommitment()external view returns(bytes32){return commitments[N.networkKey(block.chainid,_config.network,address(this))];}
    function exportNetwork()external view returns(N.Config memory,N.Components memory,bytes32){return(_config,_components,commitments[N.networkKey(block.chainid,_config.network,address(this))]);}
    function deployTreasury(bytes calldata prefix,bytes calldata arguments,bytes32 salt,bytes32[]calldata proof)external returns(address){
        if(installationSealed)revert Unauthorized();
        return CanonicalComponentDeployer(_config.componentDeployer).deployTreasury(prefix,arguments,salt,proof,_config.companySafe);
    }
    function deploySuiteComponent(bytes calldata prefix,bytes calldata arguments,bytes32 salt,bytes32[]calldata proof,bool validator,bytes32 protocol)
        external returns(address)
    {
        if(!installationSealed)revert Unauthorized();
        return CanonicalComponentDeployer(_config.componentDeployer).deploySuiteComponent(prefix,arguments,salt,proof,validator,protocol,address(this));
    }
    function importInstallation(N.Installation calldata,FinalizedStateProofVerifier.State calldata,bytes[]calldata,
        N.ComponentCertificate calldata,N.ComponentCertificate calldata,N.ComponentCertificate calldata)
        external nonReentrant returns(bool)
    {
        // Both entry points have the same selector. The immutable book checks the
        // original dossier and proof, with this coordinator as the caller.
        return abi.decode(_callBook(),(bool));
    }
    function _callBook() private returns(bytes memory result) {
        bool ok;
        (ok,result)=address(installationBook).call(msg.data);
        if(!ok){assembly("memory-safe"){revert(add(result,32),mload(result))}}
    }
    function model(bytes32)external view returns(G.ModelPublication memory,bool,uint64){_bookRead();}
    function authorization(bytes32)external view returns(G.InstanceAuthorization memory){_bookRead();}
    function configuration(bytes32)external view returns(bytes memory){_bookRead();}
    function assertCanStart(bytes32)external view returns(G.InstanceAuthorization memory){_bookRead();}
    function assertCanContinue(bytes32)external view returns(G.InstanceAuthorization memory){_bookRead();}
    function reserve(bytes32 id,bytes32 suiteId,address first)external{_receipt(id,installationBook.reserve(msg.sender,id,suiteId,first));}
    function activate(bytes32 id,address vault,bytes32 hash)external{installationBook.activate(msg.sender,id,vault,hash);}
    function isPreparingTreasurySource(bytes32,address,address)external view returns(bool){_bookRead();}
    function activatedInstallation(bytes32,address)external view returns(bytes32,uint8){_bookRead();}
    function finalizeApprovedInstallation(bytes32 id,address vault,address engine,address hedge,bytes32 protocol,uint32 version)external nonReentrant{
        G.InstanceAuthorization memory a=installationBook.authorization(id);(G.ModelPublication memory p,,)=installationBook.model(a.request.modelId);
        if(msg.sender!=p.factory||installationFinalized[vault]||a.state!=G.InstanceState.Activated||a.vault!=vault||p.protocolId!=protocol||version!=1)revert Unauthorized();
        installationValidation.assertGovernedActors(msg.sender,id,vault,engine,hedge);
        installationFinalized[vault]=true;
        _install(vault,engine,hedge,p.modelId,uint8(p.profile),protocol,version,id);
        finalizedInstallation[id]=true;
        poolVault[keccak256(abi.encode(block.chainid,vault,id))]=vault;
        _receipt(id,Gateway.Receipt(1,vault,a.suiteId,a.request.installationHash,installationBook.suiteCreatedAt(id),0));
    }
    function _install(address vault,address engine,address hedge,bytes32 modelId,uint8 profile,bytes32 protocol,uint32 version,bytes32 instance)private{
        IRemoteRegistry(_components.registry).installApprovedVault(vault,engine,hedge,modelId,profile,protocol,version);
        GovernanceExposureJournal journal=GovernanceExposureJournal(_components.exposure);
        bool first=!journal.installationSealed();journal.addSource(vault,first?bytes32(0):instance);
        if(first)journal.sealInstallation();
        IRemoteVoting(_components.voting).registerPool(vault,engine,hedge,modelId);
        IObjectivePoolSafety(_components.safety).registerPoolForFamily(vault,engine,hedge,profile,protocol);
    }
    function recordFinalizedInstallation(bytes32,address)external pure{revert Unauthorized();}
    function applyGovernanceAction(G.Action,bytes calldata,bytes32,uint64)external pure{revert Unauthorized();}
    function _receipt(bytes32 id,Gateway.Receipt memory r)private{
        bytes32 digest=installationBook.instanceEnvelope(id);bytes32 key=N.receiptKey(digest,r.status);bytes32 value=keccak256(abi.encode(r));
        if(commitments[key]!=0&&commitments[key]!=value)revert InvalidCommand();commitments[key]=value;
        emit RemoteReceiptPublished(digest,r.status,r);
    }
    function publishStarted(bytes32 id)external{
        G.InstanceAuthorization memory a=installationBook.authorization(id);
        if(!finalizedInstallation[id]||!IRemotePool(a.vault).initialPositionEstablished())revert InvalidCommand();
        _receipt(id,Gateway.Receipt(2,a.vault,a.suiteId,a.request.installationHash,installationBook.suiteCreatedAt(id),0));
    }
    function isModelQuarantined(bytes32 id)external view returns(bool){return block.timestamp<quarantineUntil[installationBook.modelQuarantineKey(id)];}
    function quarantineModel(bytes32 id)external{
        if(msg.sender!=_config.companySafe)revert Unauthorized();
        bytes32 key=installationBook.modelQuarantineKey(id);if(key==0||quarantineUsed[key])revert Unauthorized();
        quarantineUsed[key]=true;quarantineUntil[key]=uint64(block.timestamp+10 days);
    }
    function applyCapacity(bytes32 pool, uint64 order, uint8 tier, uint64 eta,
        FinalizedStateProofVerifier.State calldata state, bytes[] calldata proof) external nonReentrant {
        address vault = poolVault[pool];
        if (vault == address(0) || order == 0 || block.timestamp < eta || block.timestamp >= G.capacityDeadline(eta)) revert InvalidCommand();
        installationBook.assertStored(state,proof,N.capacityKey(block.chainid,pool,order),keccak256(abi.encode(tier,eta)),eta);
        address controller = GovernanceExecutionLib.applyCapacityChange(
            IRemoteRegistry(_components.registry), vault, tier, order
        );
        _recordCapacity(controller, pool, order, tier, eta);
    }

    function publishCapacityState(bytes32 pool) external nonReentrant {
        _recordCapacity(ICompanyVault(poolVault[pool]).pauseController(), pool, 0, 0, 0);
    }

    function _recordCapacity(address controller, bytes32 pool, uint64 order, uint8 tier, uint64 eta) private {
        bytes32 value = IRemoteCapacityWitness(controller).capacityWitness(pool, order, tier, eta);
        // Only the coordinator derives the key. Even a future model cannot overwrite another command.
        commitments[N.receiptKey(G.capacityReceiptId(block.chainid, pool, order, tier, eta), 6)] = value;
    }

    function applyRetirement(N.Retirement calldata command,FinalizedStateProofVerifier.State calldata state,bytes[]calldata proof)external nonReentrant{
        Gateway.Envelope calldata e=command.envelope;
        if(block.timestamp<e.notBefore||block.timestamp>e.expiresAt
            ||e.configurationHash!=keccak256(abi.encode(e.canonicalPoolId,command.reason,command.evidence)))revert InvalidCommand();
        (bytes32 digest,address vault)=_verifyRetirement(command,state,proof);
        IObjectivePoolSafety(_components.safety).assertEvidence(vault,command.reason,command.evidence);
        consumedRetirements[digest]=true;
        IRemoteRegistry(_components.registry).applyAuthenticatedRemoteRetirement(vault,e.decisionId);
        Gateway.Receipt memory r=Gateway.Receipt(3,vault,bytes32(0),bytes32(0),uint64(block.timestamp),e.revision);
        _retirementReceipts[digest]=r;
        _publishRetirementReceipt(digest,r);
    }
    function publishRetired(bytes32 digest)external{
        Gateway.Receipt memory r=_retirementReceipts[digest];
        (,,,,uint8 lifecycle,,)=IRemoteRegistry(_components.registry).governancePools(r.vault);
        if(r.status!=3||lifecycle!=2)revert InvalidCommand();r.status=4;
        _publishRetirementReceipt(digest,r);
    }
    function recordRetirementNonExecution(N.Retirement calldata command,FinalizedStateProofVerifier.State calldata state,bytes[]calldata proof)external nonReentrant{
        Gateway.Envelope calldata e=command.envelope;
        (bytes32 digest,address vault)=_verifyRetirement(command,state,proof);
        if(block.timestamp<=e.expiresAt)IObjectivePoolSafety(_components.safety).assertCleared(vault,command.reason,command.evidence);
        consumedRetirements[digest]=true;
        Gateway.Receipt memory r=Gateway.Receipt(5,vault,bytes32(0),bytes32(0),uint64(block.timestamp),e.revision);
        _publishRetirementReceipt(digest,r);
    }
    function _verifyRetirement(N.Retirement calldata command,FinalizedStateProofVerifier.State calldata state,bytes[] calldata proof)
        private view returns(bytes32 digest,address vault)
    {
        Gateway.Envelope calldata e=command.envelope;
        if(e.sourceChainId!=42161||e.targetChainId!=block.chainid||e.nonce==0||e.decisionId==0
            ||e.kind!=Gateway.Kind.Retirement)revert InvalidCommand();
        digest=keccak256(abi.encode(_config.sourceGateway,e));
        installationBook.assertStored(state,proof,N.retirementKey(digest),keccak256(abi.encode(command)),e.notBefore);
        vault=poolVault[e.canonicalPoolId];
        if(vault==address(0)||consumedRetirements[digest])revert InvalidCommand();
    }
    function _publishRetirementReceipt(bytes32 digest,Gateway.Receipt memory receipt) private {
        commitments[N.receiptKey(digest,receipt.status)]=keccak256(abi.encode(receipt));
        emit RemoteReceiptPublished(digest,receipt.status,receipt);
    }
    function publishSafety(bytes32 canonicalPool)external returns(uint64 revision,bytes32 evidence){
        address vault=poolVault[canonicalPool];
        (,,,,,,bool safetyClosed)=IRemoteRegistry(_components.registry).governancePools(vault);
        if(vault==address(0)||!safetyClosed)revert InvalidCommand();
        revision=IRemoteRegistry(_components.registry).safetyClosureRevision(vault);
        evidence=keccak256(abi.encode(block.chainid,_config.network,canonicalPool,revision,"SEALED_SAFE_SAFETY_CLOSURE"));
        commitments[keccak256(abi.encode("SAFETY_V1",canonicalPool,revision))]=evidence;
    }
    function publishIncident(bytes32 canonicalPool,uint8 reason,bytes32 evidence)external returns(uint64 observedAt,bool permanent){
        address vault=poolVault[canonicalPool];if(vault==address(0)||reason<1||reason>3)revert InvalidCommand();
        IObjectivePoolSafety safety=IObjectivePoolSafety(_components.safety);
        permanent=reason==1&&safety.isPrincipalDrain(vault,evidence);
        if(!permanent)safety.assertEvidence(vault,reason,evidence);
        observedAt=uint64(block.timestamp);
        commitments[keccak256(abi.encode("INCIDENT_V1",canonicalPool,reason,evidence,observedAt))]=keccak256(abi.encode(observedAt,permanent));
    }
    /// @notice Anyone can publish a positive recovery observation for a
    /// reversible fault. The finality receiver can prove this storage value.
    function publishIncidentClearance(bytes32 canonicalPool,uint8 reason,bytes32 evidence)external returns(uint64 clearedAt){
        address vault=poolVault[canonicalPool];if(vault==address(0)||reason<1||reason>3||evidence==0)revert InvalidCommand();
        IObjectivePoolSafety(_components.safety).assertCleared(vault,reason,evidence);
        clearedAt=uint64(block.timestamp);
        commitments[keccak256(abi.encode("INCIDENT_CLEAR_V1",canonicalPool,reason,evidence,clearedAt))]=keccak256(abi.encode(clearedAt));
    }
    function registerCompanyVault(address vault,address engine,address hedge,bytes32 modelId,uint8 profile,bytes32 protocol,uint32 version)external nonReentrant{
        if(msg.sender!=_config.companySafe||!installationSealed||installationFinalized[vault]||modelId==0||profile>2||version!=1)revert Unauthorized();
        installationValidation.assertCompany(address(this),_config,_components,vault,engine,hedge);
        companyInstalled[vault]=true;installationFinalized[vault]=true;
        _install(vault,engine,hedge,modelId,profile,protocol,version,bytes32(0));
        bytes32 hash=keccak256(abi.encode(block.chainid,vault,modelId,engine,hedge,protocol,version));
        bytes32 instance=keccak256(abi.encode("company-manual",block.chainid,vault));
        bytes32 canonicalPool=keccak256(abi.encode(block.chainid,vault,instance));
        poolVault[canonicalPool]=vault;companyInstallationHash[canonicalPool]=hash;
        commitments[keccak256(abi.encode("COMPANY_INSTALLATION",block.chainid,vault,modelId,hash))]=hash;
        emit CompanyPoolIntegrated(vault,modelId,hash);
    }
    function publishCompanyStarted(bytes32 canonicalPool)external{
        address vault=poolVault[canonicalPool];bytes32 hash=companyInstallationHash[canonicalPool];
        if(hash==0||vault==address(0)||!IRemotePool(vault).initialPositionEstablished())revert InvalidCommand();
        commitments[N.receiptKey(canonicalPool,2)]=keccak256(abi.encode("first-mint",canonicalPool,hash));
    }
    /// @notice Exceptional receiver cutover requires the original local Safe
    /// and the exact independently proved current Arbitrum gateway state.
    /// It cannot replace that Safe, create a vote or rewrite an installed pool.
    function authorizeReceiverRecovery(uint8 kind,bytes32 subject,bytes32 stateHash,address receiver,bytes32 pendingRetirement,
        FinalizedStateProofVerifier.State calldata state,bytes[]calldata proof)external nonReentrant{
        if(msg.sender!=_config.companySafe||kind>1||subject==0||stateHash==0||receiver==address(0)
            ||(kind==0&&poolVault[subject]==address(0)))revert Unauthorized();
        bytes32 commandKey=keccak256(abi.encode("RECOVERY_COMMAND_V1",kind,subject,stateHash,receiver));
        installationBook.assertStored(state,proof,commandKey,keccak256(abi.encode(kind,subject,stateHash,receiver,pendingRetirement)),0);
        if(pendingRetirement!=0&&!consumedRetirements[pendingRetirement]){
            // An unexecuted retirement cannot remain executable through the
            // old pin. A real completed receipt remains provable unchanged.
            consumedRetirements[pendingRetirement]=true;
            Gateway.Receipt memory r=Gateway.Receipt(5,poolVault[subject],bytes32(0),bytes32(0),uint64(block.timestamp),0);
            _publishRetirementReceipt(pendingRetirement,r);
        }
        bytes32 key=kind==0?keccak256(abi.encode("POOL_RECOVERY_V1",subject,stateHash,receiver)):
            keccak256(abi.encode("INSTALLATION_RECOVERY_V1",subject,stateHash,receiver));
        commitments[key]=stateHash;
    }
}

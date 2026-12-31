// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {GovernanceChainGateway as Gateway} from "liquidhub-governance/GovernanceChainGateway.sol";
import {RemoteNetworkTypes as N} from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {CanonicalComponentDeployer} from "liquidhub-governance/multichain/CanonicalComponentDeployer.sol";
import {CanonicalFinalityStore} from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {RollupStateOracle} from "liquidhub-governance/multichain/RollupStateOracle.sol";
import {FinalizedStateProofVerifier} from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {GovernanceExposureJournal} from "liquidhub-governance/GovernanceExposureJournal.sol";
import {GovernanceAdmissionRegistry} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {GovernanceEligibilityMirror} from "liquidhub-governance/multichain/GovernanceEligibilityMirror.sol";
import {FinalizedCheckpointReceiver} from "liquidhub-governance/multichain/FinalizedCheckpointReceiver.sol";
import {GovernanceCheckpointJournal} from "liquidhub-governance/multichain/GovernanceCheckpointJournal.sol";
import {IPoolCatalogue,IGovernanceLifecycleRegistry,IApprovedPoolFactory} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {IObjectivePoolSafety} from "liquidhub-governance/interfaces/IObjectivePoolSafety.sol";
import {FactoryTypes as F,IPoolSuiteValidator} from "../FactoryTypes.sol";
import {ApprovedPoolFactory} from "../ApprovedPoolFactory.sol";

import "./RemotePoolInterfaces.sol";
import {RemoteNetworkValidation}from "./RemoteNetworkValidation.sol";
import {RemoteInstallationValidation}from "./RemoteInstallationValidation.sol";
interface ICoordinatorContext {
    function configuration() external view returns (N.Config memory);
    function networkComponents()external view returns(N.Components memory);
    function installationSealed()external view returns(bool);
    function isModelQuarantined(bytes32)external view returns(bool);
}
/// @notice Immutable Coordinator-only decision book, never custody or economics.
/// It has no upgrade, owner setter, arbitrary call or independent admission port.
contract RemoteInstallationBook {
    address public immutable coordinator;

    RemoteNetworkValidation public immutable networkValidation;
    RemoteInstallationValidation public immutable installationValidation;
    mapping(bytes32=>G.ModelPublication)private _models;
    mapping(bytes32=>G.InstanceAuthorization)private _authorizations;
    mapping(bytes32=>bytes)private _configurations;
    mapping(bytes32=>bytes32)public instanceEnvelope;
    mapping(bytes32=>bytes32)public commandHash;
    // Source installation clock starts once, at the first real local reserve.
    // Arbitrum startedAt remains part of the authenticated command identity.
    mapping(bytes32=>uint64)public sourceReservedAt;
    mapping(bytes32=>bytes32)public sourceBlockHash;
    mapping(bytes32=>bool)public admittedDependencies;
    // The descriptor covers shared external services only. Every installation
    // separately proves its own model/family holds throughout its lifetime.
    function externalDependenciesApproved(bytes32 protocolId,bytes calldata descriptor)external view returns(bool){
        bytes32 key = keccak256(abi.encode(protocolId,keccak256(descriptor)));
        return key == _validatingDescriptor ||
            (installationValidation.dependencyRootCurrent(_network(),_descriptorProofBlock[key]) && _localDependenciesClear(key));
    }
    bytes32[3]public protectedTemplates;
    bool public templatesConfigured;
    mapping(bytes32=>bool) public companyApprovedModels;
    mapping(bytes32=>bytes32)public instanceDependencyReview;
    mapping(bytes32=>bytes32)public dependencyProofBlock;
    mapping(bytes32=>bool)public dependencyProofClear;
    mapping(bytes32=>bytes32[])private _localKeys;
    mapping(bytes32=>bool)public suspendedDependencies;
    mapping(bytes32=>bytes32)private _descriptorProofBlock;
    mapping(bytes32=>bytes32)private _instanceDescriptor;
    bytes32 private _validatingDescriptor;
    error Unauthorized();error InvalidCommand();error Expired();
    event InstallationImported(bytes32 indexed digest,bytes32 indexed instance,address factory,bytes configuration);
    event DependencyProofReceived(bytes32 indexed reviewHash,bytes32 indexed sourceBlock,bool clear);
    event DependencySuspensionSet(bytes32 indexed key,bool suspended,bytes32 indexed evidenceDigest);
    modifier onlyCoordinator(){if(msg.sender!=coordinator)revert Unauthorized();_;}
    constructor(address networkHelper,address installationHelper) {
        coordinator = msg.sender;
        networkValidation = RemoteNetworkValidation(networkHelper);
        installationValidation = RemoteInstallationValidation(installationHelper);
    }
    /// @notice Reuse the same source chain, proof verifier and current-root rule for installed vaults.
    function rotationAuthority(bytes32 blockHash) external view returns(address,bytes32,address,bool) {
        N.Config memory cfg=_network();
        return (cfg.sourceCatalogue,cfg.sourceNetwork,cfg.commandVerifier,
            installationValidation.dependencyRootCurrent(cfg,blockHash));
    }

    function _network() private view returns(N.Config memory) {return ICoordinatorContext(coordinator).configuration();}
    /// @notice The chain Safe can stop a dependency immediately, including
    /// before a command reaches this chain. Clearing this local hold cannot
    /// override a proven Arbitrum suspension.
    function setDependencySuspended(bytes32 key,bool suspended,bytes32 evidenceDigest) external {
        if(msg.sender!=_network().companySafe)revert Unauthorized();
        if(key==0||evidenceDigest==0||suspendedDependencies[key]==suspended)revert InvalidCommand();
        suspendedDependencies[key]=suspended;
        emit DependencySuspensionSet(key,suspended,evidenceDigest);
    }
    /// @notice Anyone may submit the current EIP-1186 flags. A single proof
    /// refresh covers all installed commands bound to this exact review.
    function refreshDependencyProofs(bytes32 instance,N.DependencyReview calldata review,
        FinalizedStateProofVerifier.State calldata state,bytes[][] calldata proofs) external returns(bool clear){
        bytes32 reviewHash=instanceDependencyReview[instance];
        bytes32 key = _instanceDescriptor[instance];
        bool sharedClear;
        (sharedClear,clear)=installationValidation.dependenciesClear(_network(),reviewHash,review,state,proofs);
        if (_localKeys[key].length == 0) _localKeys[key] = review.keys[:review.keys.length-N.MODEL_HOLD_COUNT];
        if (_localKeys[reviewHash].length == 0) _localKeys[reviewHash] = review.keys;
        _descriptorProofBlock[key] = sharedClear ? state.blockHash : bytes32(0);
        dependencyProofBlock[reviewHash]=state.blockHash;
        dependencyProofClear[reviewHash]=clear;
        emit DependencyProofReceived(reviewHash,state.blockHash,clear);
    }
    /// @notice New DEX families may be added by the local company Safe through
    /// the Coordinator, without changing this network's initial code root.
    function approveCompanyModel(G.ModelPublication calldata p) external onlyCoordinator returns(bytes32 modelHash,bytes32 commitment) {
        commitment=networkValidation.companyModelCommitment(coordinator,_network(),ICoordinatorContext(coordinator).networkComponents(),p);
        modelHash=keccak256(abi.encode(p));
        companyApprovedModels[modelHash]=true;
    }
    /// Only a model admitted to this book can identify a real custody venue.
    function modelQuarantineKey(bytes32 id) external view returns(bytes32) {
        G.ModelPublication storage p=_models[id];
        if(p.modelId==0)return 0;
        address venue=IRemoteValidator(p.validator).chainBindings().uniswapFactory;
        return keccak256(abi.encode(p.chainId,venue,p.templateRoot,p.profile));
    }
    function configureTemplates(bytes32[3]calldata roots)external onlyCoordinator{
        if(templatesConfigured)revert Unauthorized();for(uint256 i;i<3;++i){if(roots[i]==0)revert InvalidCommand();protectedTemplates[i]=roots[i];}templatesConfigured=true;
    }
    function assertStored(FinalizedStateProofVerifier.State calldata state,bytes[]calldata proof,bytes32 key,bytes32 value,uint64 notBefore)public view{
        if(!ICoordinatorContext(coordinator).installationSealed())revert Unauthorized();
        installationValidation.assertStored(_network(),state,proof,key,value,notBefore);
    }
    function _digest(Gateway.Envelope memory e)private view returns(bytes32){
        if(e.sourceChainId!=42161||e.targetChainId!=block.chainid||e.nonce==0||e.decisionId==0
            ||block.timestamp<e.notBefore||block.timestamp>e.expiresAt)revert InvalidCommand();
        return keccak256(abi.encode(_network().sourceGateway,e));
    }
    function importInstallation(N.Installation calldata command,FinalizedStateProofVerifier.State calldata state,bytes[]calldata proof,
        N.ComponentCertificate calldata factoryCertificate,N.ComponentCertificate calldata validatorCertificate,N.ComponentCertificate calldata riskCertificate)
        external onlyCoordinator returns(bool changed)
    {
        Gateway.Envelope memory e=command.envelope;bytes32 digest=_digest(e);bytes32 value=keccak256(abi.encode(command));
        if(commandHash[digest]!=0){
            assertStored(state,proof,N.installationKey(digest),value,e.notBefore);
            if(commandHash[digest]!=value)revert InvalidCommand();return false;
        }
        if(!ICoordinatorContext(coordinator).installationSealed())revert Unauthorized();
        G.InstanceAuthorization memory a=command.authorization;G.ModelPublication memory p=command.model;
        bool companyApproved=companyApprovedModels[keccak256(abi.encode(p))];
        if(!templatesConfigured||(!companyApproved&&p.templateRoot!=protectedTemplates[uint8(p.profile)]))revert InvalidCommand();
        if(_authorizations[e.instanceId].state!=G.InstanceState.None)revert InvalidCommand();
        if(_models[p.modelId].modelId!=0&&(keccak256(abi.encode(_models[p.modelId]))!=keccak256(abi.encode(p))
            ||command.program!=address(0)||command.programCodeHash!=0))revert InvalidCommand();
        if(command.dependencyDigest==0)revert InvalidCommand();
        admittedDependencies[command.dependencyDigest]=true;
        bytes32 policyKey=keccak256(abi.encode(p.protocolId,command.dependencyDigest));
        _validatingDescriptor=policyKey;
        installationValidation.assertInstallation(coordinator,_network(),ICoordinatorContext(coordinator).networkComponents(),command,state,proof,
            factoryCertificate,validatorCertificate,riskCertificate,networkValidation,companyApproved);
        delete _validatingDescriptor;
        _instanceDescriptor[e.instanceId]=policyKey;
        _models[p.modelId]=p;
        _authorizations[e.instanceId]=a;_configurations[e.configurationHash]=command.configuration;
        instanceEnvelope[e.instanceId]=digest;commandHash[digest]=value;
        instanceDependencyReview[e.instanceId]=command.dependencyReviewHash;
        sourceBlockHash[e.instanceId]=state.blockHash;
        emit InstallationImported(digest,e.instanceId,p.factory,command.configuration);return true;
    }
    function model(bytes32 id)external view returns(G.ModelPublication memory,bool,uint64){G.ModelPublication memory p=_models[id];return(p,p.modelId!=0,1);}
    function authorization(bytes32 id)external view returns(G.InstanceAuthorization memory){return _authorizations[id];}
    function configuration(bytes32 hash)external view returns(bytes memory){return _configurations[hash];}
    function suiteCreatedAt(bytes32 id)external view returns(uint64){return sourceReservedAt[id];}
    function _usable(bytes32 id,G.InstanceState expected)private view returns(G.InstanceAuthorization memory a){
        a=_authorizations[id];G.ModelPublication memory p=_models[a.request.modelId];
        if(a.state!=expected||p.modelId==0||p.factory.codehash!=p.factoryCodeHash||p.validator.codehash!=p.validatorCodeHash)revert InvalidCommand();
        bytes32 review = instanceDependencyReview[id];
        if(!dependencyProofClear[review] || !_localDependenciesClear(review)
            || !installationValidation.installationRootsCurrent(_network(),sourceBlockHash[id],dependencyProofBlock[review]))revert InvalidCommand();
        if(block.timestamp<uint256(a.eta)||block.timestamp>=uint256(a.eta)+G.MAX_INSTALLATION_WINDOW)revert Expired();
        if(expected==G.InstanceState.Installing&&(sourceReservedAt[id]==0||block.timestamp>=uint256(sourceReservedAt[id])+7 days))revert Expired();
        if(ICoordinatorContext(coordinator).isModelQuarantined(p.modelId))revert InvalidCommand();
    }
    function assertCanStart(bytes32 id)external view returns(G.InstanceAuthorization memory){return _usable(id,G.InstanceState.Available);}
    function assertCanContinue(bytes32 id)external view returns(G.InstanceAuthorization memory){return _usable(id,G.InstanceState.Installing);}
    function _localDependenciesClear(bytes32 key)private view returns(bool){
        bytes32[] storage keys=_localKeys[key];
        for(uint256 i;i<keys.length;++i)if(suspendedDependencies[keys[i]])return false;
        return true;
    }
    function reserve(address caller,bytes32 id,bytes32 suiteId,address first)external onlyCoordinator returns(Gateway.Receipt memory r){
        G.InstanceAuthorization storage a=_authorizations[id];G.ModelPublication storage p=_models[a.request.modelId];
        _usable(id,G.InstanceState.Available);
        if(caller!=p.factory||!IApprovedPoolFactory(caller).verifyFirstComponent(id,suiteId,first))revert Unauthorized();
        if(sourceReservedAt[id]!=0)revert InvalidCommand();
        a.suiteId=suiteId;a.state=G.InstanceState.Installing;sourceReservedAt[id]=uint64(block.timestamp);
        // A received family may use a different installer layout. The
        // authenticated, code-pinned factory must identify its vault; the
        // Coordinator checks the exact address again at activation.
        address vault=IApprovedPoolFactory(caller).predictedVault(id,suiteId);
        if(vault==address(0))revert InvalidCommand();
        return Gateway.Receipt(0,vault,suiteId,a.request.installationHash,sourceReservedAt[id],0);
    }
    function activate(address caller,bytes32 id,address vault,bytes32 hash)external onlyCoordinator{
        G.InstanceAuthorization storage a=_authorizations[id];G.ModelPublication storage p=_models[a.request.modelId];
        _usable(id,G.InstanceState.Installing);
        if(caller!=p.factory||a.request.installationHash!=hash||!IApprovedPoolFactory(caller).verifyInstallation(id,vault,hash))revert Unauthorized();
        a.vault=vault;a.state=G.InstanceState.Activated;a.activatedAt=uint64(block.timestamp);
    }
    function isPreparingTreasurySource(bytes32 id,address factory,address vault)external view returns(bool){
        G.InstanceAuthorization storage a=_authorizations[id];G.ModelPublication storage p=_models[a.request.modelId];
        if(a.state!=G.InstanceState.Installing||p.factory!=factory)return false;
        _usable(id,G.InstanceState.Installing);
        return ApprovedPoolFactory(factory).isPreparingSource(id,vault);
    }
    function activatedInstallation(bytes32 id,address vault)external view returns(bytes32,uint8){
        G.InstanceAuthorization storage a=_authorizations[id];G.ModelPublication storage p=_models[a.request.modelId];
        if(a.state!=G.InstanceState.Activated||a.vault!=vault||!IApprovedPoolFactory(p.factory).verifyInstallation(id,vault,a.request.installationHash))revert InvalidCommand();
        return(a.request.modelId,uint8(p.profile));
    }
 }

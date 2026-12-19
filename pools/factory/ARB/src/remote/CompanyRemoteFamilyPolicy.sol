// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {GovernanceAdmissionRegistry as A} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {ExternalDependencyLib as Dependencies}from "liquidhub-governance/ExternalDependencyLib.sol";
import {PoolExternalAddressReview}from "liquidhub-governance/PoolExternalAddressReview.sol";
import {PoolCatalogue} from "liquidhub-governance/PoolCatalogue.sol";
import {FinalizedStateProofVerifier} from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {CanonicalFinalityStore} from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {RemoteNetworkTypes as N} from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {PoolAuthorTerms} from "liquidhub-governance/PoolAuthorTerms.sol";
import {FactoryTypes as F} from "../FactoryTypes.sol";
import {GovernanceNetworkPolicyBook as Policies,IConstructionReader,IConstructionOrigin} from "./GovernanceNetworkPolicyBook.sol";
import {IRemoteFamilyInstallerPort,INativeInstallerPrediction} from "./GovernanceRemoteFamilyMirror.sol";

interface ICompanyFamilyNetwork {
    struct Network {N.Config config;N.Components components;address coordinator;bytes32 coordinatorCodeHash;bytes32 exporterCodeHash;bytes32 blockHash;bool installed;}
    function network(bytes32 certificate)external view returns(Network memory);
    function installedNetwork(uint256 chain)external view returns(bytes32);
    function networkIdentity(bytes32 certificate)external view returns(bytes32);
    function verifier()external view returns(address);
    function admissions()external view returns(address);
    function mirrorDeployer()external view returns(address);
    function finalityStore()external view returns(CanonicalFinalityStore);
    function assertNativePlanFamily(bytes32 certificate,G.ModelPublication calldata p,F.ChainBindings calldata b)external view returns(bytes32 resource,bytes32 routingBinding);
}
/// @notice Validation and append-only installer identity for the company's
/// additive remote code lane.
/// The source approval is a storage proof from the already authenticated
/// coordinator, whose immutable Safe is the sole author of that commitment.
/// This contract cannot publish models, replace roots or authorize a pool.
contract CompanyRemoteFamilyPolicy {
    function mirrorDeployer() public view returns(address){return ICompanyFamilyNetwork(address(admissions.networkAdmissions())).mirrorDeployer();}
    A public immutable admissions;
    Policies public immutable policyBook;
    bytes32 public immutable creationRoot;
    function portableComponentDeployer() external view returns(address){return IConstructionOrigin(mirrorDeployer()).portableComponentDeployer();}
    struct InstallerPort {address implementation;bytes32 codeHash;}
    mapping(bytes32=>InstallerPort)public installerPorts;
    struct PlanFamily {bool proved;bytes32 resource;bytes32 validatorCodeHash;bytes32 routingBinding;}
    mapping(bytes32=>PlanFamily) public planFamilies;
    mapping(bytes32=>bool) private nativeTargets;
    function nativeTarget(uint256 chain,address factory,address validator) public view returns(bool) {
        return nativeTargets[keccak256(abi.encode(chain,factory,validator))];
    }
    event PlanFamilyProved(bytes32 indexed modelId,bytes32 indexed certificate,bytes32 resource);
    error InvalidFamily();
    error InvalidPublication();
    /// @notice Read the pool dossier from the bound catalogue and check the
    /// exact configuration and Safe-approved assets for a network prerequisite.
    function assertPoolConfiguration(G.InstanceRequest calldata request,G.ModelPublication calldata source,F.PlanTarget calldata target,
        bytes32 templateRoot) external view returns(address aavePool,bytes32 routingPolicy){
        G.Profile profile=source.profile;
        PoolCatalogue catalogue=PoolCatalogue(admissions.catalogue());
        bytes memory raw=catalogue.configuration(request.configurationHash);
        if(keccak256(raw)!=request.configurationHash)revert InvalidPublication();
        F.PoolConfig memory c=abi.decode(raw,(F.PoolConfig));
        if(!PoolAuthorTerms.canonical(raw,abi.encode(c))||c.instanceId!=request.instanceId||c.modelId!=request.modelId
            ||c.calibrationDigest!=request.evidenceDigest||c.operationalEvidenceDigest==0||!G.validPoolCommission(c.commissionBps)
            ||c.token0==address(0)||c.token0>=c.token1||c.feed0==address(0)||c.feed1==address(0)||c.dexPool==address(0)
            ||request.dexFeePips!=c.fee||c.fee==0||c.fee>(profile==G.Profile.EXPOSED?3000:1000)
            ||(profile==G.Profile.DN)!=(c.aavePool!=address(0)))revert InvalidPublication();
        PoolExternalAddressReview review=catalogue.externalAddressReview();
        _assertAsset(review,request.chainId,c.token0,c.feed0,c.maxAge0,c.decimals0);
        _assertAsset(review,request.chainId,c.token1,c.feed1,c.maxAge1,c.decimals1);
        (,address treasury,,,)=admissions.chains(request.chainId);
        InstallerPort memory port;
        if (!nativeTarget(request.chainId,target.factory,target.validator)) port=installerPorts[source.protocolId];
        (bool valid,bytes32 economics,bytes32 routing)=INativeInstallerPrediction(mirrorDeployer()).dossierTerms(port.implementation,port.codeHash,request.chainId,
            admissions.founder(),treasury,target.settlement,profile,raw);
        if(!valid||economics!=request.economicHash)revert InvalidPublication();
        bytes32 digest;
        if(port.implementation==address(0)){
            address installer=INativeInstallerPrediction(mirrorDeployer()).nativeInstallerPrediction(request.instanceId,
                target.factory,target.validator,templateRoot,profile,raw);
            digest=F.predictedInstallationHash(request.chainId,target.factory,request.instanceId,request.configurationHash,installer,profile);
        }else{
            (address installer,F.Suite memory suite)=IRemoteFamilyInstallerPort(port.implementation).predictInstallation(
                request.instanceId,target.factory,target.validator,templateRoot,profile,raw);
            if(!F.validPortSuite(installer,suite,profile))revert InvalidPublication();
            digest=keccak256(abi.encode(request.chainId,target.factory,request.instanceId,request.configurationHash,suite));
        }
        if(digest!=request.installationHash)revert InvalidPublication();
        return (c.aavePool,routing);
    }

    /// @notice Record the received family without installing a receiver, authorizing a pool or deploying a mirror.
    function proveNativePlanFamily(bytes32 certificate,G.ModelPublication calldata p,F.ChainBindings calldata b)external{
        ICompanyFamilyNetwork m=ICompanyFamilyNetwork(address(admissions.networkAdmissions()));
        (bytes32 resource,bytes32 routingBinding)=m.assertNativePlanFamily(certificate,p,b);
        _recordPlanFamily(m,certificate,p,b.settlementUsdc,resource,routingBinding);
    }
    function proveCompanyPlanFamily(bytes32 certificate,G.ModelPublication calldata p,F.ChainBindings calldata b,
        FinalizedStateProofVerifier.State calldata source,bytes[]calldata proof)external{
        ICompanyFamilyNetwork m=ICompanyFamilyNetwork(address(admissions.networkAdmissions()));
        _assertCompanyFamily(m,certificate,p,b,source,proof);
        _recordPlanFamily(m,certificate,p,b.settlementUsdc,0,0);
    }
    function _recordPlanFamily(ICompanyFamilyNetwork m,bytes32 certificate,G.ModelPublication calldata p,address settlement,bytes32 resource,bytes32 routingBinding)private{
        // Consume only proofs under a non-revocable source policy. All component,
        // handoff and company proofs for that network share this finality policy.
        if(!m.finalityStore().receiptRootsIrrevocable(p.chainId))revert InvalidPublication();
        bytes32 key=keccak256(abi.encode(m.networkIdentity(certificate),p.modelId,p.chainId,p.protocolId,p.profile,p.templateRoot,p.economicHash,
            F.PlanTarget(p.factory,p.validator,settlement)));
        if (resource!=0) nativeTargets[keccak256(abi.encode(p.chainId,p.factory,p.validator))]=true;
        PlanFamily memory old=planFamilies[key];
        if(old.proved && old.validatorCodeHash!=p.validatorCodeHash)revert InvalidPublication();
        if(old.resource!=0){
            if(resource!=0 && (resource!=old.resource || routingBinding!=old.routingBinding))revert InvalidPublication();
            return;
        }
        planFamilies[key]=PlanFamily(true,resource,p.validatorCodeHash,routingBinding);
        emit PlanFamilyProved(p.modelId,certificate,resource);
    }
    function assertPlanFamily(bytes32 receiverCandidate,G.InstanceRequest calldata request,G.ModelPublication calldata source,
        F.PlanTarget calldata target,bytes32 templateRoot,bytes32 proposedResource,bytes32 requiredRouting,bool beforeFinality)external view{
        A.Candidate memory candidate=admissions.candidate(receiverCandidate);
        if(candidate.action!=G.Action.AdmitChainReceiver||candidate.data.length!=32)revert InvalidPublication();
        bytes32 certificate=abi.decode(candidate.data,(bytes32));
        bytes32 original=ICompanyFamilyNetwork(address(admissions.networkAdmissions())).networkIdentity(certificate);
        bytes32 key=keccak256(abi.encode(original,request.modelId,request.chainId,source.protocolId,source.profile,templateRoot,request.economicHash,target));
        PlanFamily memory family=planFamilies[key];
        IConstructionReader reader=IConstructionOrigin(mirrorDeployer()).mirrorConstructor();
        if((source.templateRoot!=templateRoot||(!family.proved&&installerPorts[source.protocolId].implementation==address(0)))
            &&reader.nativeTemplates(uint8(source.profile))!=templateRoot)revert InvalidPublication();
        if(!family.proved){
            if(!beforeFinality)revert InvalidPublication();
            policyBook.assertFutureTargets(certificate,request.chainId,source.protocolId,target,source.profile,requiredRouting);
        }else if(family.resource!=0 || nativeTarget(request.chainId,target.factory,target.validator) || installerPorts[source.protocolId].implementation==address(0)){
            if((family.routingBinding!=0&&family.routingBinding!=requiredRouting)
                ||(family.resource!=0&&proposedResource!=0&&family.resource!=proposedResource)
                ||!reader.nativeDossierProved(request.chainId,target.validator,family.validatorCodeHash,request.configurationHash,source.profile))revert InvalidPublication();
        }
    }

    function _assertAsset(PoolExternalAddressReview review,uint256 chain,address token,address feed,uint32 age,uint8 decimals) private view {
        bytes32 asset=Dependencies.dependencyKey(chain,0,token,address(0),0);
        bytes32 oracle=Dependencies.dependencyKey(chain,1,token,feed,keccak256(abi.encode(age,decimals)));
        if(!review.approvedDependencies(asset)||!review.approvedDependencies(oracle)
            ||review.suspendedDependencies(asset)||review.suspendedDependencies(oracle))revert InvalidPublication();
    }

    constructor(address admissions_,bytes32 root,CanonicalFinalityStore finality,bytes32 home){
        require(admissions_.code.length!=0&&root!=0);
        admissions=A(admissions_);
        creationRoot=root;
        policyBook=new Policies(A(admissions_),finality,home);
    }
    function publishInstallerPort(bytes32 protocol,address implementation)external{
        if(msg.sender!=admissions.founder()||protocol==0||protocol==bytes32("UNISWAP_V3")
            ||implementation.code.length==0||installerPorts[protocol].implementation!=address(0)
            ||IRemoteFamilyInstallerPort(implementation).protocolId()!=protocol)revert InvalidFamily();
        installerPorts[protocol]=InstallerPort(implementation,implementation.codehash);
    }
    function assertFamily(address module,bytes32 certificate,G.ModelPublication calldata p,F.ChainBindings calldata b,
        FinalizedStateProofVerifier.State calldata source,bytes[]calldata proof)external view returns(address governance,address coordinator){
        if(module!=address(admissions.networkAdmissions())||!admissions.installationSealed())revert InvalidFamily();
        ICompanyFamilyNetwork m=ICompanyFamilyNetwork(module);
        if(m.installedNetwork(p.chainId)!=m.networkIdentity(certificate))revert InvalidFamily();
        return _assertCompanyFamily(m,certificate,p,b,source,proof);
    }
    function _assertCompanyFamily(ICompanyFamilyNetwork m,bytes32 certificate,G.ModelPublication calldata p,F.ChainBindings calldata b,
        FinalizedStateProofVerifier.State calldata source,bytes[]calldata proof)private view returns(address governance,address coordinator){
        // Both callers bind m to admissions.networkAdmissions(), the same module
        // used by mirrorDeployer(). Verify the independent reverse link.
        if(m.admissions()!=address(admissions))revert InvalidFamily();
        ICompanyFamilyNetwork.Network memory n=m.network(certificate);
        if(n.coordinator==address(0)||p.chainId==block.chainid||p.chainId!=n.config.chainId
            ||p.modelId==0||p.protocolId==0||p.templateRoot==0||p.configurationDomain==0||p.economicHash==0
            ||p.factory==address(0)||p.validator==address(0)||p.factoryCodeHash==0||p.validatorCodeHash==0
            ||source.chainId!=p.chainId||source.network!=n.config.network||source.account!=n.coordinator
            ||source.codeHash!=n.coordinatorCodeHash)revert InvalidFamily();
        (address safe,address treasury,bytes32 network,,)=admissions.chains(p.chainId);
        governance=PoolCatalogue(admissions.catalogue()).governance();coordinator=n.coordinator;
        InstallerPort memory port=installerPorts[p.protocolId];
        if(safe!=n.config.companySafe||treasury!=n.components.treasury||network!=n.config.network
            ||b.founder!=admissions.founder()||b.governance!=coordinator||b.registry!=n.components.registry
            ||b.voting!=n.components.voting||b.exposure!=n.components.exposure||b.treasury!=treasury
            ||b.localCompanySafe!=safe||b.settlementUsdc!=n.config.settlementUsdc||b.nativeUsdFeed!=n.components.nativeUsdFeed
            ||b.uniswapFactory==address(0)||b.swapRouter==address(0)
            ||(port.implementation==address(0)&&b.positionManager==address(0))
            ||(port.implementation!=address(0)&&port.implementation.codehash!=port.codeHash))revert InvalidFamily();
        bytes32 modelHash=keccak256(abi.encode(p));
        (uint256 value,uint64 finalizedAt)=FinalizedStateProofVerifier(m.verifier()).storageValue(source,
            keccak256(abi.encode(N.companyModelKey(modelHash),uint256(0))),proof);
        if(bytes32(value)!=keccak256(abi.encode(p,b))||finalizedAt==0||finalizedAt>block.timestamp||block.timestamp-finalizedAt>10 days)revert InvalidFamily();
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as G}from "liquidhub-governance/GovernanceTypes.sol";
import {GovernanceAdmissionRegistry as A}from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {PoolCatalogue}from "liquidhub-governance/PoolCatalogue.sol";
import {CanonicalComponentDeployer}from "liquidhub-governance/multichain/CanonicalComponentDeployer.sol";
import {CanonicalComponentProof}from "liquidhub-governance/multichain/CanonicalComponentProof.sol";
import {GovernanceMultichainFactory}from "liquidhub-governance/multichain/GovernanceMultichainFactory.sol";
import {FinalizedStateProofVerifier}from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {FinalizedCheckpointReceiver}from "liquidhub-governance/multichain/FinalizedCheckpointReceiver.sol";
import {RemoteNetworkTypes as N}from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {ReceivedCodeIdentity}from "liquidhub-governance/ReceivedCodeIdentity.sol";
import {FactoryTypes as F}from "../FactoryTypes.sol";
import {GovernanceNetworkPolicyBook as Policies}from "./GovernanceNetworkPolicyBook.sol";
import {CanonicalFinalityStore}from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {RollupStateOracle}from "liquidhub-governance/multichain/RollupStateOracle.sol";
import {CompanyRemoteFamilyPolicy}from "./CompanyRemoteFamilyPolicy.sol";
import {NativeV3Dossier} from "../NativeV3Dossier.sol";
import {IRemoteFamilyInstallerPort} from "./GovernanceRemoteFamilyMirror.sol";
import {PoolSuiteInstaller} from "../PoolSuiteInstaller.sol";
import {RemoteFamilyMirrorConstructor}from "./RemoteFamilyMirrorConstructor.sol";

interface INetworkAdmissionCompletion {
    function completeRemoteNetwork(uint256,address,address)external;
    function acceptNetworkConsensus(RollupStateOracle.Source calldata)external;
}
interface IRemoteNativePolicy {function approvedAaveProvider()external view returns(address);}
interface IActiveExposureChain {function receivers(uint256)external view returns(address);}

/// @notice Arbitrum admission of constructor-proven network packages. Root
/// authority, code families and the company Safe predate the proposed package.
/// No candidate-chosen root/validator or DB value can certify itself.
contract GovernanceNetworkAdmissions {
    A public immutable admissions;
    PoolCatalogue public immutable catalogue;
    GovernanceMultichainFactory public immutable receiverFactory;
    CanonicalComponentProof public immutable componentProof;
    ReceivedCodeIdentity public immutable codeIdentity;
    address public immutable exposureHub;
    address public immutable commandJournal;
    address public immutable membershipJournal;
    bytes32 public immutable homeNetwork;
    RemoteMirrorDeployer public immutable mirrorDeployer;
    Policies public immutable policyBook;
    struct Network{N.Config config;N.Components components;address coordinator;bytes32 coordinatorCodeHash;bytes32 exporterCodeHash;bytes32 blockHash;bool installed;}
    mapping(bytes32=>Network)private _networks;
    mapping(bytes32=>bytes32)private _provedCertificates;
    mapping(uint256=>bytes32)public installedNetwork;
    uint256[]public installedChains;
    mapping(uint256=>address)public canonicalReceiptAdapters;
    mapping(address=>bool)private _mirrors;
    error Unauthorized();error InvalidPublication();
    event NetworkPrepared(bytes32 indexed certificate,uint256 indexed chain,address coordinator,N.Config config,N.Components components);
    event RemoteModelPrepared(address indexed mirror,bytes32 indexed model,uint256 indexed chain,address remoteFactory,address remoteValidator);
    constructor(A admissions_,GovernanceMultichainFactory factory_,CanonicalComponentDeployer reference_,ReceivedCodeIdentity identity_,
        address hub,address commandJournal_,address membershipJournal_,bytes32 homeNetwork_,RemoteMirrorDeployer mirrors_){
        require(address(admissions_).code.length!=0&&factory_.admissions()==address(admissions_)
            &&address(reference_).code.length!=0&&address(identity_).code.length!=0&&hub.code.length!=0
            &&commandJournal_.code.length!=0&&membershipJournal_.code.length!=0&&homeNetwork_!=0
            &&mirrors_.admissions()==address(admissions_)&&mirrors_.bootstrap()==admissions_.bootstrap()
            &&mirrors_.companyPolicy().creationRoot()==reference_.creationRoot());
        admissions=admissions_;catalogue=PoolCatalogue(admissions_.catalogue());receiverFactory=factory_;codeIdentity=identity_;
        exposureHub=hub;commandJournal=commandJournal_;membershipJournal=membershipJournal_;homeNetwork=homeNetwork_;
        componentProof=new CanonicalComponentProof(factory_.verifier(),reference_,admissions_,identity_);mirrorDeployer=mirrors_;
        Policies book=mirrors_.companyPolicy().policyBook();
        require(address(book.admissions())==address(admissions_)&&address(book.finality())==address(factory_.finality())
            &&book.homeNetwork()==homeNetwork_&&address(book.poolConfigurationVerifier())==address(mirrors_.companyPolicy()));
        policyBook=book;
    }
    function verifier()external view returns(address){return address(receiverFactory.verifier());}
    function networkCount()external view returns(uint256){return installedChains.length;}
    function finalityStore()external view returns(address){return address(receiverFactory.finality());}
    function registerTransport(uint256 chain,address router,bytes32 homePolicy)external{
        if(msg.sender!=address(admissions))revert Unauthorized();policyBook.registerTransport(chain,router,homePolicy);
    }
    function registerTransportAdapter(uint256 chain,address adapter,bytes32 codeHash,bytes32 homePolicy)external{
        if(msg.sender!=address(admissions))revert Unauthorized();policyBook.registerTransportAdapter(chain,adapter,codeHash,homePolicy);
    }
    /// @notice Native external-custody identities received with the initial
    /// network context, not a fresh approval per pool or per DEX.
    function registerRisk(uint256 chain,address provider,address pool,bytes32 routing)external{
        if(msg.sender!=address(admissions))revert Unauthorized();policyBook.registerRisk(chain,provider,pool,routing);
    }
    function transports(uint256 chain)external view returns(address router,bytes32 homePolicy){Policies.Transport memory t=policyBook.transport(chain);return(t.router,t.homePolicy);}
    function risks(uint256 chain)external view returns(address provider,address pool,bytes32 routingPolicy,bool recorded){Policies.Risk memory r=policyBook.risk(chain);return(r.provider,r.pool,r.routingPolicy,r.recorded);}
    function resourcePolicies(uint256 chain,bytes32 key)external view returns(bool){return policyBook.resourcePolicies(chain,key);}
    function assertNetworkPolicy(bytes calldata data)external view{policyBook.assertPolicy(data);}
    function installNetworkPolicy(bytes calldata data)external{
        if(msg.sender!=address(admissions))revert Unauthorized();Policies.Policy memory p=policyBook.assertPolicy(data);
        if(receiverFactory.finality().policies(p.chain,p.network)==0)revert InvalidPublication();
        policyBook.install(data);
    }
    function _chain(uint256 chain,bytes32 networkDomain)private view{
        (address safe,,bytes32 expected,address v,)=admissions.chains(chain);
        if(safe==address(0)||networkDomain!=expected||v!=address(receiverFactory.verifier())||policyBook.transport(chain).router==address(0))revert InvalidPublication();
    }
    function _live(uint256 chain,bytes32 networkDomain,bytes32 hash)private view{
        (bytes32 root,)=receiverFactory.finality().finalizedStateRoot(chain,networkDomain,hash);if(root==0)revert InvalidPublication();
    }
    function _assertComponent(uint256 chain,bytes32 networkDomain,address account,address deployer,bytes32 role,bytes memory args)private view{
        CanonicalComponentProof.ProvenComponent memory p=componentProof.component(chain,account);
        if(p.role!=role||p.deployer!=deployer||keccak256(p.arguments)!=keccak256(args))revert InvalidPublication();_live(chain,networkDomain,p.blockHash);
    }
    function prepareNetwork(N.Config calldata c,N.Components calldata n,address coordinator,
        FinalizedStateProofVerifier.State calldata source,bytes[]calldata proof,FinalizedStateProofVerifier.State calldata exporter)external returns(bytes32 id){
        _chain(c.chainId,c.network);
        (address safe,,,,)=admissions.chains(c.chainId);Policies.Transport memory t=policyBook.transport(c.chainId);
        if(t.adapterCodeHash!=0){
            CanonicalComponentProof.Code memory transport=componentProof.code(c.chainId,t.router,2);
            if(transport.role!=1||transport.codeHash!=t.adapterCodeHash)revert InvalidPublication();
            _live(c.chainId,c.network,transport.blockHash);
        }
        CanonicalComponentProof.Code memory safeProof=componentProof.code(c.chainId,safe,3);
        if(safeProof.role!=4)revert InvalidPublication();_live(c.chainId,c.network,safeProof.blockHash);
        componentProof.assertNetworkContext(c,n);
        if(source.chainId!=c.chainId||source.network!=c.network||source.account!=coordinator
            ||exporter.chainId!=c.chainId||exporter.network!=c.network||exporter.account!=n.checkpointJournal||exporter.blockHash!=source.blockHash)revert InvalidPublication();
        _assertComponent(c.chainId,c.network,coordinator,c.componentDeployer,bytes32("REMOTE_COORDINATOR"),abi.encode(c));
        _assertComponent(c.chainId,c.network,c.commandVerifier,c.componentDeployer,bytes32("STATE_VERIFIER"),abi.encode(c.finalityStore));
        _assertComponent(c.chainId,c.network,n.checkpointJournal,c.componentDeployer,bytes32("CHECKPOINT_JOURNAL"),abi.encode(n.exposure,address(0),c.network));
        CanonicalComponentProof.ProvenComponent memory nativeFeed=componentProof.component(c.chainId,n.nativeUsdFeed);
        if(nativeFeed.role!=bytes32("NATIVE_USD_FEED")||nativeFeed.deployer!=c.componentDeployer)revert InvalidPublication();
        policyBook.assertTreasuryOracles(c.chainId,c.wrappedNative,c.settlementUsdc,n.settlementUsdFeed,
            c.nativeOraclePolicyHash,nativeFeed.arguments);
        _live(c.chainId,c.network,nativeFeed.blockHash);
        // The actual coordinator's received constructor/initializer checks all
        // remaining components and one-time local finality policy before this
        // slot-zero package commitment exists.
        bytes32 key=N.networkKey(c.chainId,c.network,coordinator);
        (uint256 value,)=receiverFactory.verifier().storageValue(source,keccak256(abi.encode(key,uint256(0))),proof);
        receiverFactory.verifier().account(exporter);
        if(bytes32(value)!=keccak256(abi.encode(c,n)))revert InvalidPublication();
        id=keccak256(abi.encode(c,n,coordinator,source.codeHash,exporter.codeHash));
        bytes32 intent=keccak256(abi.encode(N.FUTURE_NETWORK_DOMAIN,c,n,coordinator));
        if(_provedCertificates[intent]!=0&&_provedCertificates[intent]!=id)revert InvalidPublication();
        _provedCertificates[intent]=id;
        if(_networks[id].coordinator!=address(0)){_networks[id].blockHash=source.blockHash;return id;}
        _networks[id]=Network(c,n,coordinator,source.codeHash,exporter.codeHash,source.blockHash,false);
        emit NetworkPrepared(id,c.chainId,coordinator,c,n);
    }
    function networkIdentity(bytes32 id)public view returns(bytes32){bytes32 proved=_provedCertificates[id];return proved==0?id:proved;}
    function network(bytes32 id)external view returns(Network memory){return _networks[networkIdentity(id)];}
    function candidateChain(bytes calldata data) external view returns (uint256) {
        if (data.length != 32) revert InvalidPublication();
        Network storage n = _networks[networkIdentity(abi.decode(data, (bytes32)))];
        if (n.coordinator == address(0)) revert InvalidPublication();
        return n.config.chainId;
    }
    function assertNetworkCandidate(bytes calldata data)public view{
        if(data.length!=32)revert InvalidPublication();Network storage n=_networks[networkIdentity(abi.decode(data,(bytes32)))];
        if(n.coordinator==address(0)||n.installed||installedNetwork[n.config.chainId]!=0)revert InvalidPublication();
        _chain(n.config.chainId,n.config.network);_live(n.config.chainId,n.config.network,n.blockHash);
        // The canonical receipt adapter commits one-way Gateway and Registry
        // state. A revocable source root must not activate that adapter.
        if(!receiverFactory.finality().irrevocableReceiptRoot(n.config.chainId,n.config.network,n.blockHash))
            revert InvalidPublication();
    }
    function installNetwork(bytes calldata data)external{
        if(msg.sender!=address(admissions))revert Unauthorized();assertNetworkCandidate(data);
        bytes32 id=networkIdentity(abi.decode(data,(bytes32)));Network storage n=_networks[id];n.installed=true;installedNetwork[n.config.chainId]=id;installedChains.push(n.config.chainId);
        FinalizedCheckpointReceiver receiver=receiverFactory.createCheckpointReceiver(n.config.chainId,n.config.network,n.components.checkpointJournal,n.exporterCodeHash,10 days);
        address adapter=address(receiverFactory.createProofReceiver(catalogue.chainGateway(),n.config.chainId,n.config.network,n.coordinator,n.coordinatorCodeHash));
        canonicalReceiptAdapters[n.config.chainId]=adapter;
        INetworkAdmissionCompletion(address(admissions)).completeRemoteNetwork(n.config.chainId,adapter,address(receiver));
    }
    function prepareModel(bytes32 certificate,G.ModelPublication calldata remote,F.ChainBindings calldata bindings,
        address program,bytes32 programHash)external returns(address mirror){
        certificate=networkIdentity(certificate);Network storage n=_networks[certificate];
        (bytes32 resource,)=assertNativePlanFamily(certificate,remote,bindings);
        if(!n.installed||program!=address(0)||programHash!=0||!policyBook.resourcePolicies(remote.chainId,resource))
            revert InvalidPublication();
        mirror=mirrorDeployer.create(catalogue.governance(),admissions.founder(),address(catalogue),n.coordinator,certificate,remote,bindings,program,programHash);
        _mirrors[mirror]=true;admissions.recordRemoteMirror(mirror);
        emit RemoteModelPrepared(mirror,remote.modelId,remote.chainId,remote.factory,remote.validator);
    }
    /// @notice Proven destination code and its required resources, before receiver or resource admission.
    function assertNativePlanFamily(bytes32 certificate,G.ModelPublication calldata remote,F.ChainBindings calldata bindings)
        public view returns(bytes32 resource,bytes32 routingBinding){
        Network storage n=_networks[networkIdentity(certificate)];if(n.coordinator==address(0)||remote.chainId!=n.config.chainId||remote.modelId==0||remote.factory==address(0)
            ||remote.factoryCodeHash==0||remote.validatorCodeHash==0||remote.protocolId==0
            ||remote.templateRoot==0||remote.configurationDomain==0||remote.economicHash==0)revert InvalidPublication();
        mirrorDeployer.assertNativeTemplate(remote.profile,remote.templateRoot);
        _live(n.config.chainId,n.config.network,n.blockHash);
        _assertComponent(remote.chainId,n.config.network,remote.factory,n.config.componentDeployer,bytes32("V3_FACTORY"),abi.encode(n.coordinator,n.config.founder,n.coordinator));
        _runtime(remote.chainId,n.config.network,remote.factory,remote.factoryCodeHash);
        _runtime(remote.chainId,n.config.network,remote.validator,remote.validatorCodeHash);
        (bytes32 fp,,bytes32 fb)=componentProof.suiteHandoffs(remote.chainId,remote.factory);(bytes32 vp,address vd,bytes32 vb)=componentProof.suiteHandoffs(remote.chainId,remote.validator);
        if(fp!=remote.protocolId||vp!=remote.protocolId||vd!=n.coordinator)revert InvalidPublication();
        _live(remote.chainId,n.config.network,fb);_live(remote.chainId,n.config.network,vb);
        CanonicalComponentProof.ProvenComponent memory v=componentProof.component(remote.chainId,remote.validator);
        if(v.role!=bytes32("V3_VALIDATOR")||v.deployer!=n.config.componentDeployer)revert InvalidPublication();_live(remote.chainId,n.config.network,v.blockHash);
        F.ChainBindings calldata b=bindings;
        if(b.founder!=n.config.founder||b.governance!=n.coordinator||b.registry!=n.components.registry
            ||b.voting!=n.components.voting||b.exposure!=n.components.exposure||b.treasury!=n.components.treasury||b.localCompanySafe!=n.config.companySafe
            ||b.settlementUsdc!=n.config.settlementUsdc||b.nativeUsdFeed!=n.components.nativeUsdFeed)revert InvalidPublication();
        bytes memory arguments=v.arguments;address risk;assembly("memory-safe"){risk:=mload(add(arguments,512))}
        CanonicalComponentProof.Code memory riskRuntime=componentProof.code(remote.chainId,risk,2);_runtime(remote.chainId,n.config.network,risk,riskRuntime.codeHash);
        (address receivedRisk,address provider,address pool,bytes32 routing,bytes32 stableRoot,bytes32 feedRoot,address sequencer)=componentProof.assertValidatorModel(arguments,keccak256(abi.encode(b)),remote.chainId,remote.configurationDomain,riskRuntime.codeHash);
        (address approvedSequencer,bool sequencerRecorded)=policyBook.sequencerPolicies(remote.chainId);
        if(receivedRisk!=risk||!sequencerRecorded||sequencer!=approvedSequencer
            ||!policyBook.trustedUsdFeedsRoots(remote.chainId,feedRoot))revert InvalidPublication();
        if(remote.profile==G.Profile.STABLE&&
            (stableRoot==bytes32(0)||stableRoot!=policyBook.trustedStablePairsRoots(remote.chainId)))
            revert InvalidPublication();
        _assertComponent(remote.chainId,n.config.network,risk,n.config.componentDeployer,bytes32("MARKET_RISK"),abi.encode(b.registry));
        if(remote.profile!=G.Profile.DN){
            if(provider!=address(0)||pool!=address(0))revert InvalidPublication();
        }else if(provider==address(0)||pool==address(0)
            ||!policyBook.trustedAavePairs(remote.chainId,keccak256(abi.encode(provider,pool))))revert InvalidPublication();
        _code(remote.chainId,n.config.network,b.uniswapFactory,1);_code(remote.chainId,n.config.network,b.positionManager,2);_code(remote.chainId,n.config.network,b.swapRouter,3);
        return (keccak256(abi.encode(provider,pool,routing)),keccak256(abi.encode(pool,routing)));
    }
    function _code(uint256 chain,bytes32 networkDomain,address account,uint8 role)private view{
        CanonicalComponentProof.Code memory c=componentProof.code(chain,account,1);if(c.role!=role)revert InvalidPublication();_live(chain,networkDomain,c.blockHash);
    }
    function _runtime(uint256 chain,bytes32 networkDomain,address account,bytes32 expected)private view{
        CanonicalComponentProof.Code memory c=componentProof.code(chain,account,2);if(expected==0||c.codeHash!=expected)revert InvalidPublication();_live(chain,networkDomain,c.blockHash);
    }
    function mirrors(address mirror)external view returns(bool){return _mirrors[mirror]||mirrorDeployer.companyMirrors(mirror);}

}
contract RemoteMirrorDeployer {
    error InvalidPublication();
    function assertNativeTemplate(G.Profile profile,bytes32 root)external view {
        if(mirrorConstructor.nativeTemplates(uint8(profile))!=root)revert InvalidPublication();
    }
    function dossierTerms(address port,bytes32 portCodeHash,uint256 chain,address founder,address treasury,
        address settlement,G.Profile profile,bytes memory raw)public view returns(bool valid,bytes32 economics,bytes32 routing){
        if(port!=address(0)){
            if(port.code.length==0||port.codehash!=portCodeHash)revert InvalidPublication();
            return IRemoteFamilyInstallerPort(port).dossierTerms(chain,founder,treasury,settlement,profile,raw);
        }
        F.PoolConfig memory c=abi.decode(raw,(F.PoolConfig));
        economics=F.economicHash(chain,founder,treasury,c);
        if(!NativeV3Dossier.operatorValid(raw,c))return(false,economics,0);
        (valid,routing)=companyPolicy.policyBook().nativePoolRoutes(raw,chain,settlement,profile);
        if(valid)valid=NativeV3Dossier.strategyTerms(c,profile,settlement);
    }


    /// @notice All native-layout mirrors reuse the received installer's construction code here.
    function nativeInstallerPrediction(bytes32 id,address factory,address validator,bytes32 root,G.Profile profile,bytes calldata configuration) external pure returns(address){
        bytes32 hash=keccak256(bytes.concat(type(PoolSuiteInstaller).creationCode,abi.encode(validator,root,profile,configuration)));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff),factory,id,hash)))));
    }

    address public immutable bootstrap;
    address public immutable admissions;
    address public immutable portableComponentDeployer;
    address public owner;
    mapping(bytes32=>address)public mirrors;
    mapping(address=>bool)public companyMirrors;
    CompanyRemoteFamilyPolicy public immutable companyPolicy;
    RemoteFamilyMirrorConstructor public immutable mirrorConstructor;
    event CompanyRemoteModelPrepared(address indexed mirror,bytes32 indexed model,uint256 indexed chain,bytes32 sourceBlock);
    constructor(address bootstrap_,address admissions_,CompanyRemoteFamilyPolicy policy){
        require(bootstrap_!=address(0)&&admissions_.code.length!=0);bootstrap=bootstrap_;admissions=admissions_;
        require(address(policy).code.length!=0&&address(policy.admissions())==admissions_);
        companyPolicy=policy;
        bytes32 initHash=keccak256(bytes.concat(type(CanonicalComponentDeployer).creationCode,abi.encode(policy.creationRoot())));
        portableComponentDeployer=address(uint160(uint256(keccak256(abi.encodePacked(hex"ff",address(0x4e59b44847b379578588920cA78FbF26c0B4956C),
            keccak256("LIQUIDHUB_COMPONENT_DEPLOYER_V1"),initHash)))));
        mirrorConstructor=new RemoteFamilyMirrorConstructor();
    }
    function configureOwner(address parent)external{
        if(msg.sender!=bootstrap||owner!=address(0)||parent.code.length==0||address(GovernanceNetworkAdmissions(parent).admissions())!=admissions)revert();owner=parent;
    }
    function create(address gov,address founder,address catalogue,address coordinator,bytes32 certificate,G.ModelPublication calldata model,
        F.ChainBindings calldata bindings,address program,bytes32 hash)external returns(address){
        require(msg.sender==owner||msg.sender==address(this));
        GovernanceNetworkAdmissions(owner).policyBook().assertPlannedModel(model,bindings.settlementUsdc);
        address implementation;bytes32 codeHash;
        if (msg.sender==address(this) && !companyPolicy.nativeTarget(model.chainId,model.factory,model.validator))
            (implementation,codeHash)=companyPolicy.installerPorts(model.protocolId);
        bytes32 key=keccak256(abi.encode(gov,founder,catalogue,coordinator,certificate,model,bindings,program,hash,implementation,codeHash));
        address old=mirrors[key];if(old!=address(0))return old;
        address made=mirrorConstructor.create(gov,founder,catalogue,coordinator,certificate,model,bindings,program,hash,
            implementation,codeHash);mirrors[key]=made;return made;
    }
    /// @notice Add a future internally approved family without replacing the
    /// Governor, network package, original code root or any existing model.
    function createCompany(bytes32 certificate,G.ModelPublication calldata model,F.ChainBindings calldata bindings,
        FinalizedStateProofVerifier.State calldata source,bytes[]calldata proof)external returns(address mirror){
        require(msg.sender==A(admissions).founder());
        certificate=GovernanceNetworkAdmissions(owner).networkIdentity(certificate);
        (address gov,address coordinator)=companyPolicy.assertFamily(owner,certificate,model,bindings,source,proof);
        mirror=this.create(gov,msg.sender,A(admissions).catalogue(),coordinator,certificate,model,bindings,address(0),bytes32(0));
        companyMirrors[mirror]=true;
        emit CompanyRemoteModelPrepared(mirror,model.modelId,model.chainId,source.blockHash);
    }
}

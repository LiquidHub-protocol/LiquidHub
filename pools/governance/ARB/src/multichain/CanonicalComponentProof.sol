// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {FinalizedStateProofVerifier}from "../FinalizedStateProofVerifier.sol";
import {CanonicalComponentDeployer}from "./CanonicalComponentDeployer.sol";
import {GovernanceAdmissionRegistry}from "../GovernanceAdmissionRegistry.sol";
import {ReceivedCodeIdentity}from "../ReceivedCodeIdentity.sol";
import {RemoteNetworkTypes as N}from "./RemoteNetworkTypes.sol";
import {CanonicalFinalityStore}from "./CanonicalFinalityStore.sol";
import {MerkleProof}from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";
/// @notice Verifies creation provenance, not just a component's own getters.
/// A local reference deployer pins the same immutable constructor-code root;
/// this makes its runtime hash independently known on every received chain.
interface IComponentProofContext {
    function transports(uint256)external view returns(address,bytes32);
    function commandJournal()external view returns(address);
    function membershipJournal()external view returns(address);
    function homeNetwork()external view returns(bytes32);
    function mirrorDeployer()external view returns(IProspectiveDeployer);
    function policyBook()external view returns(IProspectivePolicies);
}
interface IProspectiveDeployer {function portableComponentDeployer()external view returns(address);}
interface IProspectivePolicies {
    function nativeOraclePolicyHash(uint256 chain)external view returns(bytes32);
    function trustedUsdFeedsRoots(uint256 chain,bytes32 root)external view returns(bool);
    function trustedStablePairsRoots(uint256 chain)external view returns(bytes32);
    function trustedAavePairs(uint256 chain,bytes32 pair)external view returns(bool);
    function sequencerPolicies(uint256 chain)external view returns(address,bool);
}
interface ISourceCatalogue {
    function governance()external view returns(address);
    function chainGateway()external view returns(address);
    function configuration(bytes32 id)external view returns(bytes memory);
}
contract CanonicalComponentProof {
    address public immutable parent=msg.sender;
    GovernanceAdmissionRegistry public immutable admissions;
    ReceivedCodeIdentity public immutable codeIdentity;
    struct ProvenComponent{bytes32 role;bytes32 prefixHash;bytes arguments;bytes32 blockHash;address deployer;}
    struct Code{uint8 role;bytes32 codeHash;bytes32 blockHash;}
    struct Handoff{bytes32 protocol;address dependencyRegistry;bytes32 blockHash;}
    mapping(uint256=>mapping(address=>ProvenComponent))private _proven;
    mapping(uint256=>mapping(address=>Code))public receivedCode;
    mapping(uint256=>mapping(address=>Code))public receivedRuntime;
    mapping(uint256=>mapping(address=>Code))public receivedSafe;
    mapping(uint256=>mapping(address=>Handoff))public suiteHandoffs;
    event ComponentProved(uint256 indexed chain,address indexed component,bytes32 role,bytes32 finalizedBlock);

    FinalizedStateProofVerifier public immutable verifier;
    bytes32 public immutable deployerCodeHash;
    bytes32 public immutable creationRoot;
    mapping(address=>bytes32)public futureComponents;
    struct FutureResources{bytes32 feeds;bytes32 stables;address sequencer;address provider;address pool;}
    mapping(address=>FutureResources)private _futureValidatorResources;
    mapping(address=>mapping(bytes32=>bool))private _futurePoolRoutes;
    struct Component{bytes32 role;address component;bytes32 prefixHash;bytes arguments;}
    error InvalidComponent();
    error InvalidPublication();
    constructor(FinalizedStateProofVerifier verifier_,CanonicalComponentDeployer reference_,GovernanceAdmissionRegistry admissions_,ReceivedCodeIdentity identity_){
        require(address(verifier_).code.length!=0&&address(reference_).code.length!=0);
        admissions=admissions_;codeIdentity=identity_;verifier=verifier_;deployerCodeHash=address(reference_).codehash;creationRoot=reference_.creationRoot();
    }
    /// @notice Source authorities and the remote transport/oracle policy are known on Arbitrum before the first remote root.
    function assertNetworkContext(N.Config calldata c,N.Components calldata n) external view {
        IComponentProofContext module=IComponentProofContext(parent);
        (address safe,address treasury,bytes32 network,,)=admissions.chains(c.chainId);
        ISourceCatalogue catalogue=ISourceCatalogue(admissions.catalogue());
        (address router,bytes32 homePolicy)=module.transports(c.chainId);
        address commands=module.commandJournal();address membership=module.membershipJournal();
        if(c.chainId==block.chainid||safe==address(0)||network==0||c.network!=network||c.sourceChainId!=block.chainid
            ||c.sourceNetwork!=module.homeNetwork()||c.sourceGovernance!=catalogue.governance()||c.sourceCatalogue!=address(catalogue)
            ||c.sourceGateway!=catalogue.chainGateway()||c.sourceCommandJournal!=commands||c.sourceCommandJournalCodeHash!=commands.codehash
            ||c.sourceMembershipJournal!=membership||c.sourceMembershipJournalCodeHash!=membership.codehash||c.founder!=admissions.founder()
            ||c.companySafe!=safe||n.treasury!=treasury||c.creationRoot!=creationRoot
            ||c.ethereumStateOracle!=CanonicalFinalityStore(address(verifier.roots())).ethereumOracle()
            ||router==address(0)||c.ccipRouter!=router||homePolicy==0||c.homeConsensusPolicyHash!=homePolicy
            ||c.nativeOraclePolicyHash==0||c.nativeOraclePolicyHash!=module.policyBook().nativeOraclePolicyHash(c.chainId)
            ||c.settlementUsdFeed==address(0)||c.settlementUsdFeed!=n.settlementUsdFeed
            ||c.wrappedNative==address(0)||c.settlementUsdc==address(0)||c.nativeConversionFee==0||c.nativeConversionFee>3000
            ||(c.wrappedNative!=c.settlementUsdc)!=(c.nativeConversionMaxInput!=0))revert InvalidPublication();
    }
    /// @notice Only public construction material already present in the immutable genesis can create a prospective identity.
    function proveFutureComponent(bytes32 role,bytes calldata prefix,bytes calldata arguments,bytes32 salt,
        address coordinator,bytes32 protocol,bytes32[] calldata proof)external returns(address target){
        if(prefix.length==0||prefix.length+arguments.length>49152||proof.length>7
            ||!MerkleProof.verifyCalldata(proof,creationRoot,keccak256(abi.encode(role,keccak256(prefix)))))revert InvalidPublication();
        bytes32 argsHash=keccak256(arguments);
        bool generic=role==bytes32("REMOTE_COORDINATOR")||role==bytes32("CHECKPOINT_JOURNAL")||role==bytes32("STATE_VERIFIER");
        if(generic){
            if(coordinator!=address(0)||protocol!=0)revert InvalidPublication();
        }else{
            if(coordinator==address(0)||protocol==0)revert InvalidPublication();
            salt=keccak256(abi.encode(role,coordinator,protocol,coordinator,salt));
        }
        address origin=IComponentProofContext(parent).mirrorDeployer().portableComponentDeployer();
        target=address(uint160(uint256(keccak256(abi.encodePacked(hex"ff",origin,keccak256(abi.encode(role,argsHash,salt)),keccak256(bytes.concat(prefix,arguments)))))));
        if(futureComponents[target]!=0)return target;
        if(generic)futureComponents[target]=keccak256(abi.encode(role,argsHash));
        else if(role==bytes32("V3_FACTORY")){
            if(argsHash!=keccak256(abi.encode(coordinator,admissions.founder(),coordinator)))revert InvalidPublication();
            futureComponents[target]=keccak256(abi.encode(role,coordinator,protocol));
        }else if(role==bytes32("V3_VALIDATOR")){
            (address[12] memory b,bytes32 feeds,bytes32 stables,address sequencer,address risk,address provider,address pool,bytes32[] memory venues)=
                abi.decode(arguments,(address[12],bytes32,bytes32,address,address,address,address,bytes32[]));
            for(uint256 i;i<b.length;++i)if(b[i]==address(0))revert InvalidPublication();
            if(b[1]!=coordinator||risk==address(0)||feeds==0
                ||(pool==address(0))!=(provider==address(0))||argsHash!=keccak256(abi.encode(b,feeds,stables,sequencer,risk,provider,pool,venues)))revert InvalidPublication();
            futureComponents[target]=keccak256(abi.encode(role,coordinator,protocol,b[0],b[11],b[5],b[9],b[2],b[3],b[4],b[10]));
            _futureValidatorResources[target]=FutureResources(feeds,stables,sequencer,provider,pool);
            bytes32[] memory choice=new bytes32[](0);
            _futurePoolRoutes[target][keccak256(abi.encode(pool,keccak256(abi.encode(choice))))]=true;
            choice=new bytes32[](1);
            for(uint256 i;i<venues.length;++i){
                choice[0]=venues[i];
                bytes32 route=keccak256(abi.encode(pool,keccak256(abi.encode(choice))));
                if(venues[i]==0||_futurePoolRoutes[target][route])revert InvalidPublication();
                _futurePoolRoutes[target][route]=true;
            }
        }else revert InvalidPublication();
    }
    /// @dev Routing matches the dossier's own set of venues and can use a subset of an already received validator's venues.
    function assertFutureResources(uint256 chain,address validator,uint8 profile,bytes32 requirement) external view {
        FutureResources memory r=_futureValidatorResources[validator];
        IProspectivePolicies policies=IComponentProofContext(parent).policyBook();
        (address registered,bool received)=policies.sequencerPolicies(chain);
        if(!received||registered!=r.sequencer||!policies.trustedUsdFeedsRoots(chain,r.feeds)
            ||(profile==2&&(r.stables==0||r.stables!=policies.trustedStablePairsRoots(chain)))||(profile==1)!=(r.pool!=address(0))
            ||(r.provider!=address(0)&&!policies.trustedAavePairs(chain,keccak256(abi.encode(r.provider,r.pool))))
            ||!_futurePoolRoutes[validator][requirement])revert InvalidPublication();
    }
    function assertFutureNetwork(bytes32 certificate,uint256 chain,bytes32 protocol,address factory,address validator,address settlement,
        bool native)external view returns(address coordinator){
        bytes memory raw=ISourceCatalogue(admissions.catalogue()).configuration(certificate);
        if(raw.length==0||keccak256(raw)!=certificate)revert InvalidPublication();
        bytes32 domain;N.Config memory c;N.Components memory n;
        (domain,c,n,coordinator)=abi.decode(raw,(bytes32,N.Config,N.Components,address));
        this.assertNetworkContext(c,n);
        if(domain!=N.FUTURE_NETWORK_DOMAIN||keccak256(abi.encode(domain,c,n,coordinator))!=certificate
            ||c.chainId!=chain||c.settlementUsdc!=settlement||c.componentDeployer!=IComponentProofContext(parent).mirrorDeployer().portableComponentDeployer()
            ||futureComponents[coordinator]!=keccak256(abi.encode(bytes32("REMOTE_COORDINATOR"),keccak256(abi.encode(c))))
            ||futureComponents[n.checkpointJournal]!=keccak256(abi.encode(bytes32("CHECKPOINT_JOURNAL"),keccak256(abi.encode(n.exposure,address(0),c.network))))
            ||futureComponents[c.commandVerifier]!=keccak256(abi.encode(bytes32("STATE_VERIFIER"),keccak256(abi.encode(c.finalityStore)))))revert InvalidPublication();
        if(native&&(futureComponents[factory]!=keccak256(abi.encode(bytes32("V3_FACTORY"),coordinator,protocol))
            ||futureComponents[validator]!=keccak256(abi.encode(bytes32("V3_VALIDATOR"),coordinator,protocol,c.founder,c.companySafe,n.treasury,
                settlement,n.registry,n.voting,n.exposure,n.nativeUsdFeed))))revert InvalidPublication();
    }
    function assertComponent(FinalizedStateProofVerifier.State calldata deployer,Component calldata c,bytes[]calldata proof)
        public view returns(uint64 finalizedAt){
        if(deployer.codeHash!=deployerCodeHash||c.role==0||c.component==address(0)||c.arguments.length>16384)revert InvalidComponent();
        bytes32 key=bytes32(uint256(uint160(c.component)));
        (uint256 actual,uint64 checkpointTime)=verifier.storageValue(deployer,keccak256(abi.encode(key,uint256(0))),proof);
        if(bytes32(actual)!=keccak256(abi.encode(c.role,c.component,c.prefixHash,keccak256(c.arguments))))revert InvalidComponent();
        return checkpointTime;
    }
    function assertReceivedCode(FinalizedStateProofVerifier.State calldata s,bytes calldata runtime,bytes32 rule,ReceivedCodeIdentity identity)public view returns(uint8){
        if(keccak256(runtime)!=s.codeHash)revert InvalidComponent();verifier.account(s);return identity.assertRawIdentity(runtime,rule);
    }
    function assertSafe(FinalizedStateProofVerifier.State calldata proxy,bytes calldata proxyRuntime,bytes32 proxyRule,bytes[]calldata singletonSlotProof,
        FinalizedStateProofVerifier.State calldata singleton,bytes calldata singletonRuntime,bytes32 singletonRule,ReceivedCodeIdentity identity)public view{
        if(keccak256(proxyRuntime)!=proxy.codeHash||keccak256(singletonRuntime)!=singleton.codeHash
            ||singleton.chainId!=proxy.chainId||singleton.network!=proxy.network||singleton.blockHash!=proxy.blockHash
            ||identity.assertRawIdentity(proxyRuntime,proxyRule)!=4||identity.assertRawIdentity(singletonRuntime,singletonRule)!=5)revert InvalidComponent();
        (uint256 implementation,)=verifier.storageValue(proxy,bytes32(0),singletonSlotProof);
        if(implementation!=uint160(singleton.account))revert InvalidComponent();verifier.account(singleton);
    }
    function _context(uint256 chain,bytes32 network)private view{
        (address safe,,bytes32 expected,address v,)=admissions.chains(chain);
        (address router,)=IComponentProofContext(parent).transports(chain);
        if(address(admissions.networkAdmissions())!=parent||safe==address(0)||network!=expected||v!=address(verifier)||router==address(0))revert InvalidComponent();
    }
    function component(uint256 chain,address account)external view returns(ProvenComponent memory){return _proven[chain][account];}
    function code(uint256 chain,address account,uint8 kind)external view returns(Code memory){
        if(kind==1)return receivedCode[chain][account];if(kind==2)return receivedRuntime[chain][account];if(kind==3)return receivedSafe[chain][account];revert InvalidComponent();
    }
    function proveComponent(FinalizedStateProofVerifier.State calldata state,Component calldata c,bytes[]calldata proof)external{
        _context(state.chainId,state.network);assertComponent(state,c,proof);ProvenComponent storage old=_proven[state.chainId][c.component];
        if(old.role!=0&&(old.role!=c.role||old.prefixHash!=c.prefixHash||keccak256(old.arguments)!=keccak256(c.arguments)||old.deployer!=state.account))revert InvalidComponent();
        _proven[state.chainId][c.component]=ProvenComponent(c.role,c.prefixHash,c.arguments,state.blockHash,state.account);emit ComponentProved(state.chainId,c.component,c.role,state.blockHash);
    }
    function proveCode(FinalizedStateProofVerifier.State calldata s,bytes calldata runtime,bytes32 rule)external{
        _context(s.chainId,s.network);uint8 role=assertReceivedCode(s,runtime,rule,codeIdentity);receivedCode[s.chainId][s.account]=Code(role,s.codeHash,s.blockHash);
    }
    function proveRuntime(FinalizedStateProofVerifier.State calldata s)external{
        _context(s.chainId,s.network);verifier.account(s);receivedRuntime[s.chainId][s.account]=Code(1,s.codeHash,s.blockHash);
    }
    function proveSafe(FinalizedStateProofVerifier.State calldata proxy,bytes calldata proxyRuntime,bytes32 proxyRule,bytes[]calldata singletonSlotProof,
        FinalizedStateProofVerifier.State calldata singleton,bytes calldata singletonRuntime,bytes32 singletonRule)external{
        _context(proxy.chainId,proxy.network);(address expectedSafe,,,,)=admissions.chains(proxy.chainId);if(proxy.account!=expectedSafe)revert InvalidComponent();
        assertSafe(proxy,proxyRuntime,proxyRule,singletonSlotProof,singleton,singletonRuntime,singletonRule,codeIdentity);receivedSafe[proxy.chainId][proxy.account]=Code(4,proxy.codeHash,proxy.blockHash);
    }
    function proveSuiteHandoff(FinalizedStateProofVerifier.State calldata s,address component_,address caller,bytes32 protocol,address dependencyRegistry,bytes[]calldata proof)external{
        _context(s.chainId,s.network);ProvenComponent storage p=_proven[s.chainId][component_];
        if(p.deployer!=s.account||(p.role!=bytes32("V3_FACTORY")&&p.role!=bytes32("V3_VALIDATOR"))||protocol==0)revert InvalidComponent();
        bytes32 key=keccak256(abi.encode("HANDOFF_V1",component_));(uint256 actual,)=verifier.storageValue(s,keccak256(abi.encode(key,uint256(0))),proof);
        if(bytes32(actual)!=keccak256(abi.encode(p.role,caller,protocol,dependencyRegistry)))revert InvalidComponent();suiteHandoffs[s.chainId][component_]=Handoff(protocol,dependencyRegistry,s.blockHash);
    }
    function assertValidatorModel(bytes calldata raw,bytes32 bindingsHash,uint256 chain,bytes32 domain,bytes32 riskRuntime)
        external pure returns(address risk,address provider,address pool,bytes32 routing,bytes32 stableRoot,bytes32 feedRoot,address sequencerFeed){
        (address[12]memory b,bytes32 feeds,bytes32 stables,address sequencer,address r,address p,address a,bytes32[]memory leaves)=
            abi.decode(raw,(address[12],bytes32,bytes32,address,address,address,address,bytes32[]));
        routing=keccak256(abi.encode(leaves));
        stableRoot=stables;
        feedRoot=feeds;
        if(keccak256(abi.encode(b))!=bindingsHash||riskRuntime==0
            ||keccak256(raw)!=keccak256(abi.encode(b,feeds,stables,sequencer,r,p,a,leaves))
            ||domain!=keccak256(abi.encode("LIQUIDHUB_NATIVE_V3_V3",chain,b,feeds,stables,sequencer,r,riskRuntime,p,a,routing)))revert InvalidComponent();
        return(r,p,a,routing,stableRoot,feedRoot,sequencer);
    }
}

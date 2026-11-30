// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceAdmissionRegistry as A}from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {CanonicalFinalityStore}from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {GovernanceTypes as G}from "liquidhub-governance/GovernanceTypes.sol";
import {PoolCatalogue}from "liquidhub-governance/PoolCatalogue.sol";
import {RollupStateOracle}from "liquidhub-governance/multichain/RollupStateOracle.sol";
import {FactoryTypes as F}from "../FactoryTypes.sol";
import {NativeV3Dossier}from "../NativeV3Dossier.sol";
import {IRemoteFamilyInstallerPort}from "./GovernanceRemoteFamilyMirror.sol";
import {CanonicalComponentProof}from "liquidhub-governance/multichain/CanonicalComponentProof.sol";

interface IPlanningEvidence {function componentProof()external view returns(CanonicalComponentProof);}
interface IConstructionReader {
    function futureComponents(address target)external view returns(bytes32);
    function nativeTemplates(uint256 profile)external view returns(bytes32);
    function nativeDossierProved(uint256 chain,address validator,bytes32 codeHash,bytes32 configurationHash,G.Profile profile)external view returns(bool);
}
interface IConstructionOrigin {
    function mirrorConstructor()external view returns(IConstructionReader);
    function portableComponentDeployer()external view returns(address);
}
interface IPoolConfigurationVerifier {
    function admissions() external view returns(A);
    function portableComponentDeployer()external view returns(address);
    function creationRoot()external view returns(bytes32);
    function installerPorts(bytes32 protocol)external view returns(address,bytes32);
    function mirrorDeployer() external view returns(address);
    function assertPoolConfiguration(G.InstanceRequest calldata request,G.ModelPublication calldata source,F.PlanTarget calldata target,
        bytes32 templateRoot) external view returns(address aavePool,bytes32 routingPolicy);
    function assertPlanFamily(bytes32 receiverCandidate,G.InstanceRequest calldata request,G.ModelPublication calldata source,
        F.PlanTarget calldata target,bytes32 templateRoot,bytes32 proposedResource,bytes32 requiredRouting,bool beforeFinality) external view;
}

/// @notice Typed, append-only network context. The parent admission module is
/// the sole writer; its public policy path requires a reviewed sensitive vote.
contract GovernanceNetworkPolicyBook {
    struct Transport{address router;bytes32 homePolicy;bytes32 adapterCodeHash;}
    struct Risk{address provider;address pool;bytes32 routingPolicy;bool recorded;}
    struct SequencerPolicy{address feed;bool recorded;}
    struct Policy{uint256 chain;bytes32 network;address router;bytes32 homePolicy;address provider;address pool;bytes32 routingPolicy;RollupStateOracle.Source consensus;}
    function parent()public view returns(address){return address(admissions.networkAdmissions());}
    A public immutable admissions;
    IPoolConfigurationVerifier public immutable poolConfigurationVerifier;
    CanonicalFinalityStore public immutable finality;
    bytes32 public immutable homeNetwork;
    mapping(uint256=>Transport)private _transports;
    mapping(uint256=>Risk)private _risks;
    mapping(uint256=>SequencerPolicy)public sequencerPolicies;
    mapping(uint256=>mapping(bytes32=>bool))public resourcePolicies;
    mapping(uint256=>mapping(bytes32=>bool))public trustedUsdFeedsRoots;
    mapping(uint256=>mapping(bytes32=>bool))public trustedAavePairs;
    mapping(uint256=>bytes32)public trustedStablePairsRoots;
    mapping(uint256=>bytes32) public nativeOraclePolicyHash;

    function assertTreasuryOracles(uint256 chain,address wrapped,address settlement,address settlementFeed,
        bytes32 policyHash,bytes calldata nativeWrapperArguments) external view {
        if(nativeWrapperArguments.length!=96||policyHash!=nativeOraclePolicyHash[chain]
            ||policyHash!=keccak256(bytes.concat(abi.encode(wrapped),nativeWrapperArguments)))revert InvalidPublication();
        if(wrapped!=settlement&&!trustedUsdFeedsRoots[chain][
            keccak256(abi.encode(chain,settlement,settlementFeed,uint32(2 days),bytes32("USD")))])revert InvalidPublication();
    }
    event NativeOracleRegistered(uint256 indexed chain,address indexed wrappedNative,address indexed underlying,address sequencer,uint256 grace);

    /// @notice Pins the exact remote native/USD wrapper inputs before the chain is admitted.
    function registerChainNativeOracle(uint256 chain,address wrappedNative,address underlying,uint256 grace) external {
        (address safe,,,) = _chain(chain);
        SequencerPolicy memory mode = sequencerPolicies[chain];
        if(msg.sender!=admissions.founder() || chain==block.chainid || safe==address(0) || !mode.recorded
            || wrappedNative==address(0) || underlying==address(0) || grace<3600 || grace>86400
            || nativeOraclePolicyHash[chain]!=bytes32(0)) revert InvalidPolicy();
        nativeOraclePolicyHash[chain]=keccak256(abi.encode(wrappedNative,underlying,mode.feed,grace));
        emit NativeOracleRegistered(chain,wrappedNative,underlying,mode.feed,grace);
    }
    error InvalidPolicy();
    /// @dev Objective candidate rejection shared with the admission registry.
    error InvalidPublication();
    constructor(A a,CanonicalFinalityStore store,bytes32 home){
        admissions=a;finality=store;homeNetwork=home;poolConfigurationVerifier=IPoolConfigurationVerifier(msg.sender);
    }
    modifier onlyParent(){if(msg.sender!=parent())revert InvalidPolicy();_;}
    function transport(uint256 chain)external view returns(Transport memory){return _transports[chain];}
    function risk(uint256 chain)external view returns(Risk memory){return _risks[chain];}
    function registerTransport(uint256 chain,address router,bytes32 homePolicy)external onlyParent{
        if(chain==block.chainid||router==address(0)||homePolicy==0||_transports[chain].router!=address(0)||finality.policies(block.chainid,homeNetwork)!=homePolicy)revert InvalidPolicy();
        _transports[chain]=Transport(router,homePolicy,bytes32(0));
    }
    /// @notice The adapter is on the remote chain. Its runtime hash is proved
    /// against a finalized state root before network preparation can succeed.
    function registerTransportAdapter(uint256 chain,address adapter,bytes32 codeHash,bytes32 homePolicy)external onlyParent{
        if(chain==block.chainid||adapter==address(0)||codeHash==0||codeHash==keccak256("")||homePolicy==0
            ||_transports[chain].router!=address(0)||finality.policies(block.chainid,homeNetwork)!=homePolicy)revert InvalidPolicy();
        _transports[chain]=Transport(adapter,homePolicy,codeHash);
    }
    function registerRisk(uint256 chain,address provider,address pool,bytes32 routing)external onlyParent{
        if(_risks[chain].recorded||(provider==address(0))!=(pool==address(0)))revert InvalidPolicy();
        _risks[chain]=Risk(provider,pool,routing,true);resourcePolicies[chain][keccak256(abi.encode(provider,pool,routing))]=true;
        if(provider!=address(0))trustedAavePairs[chain][keccak256(abi.encode(provider,pool))]=true;
    }
    /// @notice Founder Safe approves external oracle and custody identities;
    /// governance may only vote resources within these append-only bounds.
    function registerChainUsdFeedsRoot(uint256 chain,bytes32 root)external{
        (address safe,,,) = _chain(chain);
        if(msg.sender!=admissions.founder()||chain==block.chainid||safe==address(0)
            ||root==bytes32(0)||trustedUsdFeedsRoots[chain][root])revert InvalidPolicy();
        trustedUsdFeedsRoots[chain][root]=true;
    }
    /// @notice A zero feed is an explicit founder assertion that this chain
    /// has no sequencer uptime feed. It is never inferred from its chain ID.
    function registerChainSequencerFeed(uint256 chain,address feed)external{
        (address safe,,,) = _chain(chain);
        if(msg.sender!=admissions.founder()||chain==block.chainid||safe==address(0)
            ||sequencerPolicies[chain].recorded)revert InvalidPolicy();
        sequencerPolicies[chain]=SequencerPolicy(feed,true);
    }
    function registerChainStablePairsRoot(uint256 chain,bytes32 root)external{
        (address safe,,,) = _chain(chain);
        if(msg.sender!=admissions.founder()||chain==block.chainid||safe==address(0)
            ||root==bytes32(0)||trustedStablePairsRoots[chain]!=bytes32(0))revert InvalidPolicy();
        trustedStablePairsRoots[chain]=root;
    }
    function registerChainAavePair(uint256 chain,address provider,address pool)external{
        (address safe,,,) = _chain(chain);
        bytes32 pair=keccak256(abi.encode(provider,pool));
        if(msg.sender!=admissions.founder()||chain==block.chainid||safe==address(0)
            ||provider==address(0)||pool==address(0)||trustedAavePairs[chain][pair])revert InvalidPolicy();
        trustedAavePairs[chain][pair]=true;
    }
    /// @notice Public, content-addressed blueprint for a remote model before its receiver exists.
    /// All pool instances using that model share the same chain prerequisites.
    bytes32 public constant POOL_NETWORK_PLAN_V1 = keccak256("LIQUIDHUB_POOL_NETWORK_PLAN_V1");
    bytes32 public constant POOL_NETWORK_PLAN_V2 = keccak256("LIQUIDHUB_POOL_NETWORK_PLAN_V2");
    struct PoolNetworkPlan {
        bytes32 schema;
        bytes32 sourceModel;
        uint256 chain;
        bytes32 network;
        bytes32 economics;
        bytes32 receiverCandidate;
        bytes32 verifierCandidate;
        bytes32 policyCandidate;
        bytes32 targetTemplateRoot;
        F.PlanTarget target;
    }

    function assertPoolResource(G.Action action,bytes32 candidate,bytes calldata data,G.InstanceRequest calldata request) external view {
        PoolCatalogue catalogue=PoolCatalogue(admissions.catalogue());
        bytes memory blueprint=catalogue.configuration(request.modelId);
        if(blueprint.length!=384||keccak256(blueprint)!=request.modelId)revert InvalidPublication();
        PoolNetworkPlan memory plan=abi.decode(blueprint,(PoolNetworkPlan));
        (address safe,,bytes32 network,)=_chain(request.chainId);
        if(plan.schema!=POOL_NETWORK_PLAN_V2||safe==address(0)||plan.chain!=request.chainId||plan.network!=network||plan.economics!=request.economicHash
            ||plan.target.factory==address(0)||plan.target.validator==address(0)||plan.target.factory==plan.target.validator
            ||plan.target.settlement==address(0)||plan.receiverCandidate==0||candidate==0)revert InvalidPublication();
        (G.ModelPublication memory template,bool active,)=catalogue.model(plan.sourceModel);
        if(!active||template.modelId!=plan.sourceModel||template.chainId==request.chainId
            ||template.factory.code.length==0||template.factory.codehash!=template.factoryCodeHash
            ||template.validator.code.length==0||template.validator.codehash!=template.validatorCodeHash
            ||catalogue.protectedNow(plan.sourceModel)||catalogue.isQuarantined(plan.sourceModel))revert InvalidPublication();
        // Genesis may link the native template and its portable counterpart to different library addresses.
        if (plan.targetTemplateRoot == bytes32(0) || (plan.targetTemplateRoot != template.templateRoot &&
            !(admissions.protectedTemplates(template.templateRoot) && admissions.protectedTemplates(plan.targetTemplateRoot))))
            revert InvalidPublication();
        (address aavePool,bytes32 routing)=poolConfigurationVerifier.assertPoolConfiguration(request,template,plan.target,plan.targetTemplateRoot);
        bytes32 expected;bytes32 proposedResource;
        if(action==G.Action.AdmitChainReceiver)expected=plan.receiverCandidate;
        else if(action==G.Action.AdmitFinalityVerifier){
            (uint256 chain,bytes32 domain,,,bytes32 version)=abi.decode(data,(uint256,bytes32,address,bytes32,bytes32));
            if(chain!=plan.chain||domain!=network||version!=finality.IRREVOCABLE_CLIENT_INTERFACE_VERSION())revert InvalidPublication();
            expected=plan.verifierCandidate;
        }
        else if(action==G.Action.AdmitNetworkPolicy){
            Policy memory policy=abi.decode(data,(Policy));
            if(policy.chain!=plan.chain||policy.network!=network||policy.pool!=aavePool||policy.routingPolicy!=routing)revert InvalidPublication();
            proposedResource=keccak256(abi.encode(policy.provider,policy.pool,policy.routingPolicy));
            expected=plan.policyCandidate;
        } else revert InvalidPublication();
        if(expected!=candidate)revert InvalidPublication();
        poolConfigurationVerifier.assertPlanFamily(plan.receiverCandidate,request,template,plan.target,plan.targetTemplateRoot,proposedResource,keccak256(abi.encode(aavePool,routing)),
            action==G.Action.AdmitFinalityVerifier);
    }

    /// @notice A model identified by a network plan must actually supply that plan's existing family and economics.
    function assertPlannedModel(G.ModelPublication calldata model) external view {
        _assertPlannedModel(model,address(0));
    }
    function assertPlannedModel(G.ModelPublication calldata model,address settlement) external view {
        if(settlement==address(0))revert InvalidPublication();
        _assertPlannedModel(model,settlement);
    }
    function _assertPlannedModel(G.ModelPublication calldata model,address settlement) private view {
        PoolCatalogue catalogue=PoolCatalogue(admissions.catalogue());
        bytes memory raw=catalogue.configuration(model.modelId);
        if(raw.length<32)return;
        bytes32 schema=abi.decode(raw,(bytes32));
        PoolNetworkPlan memory plan;
        if(schema==POOL_NETWORK_PLAN_V1&&raw.length==288){
            // Historical published families keep their originally received identity.
            plan=abi.decode(bytes.concat(raw,new bytes(96)),(PoolNetworkPlan));
        }else if(schema==POOL_NETWORK_PLAN_V2&&raw.length==384){
            plan=abi.decode(raw,(PoolNetworkPlan));
            if(plan.target.factory!=model.factory||plan.target.validator!=model.validator||(settlement!=address(0)&&plan.target.settlement!=settlement))revert InvalidPublication();
        }else return;
        (G.ModelPublication memory source,,)=catalogue.model(plan.sourceModel);
        if(plan.chain!=model.chainId||source.modelId==0||source.profile!=model.profile||source.protocolId!=model.protocolId
            ||plan.targetTemplateRoot!=model.templateRoot||plan.economics!=model.economicHash)revert InvalidPublication();
    }

    function nativeRoutes(bytes calldata raw,uint256 chain,address settlement) external pure returns(bool,bytes32){
        return _nativeRoutes(abi.decode(raw,(F.PoolConfig)),chain,settlement);
    }

    /// @notice Check the proposed pool terms, including its commission, before qualifying its Treasury routes.
    function nativePoolRoutes(bytes calldata raw,uint256 chain,address settlement,G.Profile profile) external pure returns(bool,bytes32){
        F.PoolConfig memory c=abi.decode(raw,(F.PoolConfig));
        if(!NativeV3Dossier.poolTerms(c,profile))return(false,0);
        return _nativeRoutes(c,chain,settlement);
    }

    function _nativeRoutes(F.PoolConfig memory c,uint256 chain,address settlement) private pure returns(bool,bytes32){
        uint256 unit=settlement==c.token0?10**uint256(c.decimals0):settlement==c.token1?10**uint256(c.decimals1):0;
        if(!NativeV3Dossier.conversionTerms(c,settlement,unit)||!NativeV3Dossier.venueTerms(c))return(false,0);
        bytes32 leaf=F.venueLeaf(chain,c.token0,c.token1,c.liquidityRoutes);
        bytes32[] memory leaves=new bytes32[](leaf==0?0:1);
        if(leaf!=0)leaves[0]=leaf;
        return(true,keccak256(abi.encode(leaves)));
    }
    function assertFutureTargets(bytes32 certificate,uint256 chain,bytes32 protocol,F.PlanTarget calldata target,G.Profile profile,bytes32 requiredRouting)external view{
        CanonicalComponentProof proof=IPlanningEvidence(parent()).componentProof();
        (address port,bytes32 portHash)=poolConfigurationVerifier.installerPorts(protocol);
        address coordinator=proof.assertFutureNetwork(certificate,chain,protocol,target.factory,target.validator,target.settlement,port==address(0));
        if(port==address(0))proof.assertFutureResources(chain,target.validator,uint8(profile),requiredRouting);
        else if(port.codehash!=portHash||!IRemoteFamilyInstallerPort(port).futureTargetsValid(chain,coordinator,target))revert InvalidPublication();
    }

    function _chain(uint256 chain)private view returns(address safe,address treasury,bytes32 network,address verifier){
        (safe,treasury,network,verifier,)=admissions.chains(chain);
    }
    function assertPolicy(bytes calldata data)public view returns(Policy memory p){
        if(data.length!=384)revert InvalidPublication();p=abi.decode(data,(Policy));
        (address safe,,bytes32 network,,)=admissions.chains(p.chain);
        if(p.chain==block.chainid||safe==address(0)||p.network!=network||p.router==address(0)||p.homePolicy==0
            ||finality.policies(block.chainid,homeNetwork)!=p.homePolicy||(p.provider==address(0))!=(p.pool==address(0)))revert InvalidPublication();
        if(p.provider!=address(0)&&!trustedAavePairs[p.chain][keccak256(abi.encode(p.provider,p.pool))])revert InvalidPublication();
        // A sensitive vote can add resources, but the first transport is an
        // independent founder registration, not a candidate-controlled root.
        Transport storage old=_transports[p.chain];
        if(old.router==address(0)||old.router!=p.router||old.homePolicy!=p.homePolicy)revert InvalidPublication();
        bytes32 current=finality.policies(p.chain,p.network);
        // A member cannot nominate the first consensus anchor. The founder
        // pins the exact source during the chain's initial Safe registration.
        if(current==0)revert InvalidPublication();
        if(p.consensus.chain==0){
            if(p.consensus.network!=0||p.consensus.kind!=0||p.consensus.anchor!=address(0)||p.consensus.codeHash!=0)revert InvalidPublication();
        }else if(p.consensus.chain!=p.chain||p.consensus.network!=p.network||p.consensus.kind>2||p.consensus.anchor==address(0)||p.consensus.codeHash==0
            ||current!=keccak256(abi.encode(p.consensus)))revert InvalidPublication();
        if(resourcePolicies[p.chain][keccak256(abi.encode(p.provider,p.pool,p.routingPolicy))])revert InvalidPublication();
    }
    function install(bytes calldata data)external onlyParent{
        Policy memory p=abi.decode(data,(Policy));
        Transport storage old=_transports[p.chain];
        if(finality.policies(p.chain,p.network)==0||old.router==address(0)
            ||old.router!=p.router||old.homePolicy!=p.homePolicy)revert InvalidPolicy();
        if(p.provider!=address(0)&&!trustedAavePairs[p.chain][keccak256(abi.encode(p.provider,p.pool))])revert InvalidPolicy();
        resourcePolicies[p.chain][keccak256(abi.encode(p.provider,p.pool,p.routingPolicy))]=true;
    }
}

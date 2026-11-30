// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {TechnicalGovernance} from "../TechnicalGovernance.sol";
import {GovernanceTypes as G} from "../GovernanceTypes.sol";
import {GovernanceChainGateway, IReceivedChainAdapter} from "../GovernanceChainGateway.sol";
import {RemoteNetworkTypes as N} from "./RemoteNetworkTypes.sol";
import {PoolExternalAddressReview} from "../PoolExternalAddressReview.sol";

interface ICommandCatalogue {
    function authorization(bytes32 id) external view returns(G.InstanceAuthorization memory);
    function model(bytes32 id) external view returns(G.ModelPublication memory,bool,uint64);
    function configuration(bytes32 hash) external view returns(bytes memory);
    function admissionRegistry()external view returns(address);
    function externalAddressReview()external view returns(PoolExternalAddressReview);
    function receivedChainReceiver(uint256 chain)external view returns(address,bytes32);
}
interface ICommandDependencyRegistry{function admittedDependencies(bytes32)external view returns(bool);}
interface ICommandShadowFactory {
    function remoteModel(bytes32 modelId)external view returns(G.ModelPublication memory);
    function remoteProgram(bytes32 modelId)external view returns(address,bytes32);
    function dependencyDescriptor(bytes calldata configuration,G.Profile profile)external view returns(bytes memory);
}

/// @notice Public export of already adopted/locked Arbitrum decisions. Slot0
/// is the proof ABI; callers cannot supply commands, models or authorisations.
contract GovernanceCommandJournal {
    mapping(bytes32=>bytes32)public commitments;
    GovernanceChainGateway public immutable gateway;
    ICommandCatalogue public immutable catalogue;
    error InvalidCommand();
    event InstallationPublished(bytes32 indexed digest,bytes32 commitment,bytes data);
    event InstallationDependencyReview(bytes32 indexed digest,bytes32 indexed reviewHash,bytes review);
    event RetirementPublished(bytes32 indexed digest,bytes32 commitment,bytes data);
    event RecoveryPublished(uint8 indexed kind,bytes32 indexed subject,address indexed receiver,bytes32 stateHash,bytes32 pendingRetirement);
    constructor(GovernanceChainGateway gateway_,ICommandCatalogue catalogue_){
        require(block.chainid==42161&&address(gateway_).code.length!=0&&address(catalogue_).code.length!=0
            &&address(gateway_.catalogue())==address(catalogue_));gateway=gateway_;catalogue=catalogue_;
    }
    mapping(bytes32 pool => G.CapacityState) public remoteCapacity;
    mapping(bytes32 receipt => uint64) public capacityConfirmedAt;
    event CapacityProofRecorded(bytes32 indexed pool, bytes32 indexed receipt, uint64 revision);

    /// The destination commits an observation or the post-state of a successful effective change.
    /// Accept delayed receipts separately from the latest state, without rolling that state back.
    function confirmCapacity(bytes32 pool, uint64 order, uint8 tier, uint64 eta, G.CapacityState calldata state,
        bytes calldata proof) external {
        uint256 chain = gateway.registry().remotePoolChain(pool);
        uint8 mask = state.changeMask;
        // Old receipts still attest execution, but cannot open new ballots. In a
        // current receipt, temporary restrictions must be a subset of actual changes.
        bool validMask = mask <= 7 || G.validCapacityMask(mask);
        if (chain == 0 || chain == block.chainid || state.revision == 0 || !validMask
            || tier > 2 || (order == 0 ? (eta != 0 || tier != 0) : (eta == 0 || state.lastOrder != order)))
            revert InvalidCommand();
        bytes32 receipt = G.capacityReceiptId(chain, pool, order, tier, eta);
        address adapter = gateway.capacityReceiptAdapter(pool);
        if (!IReceivedChainAdapter(adapter).verifyReceipt(receipt, keccak256(abi.encode(state)), proof))
            revert InvalidCommand();
        if (state.revision > remoteCapacity[pool].revision) remoteCapacity[pool] = state;
        if (order != 0 && capacityConfirmedAt[receipt] == 0) capacityConfirmedAt[receipt] = uint64(block.timestamp);
        emit CapacityProofRecorded(pool, receipt, state.revision);
    }

    event CapacityPublished(uint256 indexed chain, bytes32 indexed pool, uint64 order, uint8 tier, uint64 eta);

    function publishCapacity(uint256 proposalId) external {
        TechnicalGovernance.Proposal memory p = TechnicalGovernance(gateway.governance()).proposal(proposalId);
        if (p.action != G.Action.SetPoolCapacity || p.result != TechnicalGovernance.Result.Executed
            || p.founderFactory || p.order == 0 || block.timestamp >= G.capacityDeadline(p.eta)) revert InvalidCommand();
        (uint256 chain, bytes32 pool, uint8 tier) = abi.decode(p.payload,(uint256,bytes32,uint8));
        if (chain == block.chainid) revert InvalidCommand();
        bytes32 key = N.capacityKey(chain,pool,p.order);
        if (commitments[key] != 0) return;
        commitments[key] = keccak256(abi.encode(tier,p.eta));
        emit CapacityPublished(chain,pool,p.order,tier,p.eta);
    }

    function publishInstallation(bytes32 digest)external returns(bytes32 value){
        bytes32 key=N.installationKey(digest);value=commitments[key];if(value!=0)return value;
        GovernanceChainGateway.Envelope memory e=gateway.getEnvelope(digest);
        if(e.kind!=GovernanceChainGateway.Kind.Installation||e.sourceChainId!=block.chainid||e.targetChainId==block.chainid
            ||!gateway.dispatched(digest)||!gateway.authorizationStillValid(digest))revert InvalidCommand();
        G.InstanceAuthorization memory a=catalogue.authorization(e.instanceId);
        (G.ModelPublication memory local,bool admitted,)=catalogue.model(e.modelId);
        if(!admitted||a.state!=G.InstanceState.Available||a.startedAt==0||a.request.chainId!=e.targetChainId
            ||a.decisionId!=e.decisionId||local.chainId!=e.targetChainId)revert InvalidCommand();
        G.ModelPublication memory remote=ICommandShadowFactory(local.factory).remoteModel(e.modelId);
        if(remote.modelId!=local.modelId||remote.chainId!=local.chainId||remote.profile!=local.profile
            ||remote.templateRoot!=local.templateRoot||remote.configurationDomain!=local.configurationDomain
            ||remote.economicHash!=local.economicHash||remote.protocolId!=local.protocolId)revert InvalidCommand();
        bytes memory configuration=catalogue.configuration(e.configurationHash);
        if(configuration.length==0||configuration.length>16384||keccak256(configuration)!=e.configurationHash)revert InvalidCommand();
        (address program,bytes32 hash)=ICommandShadowFactory(local.factory).remoteProgram(e.modelId);
        bytes32 dependencyDigest=keccak256(ICommandShadowFactory(local.factory).dependencyDescriptor(configuration,remote.profile));
        if(!ICommandDependencyRegistry(catalogue.admissionRegistry()).admittedDependencies(dependencyDigest))revert InvalidCommand();
        N.DependencyReview memory review=installationDependencyReview(e.modelId,e.configurationHash);
        bytes memory encodedReview=abi.encode(review);
        bytes32 reviewHash=keccak256(encodedReview);
        N.Installation memory command=N.Installation(e,remote,a,configuration,program,hash,dependencyDigest,reviewHash);
        bytes memory data=abi.encode(command);value=keccak256(data);commitments[key]=value;
        emit InstallationDependencyReview(digest,reviewHash,encodedReview);
        emit InstallationPublished(digest,value,data);
    }
    function installationDependencyReview(bytes32 modelId,bytes32 configurationHash) public view returns(N.DependencyReview memory r){
        PoolExternalAddressReview review=catalogue.externalAddressReview();
        r.registry=address(review);r.registryCodeHash=r.registry.codehash;r.suspensionSlot=review.suspensionMappingSlot();
        r.keys=review.installationDependencyKeys(modelId,configurationHash);
    }
    function publishRetirement(bytes32 digest)external returns(bytes32 value){
        bytes32 key=N.retirementKey(digest);value=commitments[key];if(value!=0)return value;
        GovernanceChainGateway.Envelope memory e=gateway.getEnvelope(digest);
        if(e.kind!=GovernanceChainGateway.Kind.Retirement||e.sourceChainId!=block.chainid||e.targetChainId==block.chainid
            ||!gateway.dispatched(digest)||gateway.receiptStage(digest)!=0)revert InvalidCommand();
        // Dispatch checked live evidence atomically. Keep the frozen command
        // publishable after recovery so the source can prove nonexecution.
        N.Retirement memory command=N.Retirement(e,gateway.retirementReason(digest),gateway.retirementEvidence(digest));
        bytes memory data=abi.encode(command);value=keccak256(data);commitments[key]=value;
        emit RetirementPublished(digest,value,data);
    }
    function publishPoolRecovery(bytes32 pool)external returns(bytes32 stateHash,address receiver,bytes32 pending){
        uint256 chain=gateway.registry().remotePoolChain(pool);(receiver,)=catalogue.receivedChainReceiver(chain);
        if(receiver==address(0))revert InvalidCommand();
        stateHash=gateway.recoveryStateHash(pool);pending=gateway.poolRetirementEnvelope(pool);
        _recovery(0,pool,stateHash,receiver,pending);
    }
    function publishInstallationRecovery(bytes32 instance)external returns(bytes32 stateHash,address receiver){
        bytes32 digest=gateway.instanceEnvelope(instance);GovernanceChainGateway.Envelope memory e=gateway.getEnvelope(digest);
        (receiver,)=catalogue.receivedChainReceiver(e.targetChainId);if(receiver==address(0))revert InvalidCommand();
        stateHash=gateway.installationRecoveryStateHash(instance);_recovery(1,digest,stateHash,receiver,bytes32(0));
    }
    function _recovery(uint8 kind,bytes32 subject,bytes32 stateHash,address receiver,bytes32 pending)private{
        bytes32 key=keccak256(abi.encode("RECOVERY_COMMAND_V1",kind,subject,stateHash,receiver));
        bytes32 value=keccak256(abi.encode(kind,subject,stateHash,receiver,pending));
        if(commitments[key]!=0&&commitments[key]!=value)revert InvalidCommand();commitments[key]=value;
        emit RecoveryPublished(kind,subject,receiver,stateHash,pending);
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {ExternalDependencyLib as D} from "./ExternalDependencyLib.sol";
import {PoolAuthorTerms} from "./PoolAuthorTerms.sol";
import {FinalizedStateProofVerifier} from "./FinalizedStateProofVerifier.sol";



interface IIdentityDirectory {
    function poolForIdentity(bytes32 key) external view returns(address);
    function remotePools(bytes32 id) external view returns(uint256,address,bytes32,bytes32,uint64,uint8,bool);
}
interface IAuthorRegistryProof {
    function registry() external view returns(address);
    function chainBindings() external view returns(address founder,address governance,address registryAddress);
    function poolIdentitySlot(bytes32 identity) external pure returns(bytes32);
}
interface IAuthorFactoryProof {
    function keeperObservation(bytes32 configurationHash, address keeper, bytes32 reportDigest) external view returns (uint256);
    function remoteModel(bytes32 id) external view returns (T.ModelPublication memory);
}
interface IAuthorChainDirectory {
    function chains(uint256 chain) external view returns (address, address, bytes32, address, bytes32);
}

interface IExternalDependencyDecoder {
    function externalDependencyRequirements(bytes32 protocolId, bytes calldata descriptor) external pure
        returns (D.Dependency[] memory, uint256, T.Profile);
}

interface IReviewCatalogue {
    function governance() external view returns (address);
    function model(bytes32 id) external view returns (T.ModelPublication memory, bool, uint64);
    function authorization(bytes32 id) external view returns (T.InstanceAuthorization memory);
    function finalizedInstallation(bytes32 id) external view returns (bool);
    function governedModels(bytes32 id) external view returns(bool);
    function configuration(bytes32 hash) external view returns (bytes memory);
    function admissionRegistry() external view returns (address);
}
interface IProtectionMirrorDirectory {
    function mirrors(address candidate) external view returns (bool);
}
interface IProtectionMarketMirror {
    function protectionMarketObservedAt(bytes32 configurationHash, T.Profile profile) external view returns (uint64);
}
interface IReviewAdmissions {
    function extensions() external view returns(address);
    function networkAdmissions() external view returns (IProtectionMirrorDirectory);
    function treasuryInstallationGuard() external view returns(IReviewFamilyGuard);
}
interface IReviewFamilyGuard {
    function quarantineKey(address catalogue,bytes32 id) external view returns(bytes32);
    function assertInstanceDossier(address validator,address factory,bytes32 root,T.Profile profile,
        bytes calldata raw,T.InstanceRequest calldata request,bool checkLocalMarket) external view;
}
interface IPoolDependencyDescriptor {
    function dependencyDescriptor(bytes calldata raw, T.Profile profile) external view returns (bytes memory);
}

/// @notice Append-only approval of external dependencies, reusable across
/// instances. Approval is chain- and role-bound, never a pool authorization.
contract PoolExternalAddressReview {
    address public immutable founder;
    address public immutable catalogue;
    mapping(bytes32 => bool) public approvedDependencies;
    mapping(bytes32 => uint256) private _remoteKeeperProof;

    /// Relay a finalized observation from the actual destination factory.
    function proveRemoteKeeper(T.InstanceRequest calldata r, FinalizedStateProofVerifier.State calldata state,
        bytes[] calldata proof, FinalizedStateProofVerifier.State calldata directory, bytes[] calldata identityProof) external returns(bool) {
        IReviewCatalogue book = IReviewCatalogue(catalogue);
        (T.ModelPublication memory model, bool admitted,) = book.model(r.modelId);
        if (!admitted || model.chainId == block.chainid || state.chainId != model.chainId ||
            r.chainId != model.chainId || model.validator.codehash != model.validatorCodeHash) revert InvalidReview();
        T.ModelPublication memory remote = IAuthorFactoryProof(model.validator).remoteModel(r.modelId);
        (,,bytes32 network,address verifier,bytes32 verifierHash) =
            IAuthorChainDirectory(book.admissionRegistry()).chains(r.chainId);
        if (state.network != network || verifier.codehash != verifierHash || verifier.code.length == 0 ||
            state.account != remote.factory || state.codeHash != remote.factoryCodeHash) revert InvalidReview();
        PoolAuthorTerms.Terms memory t = PoolAuthorTerms.read(book.configuration(r.configurationHash));
        if (t.keeper == address(0) || r.rpcReportDigest == 0) revert InvalidReview();
        bytes32 slot = PoolAuthorTerms.proofSlot(r.configurationHash, t.keeper, r.rpcReportDigest);
        (uint256 observed, uint64 finalizedAt) = FinalizedStateProofVerifier(verifier).storageValue(state, slot, proof);
        if (observed > finalizedAt) revert InvalidReview();
        (,,address registryAddress)=IAuthorRegistryProof(model.validator).chainBindings();
        if (directory.account!=registryAddress || directory.chainId!=state.chainId || directory.network!=state.network
            || directory.blockHash!=state.blockHash) revert InvalidReview();
        address homeRegistry=IAuthorRegistryProof(book.governance()).registry();
        bytes32 identitySlot=IAuthorRegistryProof(homeRegistry).poolIdentitySlot(identityOf(r));
        (uint256 installed,)=FinalizedStateProofVerifier(verifier).storageValue(directory,identitySlot,identityProof);
        if (installed!=0) revert InvalidReview();
        PoolAuthorTerms.requireFresh(observed);
        bytes32 key = keccak256(abi.encode(r.chainId, r.modelId, state.account, state.codeHash, slot));
        if (observed <= _remoteKeeperProof[key]) return false;
        _remoteKeeperProof[key] = observed;
        return true;
    }

    function assertBallotDependencies(T.InstanceRequest calldata r, bool opening, address requiredAuthor) external view {
        assertApproved(r.instanceId, r.modelId, r.configurationHash);
        if (!opening) return;
        IReviewCatalogue book = IReviewCatalogue(catalogue);
        PoolAuthorTerms.Terms memory t = PoolAuthorTerms.read(book.configuration(r.configurationHash));
        if (t.beneficiary != requiredAuthor || (requiredAuthor == address(0)) != (r.rpcReportDigest == 0)) revert InvalidReview();
        if (requiredAuthor == address(0)) return;
        (T.ModelPublication memory model, bool admitted,) = book.model(r.modelId);
        if (!admitted || model.chainId != r.chainId) revert InvalidReview();
        if (r.chainId == block.chainid) {
            if (model.factory.codehash != model.factoryCodeHash || t.keeper.balance < t.nativeGasBudget)
                revert InvalidReview();
            PoolAuthorTerms.requireFresh(IAuthorFactoryProof(model.factory).keeperObservation(r.configurationHash, t.keeper, r.rpcReportDigest));
        } else {
            if (model.validator.codehash != model.validatorCodeHash) revert InvalidReview();
            T.ModelPublication memory remote = IAuthorFactoryProof(model.validator).remoteModel(r.modelId);
            bytes32 slot = PoolAuthorTerms.proofSlot(r.configurationHash, t.keeper, r.rpcReportDigest);
            PoolAuthorTerms.requireFresh(_remoteKeeperProof[keccak256(abi.encode(r.chainId, r.modelId, remote.factory, remote.factoryCodeHash, slot))]);
        }
    }

    function identityOf(T.InstanceRequest memory r) public view returns(bytes32) {
        (T.ModelPublication memory model,,) = IReviewCatalogue(catalogue).model(r.modelId);
        (D.Dependency[] memory deps, uint256 chain) = _requirements(r.modelId,r.configurationHash);
        if (deps.length < 2 || deps[0].kind != 0 || deps[1].kind != 0) revert InvalidReview();
        bytes32 profile = model.profile == T.Profile.DN ? bytes32("DELTA_NEUTRAL")
            : model.profile == T.Profile.STABLE ? bytes32("STABLE") : bytes32("EXPOSED");
        return keccak256(abi.encode(chain, model.protocolId, profile, deps[0].subject, deps[1].subject));
    }

    // One proof account covers dependency suspensions and model/family holds.
    // 1 denotes an indefinite hold; timestamps above 1 denote an expiry.
    mapping(bytes32 => uint256) private _installationHolds;
    function suspendedDependencies(bytes32 key) public view returns(bool) {
        uint256 hold = _installationHolds[key];
        return hold == 1 || hold > block.timestamp;
    }
    function recordModelHold(uint8 scope,bytes32 identity,uint256 hold) external {
        if(msg.sender!=catalogue || scope>2)revert Unauthorized();
        _installationHolds[_modelKey(scope,identity)] = hold;
    }
    function _modelKey(uint8 scope,bytes32 identity) private pure returns(bytes32) {
        return keccak256(abi.encode("LIQUIDHUB_MODEL_HOLD_V1",scope,identity));
    }

    error Unauthorized();
    error InvalidReview();
    error DependencyApprovalPending();
    error DependencySuspended();
    error DependencyReadUnavailable();
    event DependencyApproved(bytes32 indexed key, uint256 indexed chainId, uint8 kind, address subject, address related, bytes32 context);
    event DependencySuspensionSet(bytes32 indexed key, bool suspended, bytes32 indexed evidenceDigest);

    /// @notice Slot of the current suspension flags for finalized state proofs.
    function suspensionMappingSlot() external pure returns (uint256 slot) {
        assembly ("memory-safe") { slot := _installationHolds.slot }
    }

    constructor(address founder_) {
        if (founder_ == address(0)) revert InvalidReview();
        founder = founder_;
        catalogue = msg.sender;
    }

    function decoder() public view returns(IExternalDependencyDecoder) {
        address target=IReviewAdmissions(IReviewCatalogue(catalogue).admissionRegistry()).extensions();
        if(target.code.length==0)revert InvalidReview();
        return IExternalDependencyDecoder(target);
    }

    function approveDependencies(bytes32 modelId, bytes32 configurationHash) public {
        if (msg.sender != founder) revert Unauthorized();
        (D.Dependency[] memory list, uint256 chain) = _requirements(modelId, configurationHash);
        _recordApprovals(list, chain);
    }

    error InvalidDecision();

    function dossierDependencyDigest(bytes32 modelId, bytes32 configurationHash) external view returns (bytes32) {
        (D.Dependency[] memory list,) = _requirements(modelId, configurationHash);
        return _pendingDigest(list);
    }

    function _pendingDigest(D.Dependency[] memory list) private view returns (bytes32) {
        bool missing;
        for (uint256 i; i < list.length; ++i) {
            if (suspendedDependencies(list[i].key)) revert InvalidDecision();
            if (!approvedDependencies[list[i].key]) missing = true;
        }
        if (!missing) revert InvalidDecision();
        return keccak256(abi.encode(list));
    }

    function approveVotedDependencies(bytes32 modelId, bytes32 configurationHash, bytes32 digest) external {
        if (msg.sender != catalogue) revert Unauthorized();
        (D.Dependency[] memory list, uint256 chain) = _requirements(modelId, configurationHash);
        if (_pendingDigest(list) != digest) revert InvalidDecision();
        _recordApprovals(list, chain);
    }

    function _recordApprovals(D.Dependency[] memory list, uint256 chain) private {
        for (uint256 i; i < list.length; ++i) {
            D.Dependency memory d = list[i];
            if (approvedDependencies[d.key]) continue;
            approvedDependencies[d.key] = true;
            emit DependencyApproved(d.key, chain, d.kind, d.subject, d.related, d.context);
        }
    }

    /// @notice Pre-approve a token on its actual chain, before any pool dossier.
    /// This registers an identity, not its price, behaviour or pool eligibility.
    function approveToken(uint256 chainId,address token) external {
        _approve(chainId,0,token,address(0),bytes32(0));
    }

    /// @notice The oracle is the received USD wrapper; decimals are the token's.
    function approveUsdOracle(uint256 chainId,address token,address usdWrapper,uint32 maxAge,uint8 tokenDecimals) external {
        if(usdWrapper==address(0)||maxAge<1 hours||maxAge>2 days||tokenDecimals>18
            ||!approvedDependencies[D.dependencyKey(chainId,0,token,address(0),bytes32(0))])revert InvalidReview();
        _approve(chainId,1,token,usdWrapper,keccak256(abi.encode(maxAge,tokenDecimals)));
    }

    function approveVelora(uint256 chainId,address augustus) external {
        _approve(chainId,7,augustus,address(0),bytes32(0));
    }

    function approveVeloraExecutor(uint256 chainId,address augustus,address executor) external {
        if(augustus==address(0)||!approvedDependencies[D.dependencyKey(chainId,7,augustus,address(0),bytes32(0))])
            revert InvalidReview();
        _approve(chainId,8,executor,augustus,bytes32(0));
    }

    /// @notice Only the Safe may qualify a replacement for a model-bound primary router.
    function approveReplacementRouter(uint256 chainId,address factory,address router) external {
        if(factory==address(0)) revert InvalidReview();
        _approve(chainId,10,router,factory,bytes32(0));
    }

    function approveReplacementVenue(uint256 chainId,uint8 kind,address venue,address token0,address token1,address fluidToken0) external {
        if(token0>=token1 || (kind!=5 && kind!=6)
            || (kind==5 ? fluidToken0!=address(0) : (fluidToken0!=token0 && fluidToken0!=token1))
            || !approvedDependencies[D.dependencyKey(chainId,0,token0,address(0),0)]
            || !approvedDependencies[D.dependencyKey(chainId,0,token1,address(0),0)]) revert InvalidReview();
        _approve(chainId,kind,venue,fluidToken0,keccak256(abi.encode(token0,token1)));
    }

    /// @notice Emergency gate for future pools. Historical approval stays
    /// recorded, while existing pools retain their withdrawal path.
    function setDependencySuspended(bytes32 key, bool suspended, bytes32 evidenceDigest) external {
        if (msg.sender != founder) revert Unauthorized();
        if (!approvedDependencies[key] || evidenceDigest == bytes32(0)
            || suspendedDependencies(key) == suspended) revert InvalidReview();
        _installationHolds[key] = suspended ? 1 : 0;
        emit DependencySuspensionSet(key, suspended, evidenceDigest);
    }

    function _approve(uint256 chain,uint8 kind,address subject,address related,bytes32 context) private {
        if(msg.sender!=founder)revert Unauthorized();
        if(chain==0||subject==address(0))revert InvalidReview();
        bytes32 key=D.dependencyKey(chain,kind,subject,related,context);
        if(approvedDependencies[key])return;
        approvedDependencies[key]=true;
        emit DependencyApproved(key,chain,kind,subject,related,context);
    }

    /// @notice Historical preparation ABI: now approves reusable dependencies,
    /// not this instance. There is deliberately no revocation or overwrite.
    function approveExternalAddresses(bytes32 instanceId, bytes32 modelId, bytes32 configurationHash) external {
        if (instanceId == bytes32(0)) revert InvalidReview();
        approveDependencies(modelId, configurationHash);
    }

    /// @notice Reserved historical selector. Permanent approvals cannot be revoked.
    function revokeExternalAddresses(bytes32) external pure { revert Unauthorized(); }

    function dependencies(bytes32 modelId, bytes32 configurationHash)
        external view returns (D.Dependency[] memory list, bool[] memory approved)
    {
        (list,) = _requirements(modelId, configurationHash);
        approved = new bool[](list.length);
        for (uint256 i; i < list.length; ++i)
            approved[i] = approvedDependencies[list[i].key] && !suspendedDependencies(list[i].key);
    }

    function assertApproved(bytes32 instanceId, bytes32 modelId, bytes32 configurationHash) public view {
        if (instanceId == bytes32(0)) revert InvalidReview();
        (D.Dependency[] memory list,) = _requirements(modelId, configurationHash);
        if (list.length == 0) revert InvalidReview();
        bool pending;
        for (uint256 i; i < list.length; ++i) {
            bytes32 key = list[i].key;
            if (suspendedDependencies(key)) revert DependencySuspended();
            if (!approvedDependencies[key]) pending = true;
        }
        if (pending) revert DependencyApprovalPending();
    }

    /// @notice A vote admitting a descriptor cannot approve its dependencies.
    function descriptorApproved(bytes32 protocolId, bytes calldata descriptor) external view returns (bool) {
        (D.Dependency[] memory list,,) = decoder().externalDependencyRequirements(protocolId, descriptor);
        return _approved(list);
    }

    function _approved(D.Dependency[] memory list) private view returns (bool) {
        for (uint256 i; i < list.length; ++i)
            if (!approvedDependencies[list[i].key] || suspendedDependencies(list[i].key)) return false;
        return list.length != 0;
    }

    function _requirements(bytes32 modelId, bytes32 hash) private view returns (D.Dependency[] memory list, uint256 chain) {
        return _requirements(modelId,hash,true);
    }

    /// @notice Recheck the original dependencies through activation. Existing
    /// installations may finish after an orderly retirement of their model.
    function assertInstallationApproved(bytes32 modelId,bytes32 hash) external view {
        (D.Dependency[] memory list,)=_requirements(modelId,hash,false);
        if(!_approved(list))revert InvalidReview();
    }

    /// @notice Check the exact finalized configuration against today's approvals and model validator.
    function assertProtectionWitness(bytes32 modelId, bytes32 instanceId) external view {
        IReviewCatalogue source = IReviewCatalogue(catalogue);
        if (!source.finalizedInstallation(instanceId)) revert InvalidReview();
        T.InstanceRequest memory request = source.authorization(instanceId).request;
        if (request.modelId != modelId || request.instanceId != instanceId) revert InvalidReview();
        (D.Dependency[] memory requirements,) = _requirements(modelId, request.configurationHash);
        if (!_approved(requirements)) revert InvalidReview();
        (T.ModelPublication memory model,,) = source.model(modelId);
        IReviewAdmissions admissions = IReviewAdmissions(source.admissionRegistry());
        if (request.chainId != block.chainid) {
            IProtectionMirrorDirectory directory = admissions.networkAdmissions();
            if (address(directory) == address(0) || !directory.mirrors(model.validator)) revert InvalidReview();
            uint64 observedAt = IProtectionMarketMirror(model.validator).protectionMarketObservedAt(request.configurationHash, model.profile);
            if (!T.freshProtectionMarket(observedAt)) revert InvalidReview();
        }
        admissions.treasuryInstallationGuard().assertInstanceDossier(
            model.validator, model.factory, model.templateRoot, model.profile,
            source.configuration(request.configurationHash), request, request.chainId == block.chainid
        );
    }
    function installationDependencyKeys(bytes32 modelId,bytes32 hash) external view returns(bytes32[] memory keys) {
        (D.Dependency[] memory list,)=_requirements(modelId,hash,false);
        if(!_approved(list))revert InvalidReview();
        IReviewCatalogue c=IReviewCatalogue(catalogue);
        (T.ModelPublication memory model,,)=c.model(modelId);
        bytes32 family;
        if(c.governedModels(modelId))family=IReviewAdmissions(c.admissionRegistry()).treasuryInstallationGuard().quarantineKey(catalogue,modelId);
        keys=new bytes32[](list.length+3);
        for(uint256 i;i<list.length;++i)keys[i]=list[i].key;
        keys[list.length]=_modelKey(0,modelId);
        keys[list.length+1]=_modelKey(1,family);
        keys[list.length+2]=_modelKey(2,model.technicalFingerprint);
    }

    function _requirements(bytes32 modelId,bytes32 hash,bool requireActive) private view returns (D.Dependency[] memory,uint256) {
        IReviewCatalogue c = IReviewCatalogue(catalogue);
        (T.ModelPublication memory m, bool active,) = c.model(modelId);
        bytes memory raw = c.configuration(hash);
        if ((requireActive&&!active) || m.modelId!=modelId || raw.length == 0 || keccak256(raw) != hash || m.validator.codehash != m.validatorCodeHash)
            revert InvalidReview();
        bytes memory descriptor;
        try IPoolDependencyDescriptor(m.validator).dependencyDescriptor(raw, m.profile) returns (bytes memory value) {
            descriptor = value;
        } catch { revert DependencyReadUnavailable(); }
        try decoder().externalDependencyRequirements(m.protocolId, descriptor)
            returns (D.Dependency[] memory entries, uint256 chainId, T.Profile profile)
        {
            if (chainId != m.chainId || profile != m.profile) revert InvalidReview();
            return (entries, chainId);
        } catch { revert DependencyReadUnavailable(); }
    }

}

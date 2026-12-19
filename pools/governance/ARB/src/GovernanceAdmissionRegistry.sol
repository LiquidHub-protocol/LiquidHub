// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceTreasuryInstallationGuard}from "./GovernanceTreasuryInstallationGuard.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {GovernanceExtensionRegistry} from "./GovernanceExtensionRegistry.sol";
import {RollupStateOracle}from "./multichain/RollupStateOracle.sol";
import {PoolExternalAddressReview} from "./PoolExternalAddressReview.sol";

interface IAdmissionCatalogue {
    function externalAddressReview() external view returns (PoolExternalAddressReview);
    function installationSealed() external view returns (bool);
    function governance() external view returns (address);
    function chainGateway() external view returns(address);
    function factories(address) external view returns (bytes32, uint64, bool, bool, bool);
    function governedFactories(address) external view returns (bool);
    function model(bytes32) external view returns (T.ModelPublication memory, bool, uint64);
    function publicationFingerprint(T.ModelPublication memory) external view returns (bytes32);
    function publishFactory(address factory) external;
    function publishModel(T.ModelPublication calldata p) external;
}
interface ICompanyBoundTreasury {
    function company() external view returns(address);
    function rescueSafe() external view returns(address);
    function configurationSealed() external view returns(bool);
    function usdc() external view returns(address);
    function usdcDecimals() external view returns(uint8);
}
interface IAssetDecimals {function decimals()external view returns(uint8);}
interface IInstalledTreasuryAssets is ICompanyBoundTreasury {
    function assetSealed(address)external view returns(bool);
    function swapFeeds(address)external view returns(address);
    function swapFeedMaxAges(address)external view returns(uint32);
    function swapFeedSlippageBps(address)external view returns(uint16);
    function conversionMaxInput(address)external view returns(uint256);
    function conversionMinUsdc(address)external view returns(uint256);
    function conversionCooldown(address)external view returns(uint64);
    function conversionPath(address)external view returns(bytes memory);
    function swapPoolFees(address)external view returns(uint24);
}
interface ILocalGovernanceBindings {
    function registry() external view returns(address);
    function localVoting() external view returns(address);
    function exposure() external view returns(address);
}
interface ICanonicalRiskBinding {
    function marketRisk() external view returns(address);
    function registry() external view returns(address);
}
interface IReceivedNativePolicy {
    function approvedAaveProvider()external view returns(address);
    function approvedAavePool()external view returns(address);
    function approvedVenuesHash()external view returns(bytes32);
}
interface IRemoteNetworkAdmissions {
    function assertNetworkCandidate(bytes calldata)external view;
    function installNetwork(bytes calldata)external;
    function registerTransport(uint256,address,bytes32)external;
    function registerTransportAdapter(uint256,address,bytes32,bytes32)external;
    function verifier()external view returns(address);
    function registerRisk(uint256,address,address,bytes32)external;
    function exposureHub()external view returns(address);
    function finalityStore()external view returns(address);
    function assertNetworkPolicy(bytes calldata)external view;
    function installNetworkPolicy(bytes calldata)external;
    function candidateChain(bytes calldata) external view returns (uint256);
}
interface IChainRecoveryAuthority {
    function gateway() external view returns(address);
    function remoteChainId() external view returns(uint256);
    function recoveryProofVersion() external view returns(bytes32);
    function verifyReceiverRecovery(uint8 kind,bytes32 subject,bytes32 stateHash,address replacement,bytes calldata proof)
        external view returns(bool);
}
interface IRemoteCataloguePublication {function publishChainReceiver(uint256,address,bytes32)external;}
interface IExposureChainInstallation {
    function stageChain(uint256,address)external;
}
interface IInitialConsensusPolicy {function installPolicy(RollupStateOracle.Source calldata)external;}
interface IFinalityClientAdmission {
    function assertVerifierPolicy(uint256,bytes32,address,bytes32,bytes32)external view;
    function installVerifierPolicy(uint256,bytes32,address,bytes32,bytes32)external;
}
interface IFamilyAssetVerifier {
    function schema() external view returns (bytes32);
    function protocolId() external view returns (bytes32);
    function assertDependencies(bytes calldata descriptor) external view returns (bool);
}

/// @notice Independent constitution for governed code publications. Candidate
/// validators cannot declare their own custody templates or local company Safe.
/// A publication is append-only and does not authorize an individual pool.
contract GovernanceAdmissionRegistry {
    uint64 public constant REVIEW = 7 days;
    address public immutable bootstrap;
    address public immutable founder;
    address public immutable catalogue;
    GovernanceTreasuryInstallationGuard public immutable treasuryInstallationGuard;
    bool public installationSealed;
    bytes32 public constitution;
    bytes32 private trustedUsdFeedsRoot;
    mapping(uint256 => bytes32) public trustedStablePairsRoots;

    struct Chain {
        address companySafe;
        address treasury;
        bytes32 network;
        address stateVerifier;
        bytes32 verifierCodeHash;
    }
    struct Core {
        uint256 chainId;
        T.Profile profile;
        bytes32 templateRoot;
        bytes32 interfaceVersion;
        bytes32 evidence;
    }
    struct Candidate {
        T.Action action;
        bytes data;
        uint64 publishedAt;
    }
    struct AssetConfiguration {
        uint256 chainId;
        bytes descriptor;
        bytes32 evidence;
    }
    struct FamilySchema {
        bytes32 protocolId;
        address verifier;
        bytes32 codeHash;
    }
    mapping(bytes32 => bool) public admittedDependencies;
    mapping(bytes32 => FamilySchema) public familySchemas;
    mapping(bytes32 => bytes) private _dependencyDescriptors;
    mapping(uint256 => Chain) public chains;
    mapping(bytes32 => bool) public protectedTemplates;
    mapping(bytes32 => bool) public protectedVenues;
    mapping(bytes32 => bool) public verifierImplementations;
    mapping(bytes32 => uint64) public safeQuarantineUntil;
    mapping(bytes32 => bool) public safeQuarantineUsed;
    mapping(bytes32 => Candidate) private _candidates;
    mapping(bytes32 => bool) public consumed;
    mapping(address => bool) public canonicalFactories;
    mapping(address => bool) public canonicalValidators;
    address public canonicalDeployer;
    GovernanceExtensionRegistry public extensions;
    IRemoteNetworkAdmissions public networkAdmissions;
    bytes32[] public candidateIds;
    struct RecoveryAnchor { address authority; bytes32 runtimeHash; bool canonical; }
    mapping(uint256 => RecoveryAnchor) public recoveryAnchors;
    event RecoveryAuthorityRegistered(uint256 indexed chain,address indexed authority,bytes32 runtimeHash,bool canonical);

    error Unauthorized();
    error InvalidPublication();
    event ConstitutionSealed(bytes32 indexed constitution);
    event ChainSafeRegistered(uint256 indexed chainId, address indexed companySafe, bytes32 network);
    event CandidatePublished(bytes32 indexed id, T.Action action, uint64 publishedAt, bytes data);
    event CoreAdmitted(bytes32 indexed id, uint256 indexed chainId, T.Profile profile);
    event FamilySchemaPublished(bytes32 indexed schema, bytes32 indexed protocolId, address verifier);

    constructor(address bootstrap_, address founder_, address catalogue_,GovernanceTreasuryInstallationGuard treasuryGuard_) {
        // The canonical catalogue creates its registry in its constructor.
        require(bootstrap_ != address(0) && founder_ != address(0) && catalogue_ != address(0)&&address(treasuryGuard_).code.length!=0);
        bootstrap = bootstrap_;
        founder = founder_;
        catalogue = catalogue_;
        treasuryInstallationGuard=treasuryGuard_;
    }

    function configure(
        bytes32[] calldata templates,
        bytes32[] calldata verifiers,
        address deployer,
        bytes32[] calldata venues,
        bytes32 feedRoot,
        bytes32 stableRoot
    ) external {
        if (msg.sender != bootstrap || installationSealed || constitution != 0 || templates.length == 0
            || templates.length > 16 || verifiers.length > 16 || deployer.code.length == 0
            || venues.length==0 || venues.length>16 || feedRoot == 0) revert Unauthorized();
        for (uint256 i; i < templates.length; ++i) {
            if (templates[i] == 0 || protectedTemplates[templates[i]]) revert InvalidPublication();
            protectedTemplates[templates[i]] = true;
        }
        for (uint256 i; i < verifiers.length; ++i) {
            if (verifiers[i] == 0 || verifierImplementations[verifiers[i]]) revert InvalidPublication();
            verifierImplementations[verifiers[i]] = true;
        }
        for(uint256 i;i<venues.length;++i){
            if(venues[i]==0||protectedVenues[venues[i]])revert InvalidPublication();
            protectedVenues[venues[i]]=true;
        }
        canonicalDeployer = deployer;
        trustedUsdFeedsRoot = feedRoot;
        trustedStablePairsRoots[block.chainid] = stableRoot;
        constitution = keccak256(abi.encode(block.chainid, founder, catalogue, templates, verifiers, deployer, venues, feedRoot, stableRoot,
            T.MIN_POOL_COMMISSION_BPS, T.MAX_POOL_COMMISSION_BPS, T.MEMBER_REBATE_BPS, T.MIN_POOL_AUTHOR_BPS, T.MAX_POOL_AUTHOR_BPS));
    }

    function seal() external {
        if (msg.sender != bootstrap || installationSealed || constitution == 0 || chains[block.chainid].companySafe == address(0))
            revert Unauthorized();
        installationSealed = true;
        emit ConstitutionSealed(constitution);
    }

    function configureExtensions(GovernanceExtensionRegistry value)external{
        if(msg.sender!=bootstrap||installationSealed||address(extensions)!=address(0)
            ||address(value).code.length==0||value.admissions()!=address(this))revert Unauthorized();
        extensions=value;
    }
    function configureNetworkAdmissions(IRemoteNetworkAdmissions value)external{
        if(msg.sender!=bootstrap||installationSealed||address(networkAdmissions)!=address(0)
            ||address(value).code.length==0)revert Unauthorized();
        networkAdmissions=value;
    }
    /// @notice Add a DEX-specific *read-only* dependency verifier after seal.
    /// Publication remains with the founding Safe; a member vote cannot install
    /// code, change an existing schema, or bypass the common asset checks.
    function publishFamilySchema(bytes32 schema, bytes32 protocolId, address verifier) external {
        if (msg.sender != founder || !installationSealed || uint256(schema) <= 12288
            || protocolId == 0 || verifier.code.length == 0 || familySchemas[schema].verifier != address(0)
            || IFamilyAssetVerifier(verifier).schema() != schema
            || IFamilyAssetVerifier(verifier).protocolId() != protocolId) revert InvalidPublication();
        familySchemas[schema] = FamilySchema(protocolId, verifier, verifier.codehash);
        emit FamilySchemaPublished(schema, protocolId, verifier);
    }
    function acceptNetworkConsensus(RollupStateOracle.Source calldata source)external{
        if(msg.sender!=address(networkAdmissions)||source.chain==block.chainid||chains[source.chain].companySafe==address(0)
            ||chains[source.chain].network!=source.network)revert Unauthorized();
        IInitialConsensusPolicy(networkAdmissions.finalityStore()).installPolicy(source);
    }
    /// @notice Part of the founder's one-time network/Safe registration, never
    /// an approval of each pool. The transport and consensus identity are pinned.
    function registerChainTransport(uint256 chain,address router,bytes32 homePolicy)external{
        if(msg.sender!=founder||chains[chain].companySafe==address(0)||address(networkAdmissions)==address(0))revert Unauthorized();
        networkAdmissions.registerTransport(chain,router,homePolicy);
    }
    /// @notice A future chain may use an independently authenticated root
    /// transport instead of a CCIP router. The Safe pins its exact remote code
    /// before a candidate network can prove and admit that transport.
    function registerChainTransportAdapter(uint256 chain,address adapter,bytes32 codeHash,bytes32 homePolicy)external{
        if(msg.sender!=founder||chains[chain].companySafe==address(0)||address(networkAdmissions)==address(0))revert Unauthorized();
        networkAdmissions.registerTransportAdapter(chain,adapter,codeHash,homePolicy);
    }
    function registerChainRisk(uint256 chain,address provider,address pool,bytes32 routing)external{
        if(msg.sender!=founder||chains[chain].companySafe==address(0)||address(networkAdmissions)==address(0))revert Unauthorized();
        networkAdmissions.registerRisk(chain,provider,pool,routing);
    }
    function registerChainConsensus(RollupStateOracle.Source calldata source)external{
        // An unregistered chain has a zero network; the Store rejects a zero
        // source network, so the exact network match also proves registration.
        if(msg.sender!=founder||chains[source.chain].network!=source.network||source.kind==1)revert Unauthorized();
        IInitialConsensusPolicy(networkAdmissions.finalityStore()).installPolicy(source);
    }
    /// @notice A manual/CCIP chain can start before a governed admission. Its
    /// dedicated recovery authority must be received before any pool or command.
    /// The Safe cannot replace this trust root when publishing a new receiver.
    function registerRecoveryAuthority(uint256 chain,address authority,bytes32 expectedRuntime) external {
        if(msg.sender!=founder)revert Unauthorized();
        _receiveRecoveryAuthority(chain,authority,expectedRuntime,false);
    }
    function _receiveRecoveryAuthority(uint256 chain,address authority,bytes32 expectedRuntime,bool canonical) private {
        address gateway=IAdmissionCatalogue(catalogue).chainGateway();
        IChainRecoveryAuthority reader=IChainRecoveryAuthority(authority);
        if(chain==0||chain==block.chainid||gateway==address(0)||recoveryAnchors[chain].authority!=address(0)
            ||authority.code.length==0||expectedRuntime!=authority.codehash||reader.gateway()!=gateway
            ||reader.remoteChainId()!=chain||reader.recoveryProofVersion()!=keccak256("LIQUIDHUB_RECEIVER_RECOVERY_V2"))
            revert InvalidPublication();
        recoveryAnchors[chain]=RecoveryAnchor(authority,expectedRuntime,canonical);
        emit RecoveryAuthorityRegistered(chain,authority,expectedRuntime,canonical);
    }
    function assertRecoveryAuthority(uint256 chain,address operationalReceiver) public view returns(address) {
        RecoveryAnchor memory a=recoveryAnchors[chain];
        if(a.authority==address(0)||a.authority.codehash!=a.runtimeHash
            ||IChainRecoveryAuthority(a.authority).gateway()!=IAdmissionCatalogue(catalogue).chainGateway()
            ||IChainRecoveryAuthority(a.authority).remoteChainId()!=chain
            ||(!a.canonical&&a.authority==operationalReceiver))revert InvalidPublication();
        return a.authority;
    }
    function completeRemoteNetwork(uint256 chain,address receiver,address checkpoint)external{
        if(msg.sender!=address(networkAdmissions))revert Unauthorized();
        if(recoveryAnchors[chain].authority==address(0))_receiveRecoveryAuthority(chain,receiver,receiver.codehash,true);
        IRemoteCataloguePublication(catalogue).publishChainReceiver(chain,receiver,receiver.codehash);
        IExposureChainInstallation(networkAdmissions.exposureHub()).stageChain(chain,checkpoint);
    }
    function recordRemoteMirror(address mirror)external{
        if(msg.sender!=address(networkAdmissions)||mirror.code.length==0)revert Unauthorized();
        canonicalFactories[mirror]=true;canonicalValidators[mirror]=true;
    }

    /// @notice Installation-only execution program selected by an adopted
    /// model/core. Native models return zero; callers never supply a free target.
    /// @notice Founder action once per chain; subsequent pool installations need
    /// no founder signature. A remote chain still needs independent state proof.
    function registerChainSafe(uint256 chainId, address safe, address treasury, bytes32 network, address verifier) external {
        if (msg.sender != founder || chainId == 0 || safe == address(0) || treasury == address(0)
            || network == 0 || chains[chainId].companySafe != address(0)) revert Unauthorized();
        if (chainId == block.chainid) {
            if (safe != founder || safe.code.length == 0 || treasury.code.length == 0 || verifier != address(0))
                revert InvalidPublication();
            ICompanyBoundTreasury t=ICompanyBoundTreasury(treasury);
            if(!t.configurationSealed() || t.company()!=safe || t.rescueSafe()!=safe) revert InvalidPublication();
        } else if (verifier.code.length==0||(!verifierImplementations[verifier.codehash]
            &&(address(networkAdmissions)==address(0)||networkAdmissions.verifier()!=verifier))) revert InvalidPublication();
        chains[chainId] = Chain(safe, treasury, network, verifier, verifier.codehash);
        emit ChainSafeRegistered(chainId, safe, network);
    }

    function recordCanonicalDeployment(address deployed, bool validator) external {
        if (msg.sender != canonicalDeployer || deployed.code.length == 0) revert Unauthorized();
        if (validator) canonicalValidators[deployed] = true;
        else canonicalFactories[deployed] = true;
    }

    function publish(T.Action action, bytes calldata data) external returns (bytes32 id) {
        if (!installationSealed || T.companyCodeAction(action) || data.length == 0 || data.length > 16384 || !_publication(action)) revert InvalidPublication();
        id = keccak256(abi.encode(block.chainid, address(this), action, data));
        if (_candidates[id].publishedAt != 0) return id;
        _candidates[id] = Candidate(action, data, uint64(block.timestamp));
        candidateIds.push(id);
        emit CandidatePublished(id, action, uint64(block.timestamp), data);
    }

    function candidate(bytes32 id) external view returns (Candidate memory) { return _candidates[id]; }

    /// @notice Chain of the reviewed candidate tied to a pool request in either voting mode.
    function candidateChain(T.Action action, bytes calldata payload) external view returns (uint256 chain) {
        bytes memory data = this.validate(action, payload);
        if (action == T.Action.AdmitChainReceiver) return networkAdmissions.candidateChain(data);
        if (action == T.Action.AdmitAssetConfiguration) return abi.decode(data,(AssetConfiguration)).chainId;
        if (action != T.Action.AdmitFinalityVerifier
            && action != T.Action.AdmitNetworkPolicy) revert InvalidPublication();
        if (data.length < 32) revert InvalidPublication();
        chain=abi.decode(data,(uint256));
        if (chain == 0) revert InvalidPublication();
    }

    function validate(T.Action action, bytes calldata payload) external view returns (bytes memory data) {
        if (T.companyCodeAction(action) || !_publication(action) || payload.length != 32) revert InvalidPublication();
        bytes32 id = abi.decode(payload, (bytes32));
        Candidate storage c = _candidates[id];
        if (!installationSealed || c.publishedAt == 0 || c.action != action || consumed[id]
            || block.timestamp < uint256(c.publishedAt) + REVIEW) revert InvalidPublication();
        return c.data;
    }

    function validateCandidate(T.Action action, bytes calldata payload) external view {
        this.assertPublication(action, this.validate(action, payload));
    }

    function consume(T.Action action, bytes calldata payload) public returns (bytes memory data) {
        if (msg.sender != catalogue) revert Unauthorized();
        data = this.validate(action, payload);
        this.assertPublication(action, data);
        consumed[abi.decode(payload, (bytes32))] = true;
        if (action == T.Action.AdmitAssetConfiguration) {
            AssetConfiguration memory a = abi.decode(data, (AssetConfiguration));
            bytes32 key = keccak256(a.descriptor);
            if (a.chainId == 0 || a.descriptor.length == 0 || a.descriptor.length > 12288 || a.evidence == 0
                || admittedDependencies[key] || chains[a.chainId].companySafe == address(0)) revert InvalidPublication();
            admittedDependencies[key] = true;
            _dependencyDescriptors[key] = a.descriptor;
        } else if(action==T.Action.AdmitChainReceiver){
            networkAdmissions.installNetwork(data);
        } else if(action==T.Action.AdmitFinalityVerifier){
            (uint256 chain,bytes32 network,address client,bytes32 hash,bytes32 version)=abi.decode(data,(uint256,bytes32,address,bytes32,bytes32));
            IFinalityClientAdmission(networkAdmissions.finalityStore()).installVerifierPolicy(chain,network,client,hash,version);
        } else if(action==T.Action.AdmitNetworkPolicy){
            networkAdmissions.installNetworkPolicy(data);
        }
    }

    function execute(T.Action action, bytes calldata payload) external {
        consume(action, payload);

    }

    function quarantine(bytes32 id) external returns(bytes32 key,uint64 until) {
        if (msg.sender != catalogue) revert Unauthorized();
        key = treasuryInstallationGuard.quarantineKey(catalogue,id);
        if (safeQuarantineUsed[key]) revert Unauthorized();
        safeQuarantineUsed[key] = true;
        until = uint64(block.timestamp + 10 days);
        safeQuarantineUntil[key] = until;
    }

    function isQuarantined(bytes32 id) external view returns (bool) {
        return block.timestamp < safeQuarantineUntil[treasuryInstallationGuard.quarantineKey(catalogue,id)];
    }

    function assertPublication(T.Action a, bytes calldata data) external view {
        if (T.companyCodeAction(a)) revert InvalidPublication();
        if (a == T.Action.AdmitAssetConfiguration) {
            AssetConfiguration memory v = abi.decode(data, (AssetConfiguration));
            if (chains[v.chainId].companySafe == address(0) || v.descriptor.length == 0 || v.descriptor.length > 12288
                || v.evidence == 0 || admittedDependencies[keccak256(v.descriptor)]) revert InvalidPublication();
            // V1 begins with an ABI offset for its string field. Future
            // dossiers begin with an independently published schema id.
            if (v.descriptor.length >= 64) {
                uint256 marker;
                bytes memory raw = v.descriptor;
                assembly ("memory-safe") { marker := mload(add(raw, 64)) }
                if (marker > 12288) {
                    _assertFamilyAssets(v);
                    return;
                }
            }
            T.AssetDependencies memory d = abi.decode(v.descriptor, (T.AssetDependencies));
            if (keccak256(abi.encode(d)) != keccak256(v.descriptor)
                || keccak256(bytes(d.schema)) != keccak256("LIQUIDHUB_ASSETS_V1")
                || d.chainId != v.chainId || d.treasury != chains[v.chainId].treasury
                || d.dexFactory == address(0) || d.positionManager == address(0) || d.swapRouter == address(0)
                || d.token0 == address(0) || d.token0 >= d.token1 || d.dexPool == address(0)
                || d.feed0 == address(0) || d.feed1 == address(0) || d.maxAge0 == 0 || d.maxAge1 == 0
                || d.fee == 0 || d.fee > (d.profile == T.Profile.EXPOSED ? 3000 : 1000)
                || d.decimals0 > 18 || d.decimals1 > 18
                || (d.profile == T.Profile.DN && (d.aavePool == address(0)
                    || d.aTokenCollateral == address(0) || d.variableDebtVolatile == address(0)))) revert InvalidPublication();
        } else if(a==T.Action.AdmitChainReceiver){
            if(address(networkAdmissions)==address(0))revert InvalidPublication();
            networkAdmissions.assertNetworkCandidate(data);
        } else if(a==T.Action.AdmitFinalityVerifier){
            if(data.length!=160||address(networkAdmissions)==address(0))revert InvalidPublication();
            (uint256 chain,bytes32 network,address client,bytes32 hash,bytes32 version)=abi.decode(data,(uint256,bytes32,address,bytes32,bytes32));
            if(chain==block.chainid||chains[chain].companySafe==address(0)||chains[chain].network!=network)revert InvalidPublication();
            IFinalityClientAdmission(networkAdmissions.finalityStore()).assertVerifierPolicy(chain,network,client,hash,version);
        } else if(a==T.Action.AdmitNetworkPolicy){
            if(address(networkAdmissions)==address(0))revert InvalidPublication();
            networkAdmissions.assertNetworkPolicy(data);
        } else revert InvalidPublication();
    }

    function _assertFamilyAssets(AssetConfiguration memory v) private view {
        T.FamilyAssetDependencies memory d = abi.decode(v.descriptor, (T.FamilyAssetDependencies));
        FamilySchema memory family = familySchemas[d.schema];
        (T.ModelPublication memory model, bool active,) = IAdmissionCatalogue(catalogue).model(d.modelId);
        if (family.verifier == address(0) || family.verifier.codehash != family.codeHash
            || family.protocolId != d.protocolId || !active || model.protocolId != d.protocolId
            || model.chainId != d.chainId || model.profile != d.profile
            || keccak256(abi.encode(d)) != keccak256(v.descriptor)
            || d.chainId != v.chainId || d.treasury != chains[v.chainId].treasury
            || d.token0 == address(0) || d.token0 >= d.token1 || d.dexPool == address(0)
            || d.feed0 == address(0) || d.feed1 == address(0)
            || d.maxAge0 == 0 || d.maxAge1 == 0 || d.decimals0 > 18 || d.decimals1 > 18
            || d.dexFeePips == 0 || d.dexFeePips > (d.profile == T.Profile.EXPOSED ? 3000 : 1000)
            || d.venueData.length == 0
            || (d.profile == T.Profile.DN && (d.aavePool == address(0)
                || d.aTokenCollateral == address(0) || d.variableDebtVolatile == address(0))))
            revert InvalidPublication();
        try IFamilyAssetVerifier(family.verifier).assertDependencies(v.descriptor) returns (bool valid) {
            if (!valid) revert InvalidPublication();
        } catch { revert InvalidPublication(); }
    }

    function dependencyDescriptor(bytes32 key) external view returns (bytes memory) { return _dependencyDescriptors[key]; }
    function externalDependenciesApproved(bytes32 protocolId, bytes calldata descriptor) external view returns (bool) {
        return IAdmissionCatalogue(catalogue).externalAddressReview().descriptorApproved(protocolId, descriptor);
    }
    function assertFactoryBindings(address factory)external view{
        if(!treasuryInstallationGuard.validFactoryBindings(factory,catalogue,founder))revert InvalidPublication();
    }

    function assertCompanySource(address[6]calldata actors,address[2]calldata tokens,address treasury,address safe)external view{
        treasuryInstallationGuard.assertCompanySource(msg.sender,actors,tokens,treasury,safe);
    }
    function assertAssetPolicy(address token,address feed,uint32 age,bytes calldata path,uint256 input,uint256 minUsdc,uint64 cooldown,uint16 slippage)external view returns(uint24){
        return treasuryInstallationGuard.assertAssetPolicy(msg.sender,token,feed,age,path,input,minUsdc,cooldown,slippage);
    }

    function _publication(T.Action a) private pure returns (bool) {
        return a == T.Action.AdmitChainReceiver || a == T.Action.AdmitAssetConfiguration
            || a == T.Action.AdmitFinalityVerifier || a == T.Action.AdmitNetworkPolicy;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {DeployNetworkAdmissions} from "../script/DeployNetworkAdmissions.s.sol";
import {FuturePoolFactory,FutureSuiteValidator,FutureStrategyEngine} from "./FutureContractFamily.sol";
import {
    GovernanceNetworkAdmissions as Module,
    RemoteMirrorDeployer
} from "../src/remote/GovernanceNetworkAdmissions.sol";
import {GovernanceRemoteFamilyMirror as Mirror,IRemoteFamilyInstallerPort} from "../src/remote/GovernanceRemoteFamilyMirror.sol";
import {CompanyRemoteFamilyPolicy} from "../src/remote/CompanyRemoteFamilyPolicy.sol";
import {GovernanceNetworkPolicyBook as Policies} from "../src/remote/GovernanceNetworkPolicyBook.sol";
import {
    GovernanceAdmissionRegistry as A,
    IRemoteNetworkAdmissions
} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {GovernanceTreasuryInstallationGuard} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {PoolCatalogue} from "liquidhub-governance/PoolCatalogue.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {GovernanceExposureJournal} from "liquidhub-governance/GovernanceExposureJournal.sol";
import {GovernanceMembership} from "liquidhub-governance/GovernanceMembership.sol";
import {IGovernanceExposureJournal} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {GovernanceChainGateway as Gateway} from "liquidhub-governance/GovernanceChainGateway.sol";
import {
    GovernanceCommandJournal,
    ICommandCatalogue
} from "liquidhub-governance/multichain/GovernanceCommandJournal.sol";
import {GovernanceCheckpointJournal} from "liquidhub-governance/multichain/GovernanceCheckpointJournal.sol";
import {MultichainExposureHub} from "liquidhub-governance/multichain/MultichainExposureHub.sol";
import {GovernanceChainActivationGate, IActivationMembership} from "liquidhub-governance/multichain/GovernanceChainActivationGate.sol";
import {ICanonicalExposureHistory} from "liquidhub-governance/multichain/GovernanceCrossChainTypes.sol";
import {GovernanceMultichainFactory} from "liquidhub-governance/multichain/GovernanceMultichainFactory.sol";
import {GovernanceCrossChainTypes as C} from "liquidhub-governance/multichain/GovernanceCrossChainTypes.sol";
import {FinalizedCheckpointReceiver} from "liquidhub-governance/multichain/FinalizedCheckpointReceiver.sol";
import {CanonicalFinalityStore} from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {CanonicalComponentDeployer as Deployer} from "liquidhub-governance/multichain/CanonicalComponentDeployer.sol";
import {CanonicalComponentProof} from "liquidhub-governance/multichain/CanonicalComponentProof.sol";
import {FinalizedStateProofVerifier as V} from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {ReceivedCodeIdentity} from "liquidhub-governance/ReceivedCodeIdentity.sol";
import {RemoteNetworkTypes as N} from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {RollupStateOracle as O} from "liquidhub-governance/multichain/RollupStateOracle.sol";
import {GovernanceCCIPMessage as Message} from "liquidhub-governance/GovernanceChainReceiver.sol";
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";
import {UniswapV3SuiteValidator} from "../src/UniswapV3SuiteValidator.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {IStartupFeed,IStartupMarket} from "../src/NativeV3StartupValidation.sol";
import {V3TickMath} from "../src/V3TickMath.sol";
import {FactoryTypes as F, IPoolSuiteValidator} from "../src/FactoryTypes.sol";
import {NativeV3Dossier} from "../src/NativeV3Dossier.sol";
import {RemoteFamilyMirrorConstructor} from "../src/remote/RemoteFamilyMirrorConstructor.sol";
import {SequencerCheckedAggregator} from "standard/SequencerCheckedAggregator.sol";

contract NetworkDependencyBoundary {
    function decimals() external pure returns(uint8){return 6;}
    function feeAmountTickSpacing(uint24) external pure returns(int24){return 10;}
    function marker() external pure returns (bytes32) {
        return bytes32("fixture dependency");
    }
}
contract NetworkUnderlyingFeedBoundary {
    function decimals() external pure returns(uint8){return 8;}
}

contract AlternateComponentFixture {}
contract AlternateSourceInstallerFixture {
    function install(G.Profile profile) external returns(F.Suite memory s){
        // This Source family creates the vault first and the pause controller last.
        s.vault=address(new AlternateComponentFixture());
        s.engine=address(new AlternateComponentFixture());
        s.rangeManager=address(new AlternateComponentFixture());
        s.module=address(new AlternateComponentFixture());
        s.rebate=address(new AlternateComponentFixture());
        s.pause=address(new AlternateComponentFixture());
        if(profile==G.Profile.DN)s.hedge=address(new AlternateComponentFixture());
    }
}
abstract contract AlternateLayoutFixture is IRemoteFamilyInstallerPort {
    AlternateSourceInstallerFixture public immutable sourceInstaller=new AlternateSourceInstallerFixture();
    bool private invalid;
    bytes32 private futureTarget;
    function setInvalid() external {invalid=true;}
    function receiveFutureTarget(uint256 chain,address coordinator,F.PlanTarget calldata target)external{futureTarget=keccak256(abi.encode(chain,coordinator,target));}
    function futureTargetsValid(uint256 chain,address coordinator,F.PlanTarget calldata target)external view returns(bool){
        return futureTarget==keccak256(abi.encode(chain,coordinator,target));
    }
    function dossierTerms(uint256 chain,address founder,address treasury,address,G.Profile,bytes calldata raw)
        external view returns(bool,bytes32,bytes32){
        F.PoolConfig memory c=abi.decode(raw,(F.PoolConfig));
        return (!invalid&&c.instanceId!=0&&G.validPoolCommission(c.commissionBps),F.economicHash(chain,founder,treasury,c),
            keccak256(abi.encode("FUTURE_ROUTES",c.liquidityRoutes)));
    }
    function predictInstallation(bytes32,address,address,bytes32,G.Profile profile,bytes calldata)
        external view returns(address installer,F.Suite memory s){
        installer=address(sourceInstaller);
        s.vault=F.predictedComponent(installer,1);
        s.engine=F.predictedComponent(installer,2);
        s.rangeManager=F.predictedComponent(installer,3);
        s.module=F.predictedComponent(installer,4);
        s.rebate=F.predictedComponent(installer,5);
        s.pause=invalid?s.vault:F.predictedComponent(installer,6);
        if(profile==G.Profile.DN)s.hedge=F.predictedComponent(installer,7);
    }
}
contract FutureInstallerPortMock is AlternateLayoutFixture {
    bytes32 public constant protocolId=bytes32("FUTURE_V3");
}

contract SushiCustomInstallerPortFixture is AlternateLayoutFixture {
    bytes32 public constant protocolId=bytes32("SUSHISWAP_V3");
}
contract FutureTwoTokenInstallerPortMock is AlternateLayoutFixture {
    bytes32 public constant protocolId=bytes32("FUTURE_2TOKEN");
}

/// @dev Only the shared authority ABI is needed to prove that a future DEX
/// can be received without a V3 NFT position manager. Its full venue adapter
/// and pool execution contracts are deliberately future work.
contract FutureTwoTokenValidatorBoundary {
    F.ChainBindings private _bindings;
    address public immutable marketRisk;
    address public immutable dependencyRegistry;
    bytes32 public constant protocolId=bytes32("FUTURE_2TOKEN");
    bytes32 public immutable configurationDomain;
    constructor(F.ChainBindings memory b,address risk,address registry){
        _bindings=b;marketRisk=risk;dependencyRegistry=registry;
        configurationDomain=keccak256("future two-token configuration");
    }
    function chainBindings()external view returns(F.ChainBindings memory){return _bindings;}
}

contract NetworkSingletonBoundary {
    function singletonMarker() external pure returns (bytes32) {
        return bytes32("fixture singleton");
    }
}

contract NetworkSafeProxyBoundary {
    address internal singleton;

    constructor(address value) {
        singleton = value;
    }
}

contract NetworkTreasuryBoundary {
    function assetSealed(address) external pure returns(bool){return false;}
    address public immutable company;
    address public immutable rescueSafe;

    constructor(address safe) {
        company = safe;
        rescueSafe = safe;
    }

    function configurationSealed() external pure returns (bool) {
        return true;
    }
}

/// @dev The received coordinator's finalized package export is an explicit
/// constructor/consensus boundary here. Native initialization/operations use
/// the real coordinator in RemotePoolCoordinatorFork.t.sol, separately.
contract NetworkCoordinatorExportBoundary {
    mapping(bytes32 => bytes32) public commitments;
    N.Config internal config;

    constructor(N.Config memory c) {
        config = c;
    }

    function approveCompanyModel(G.ModelPublication calldata p,F.ChainBindings calldata b) external {
        require(msg.sender==config.companySafe);
        commitments[N.companyModelKey(keccak256(abi.encode(p)))]=keccak256(abi.encode(p,b));
    }

    function publish(N.Components calldata n) external {
        commitments[N.networkKey(config.chainId, config.network, address(this))] = keccak256(abi.encode(config, n));
    }
}

contract NetworkRootDeliveryBoundary {
    function deliver(CanonicalFinalityStore s, address observer, O.Root memory root) external {
        s.ccipReceive(
            Message.Inbound(
                keccak256(abi.encode(root)),
                5009297550715157269,
                abi.encode(observer),
                abi.encode(block.chainid, address(s), root),
                new Message.TokenAmount[](0)
            )
        );
    }
}

/// @dev Identity-only fixture for the one-time, post-launch proof port. A
/// production adapter must additionally implement and validate actual proofs.
contract FutureStateProofIdentityBoundary {
    address public immutable rootStore;
    uint256 public immutable sourceChainId;
    bytes32 public immutable sourceNetwork;
    bytes32 public constant proofAdapterVersion = keccak256("LIQUIDHUB_STATE_PROOF_ADAPTER_V1");

    constructor(address store, uint256 chain, bytes32 network) {
        rootStore = store;
        sourceChainId = chain;
        sourceNetwork = network;
    }
}

/// @notice Real MPT provenance + Registry consume + remote model composition.
/// No RPC or production state writes. Account/storage trie roots are consensus
/// fixtures authenticated at the router boundary, never production root setters.
contract GovernanceNetworkAdmissionsTest is Test {
    bytes32 internal constant HOME = keccak256("canonical Arbitrum fixture");
    bytes32 internal constant REMOTE = keccak256("canonical Base fixture");
    bytes32 internal constant TEMPLATE = keccak256("received native pool constructors");
    bytes32 internal constant PROTOCOL = bytes32("SUSHISWAP_V3");

    function _modelConfig() private pure returns (F.PoolConfig memory config) {
        config.maxPoolTvlUsd = 5_000_000;
    }

    address public constant founder = address(0xF001);
    bytes32[] internal roles;
    bytes[] internal prefixes;
    Deployer internal sourceDeployer;
    Deployer internal referenceDeployer;
    PoolCatalogue internal catalogue;
    A internal admissions;
    Module internal module;
    Policies internal policyBook;
    CanonicalComponentProof internal provenance;
    CanonicalFinalityStore internal roots;
    GovernanceMultichainFactory internal factory;
    MultichainExposureHub internal hub;
    GovernanceChainActivationGate internal activationGate;
    NetworkRootDeliveryBoundary internal router;
    GovernanceCommandJournal internal commands;
    GovernanceCheckpointJournal internal membershipExport;
    N.Config internal cfg;
    N.Components internal components;
    F.ChainBindings internal bindings;
    NetworkCoordinatorExportBoundary internal coordinator;
    GovernanceCheckpointJournal internal exporter;
    ReceivedCodeIdentity internal identities;
    NetworkSafeProxyBoundary internal safe;
    NetworkSingletonBoundary internal singleton;
    address internal dependency;
    address internal nativeUnderlying;
    address internal dex;
    address internal manager;
    address internal dexRouter;
    address internal treasury;
    ApprovedPoolFactory internal sourceFactory;
    UniswapV3SuiteValidator internal validator;
    UniswapV3MarketRisk internal risk;
    bytes internal validatorArgs;
    G.ModelPublication internal remoteModel;
    O.Source internal policy;
    uint64 internal nonce;
    bytes32 internal certificate;
    mapping(address => bytes32) internal componentRoles;
    mapping(address => bytes) internal componentArguments;
    mapping(address => bytes32) internal componentPrefixes;

    struct StateAndProof {
        V.State state;
        bytes[] storageProof;
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _leaves() internal view returns (bytes32[] memory x) {
        x = new bytes32[](8);
        for (uint256 i; i < roles.length; ++i) {
            x[i] = keccak256(abi.encode(roles[i], keccak256(prefixes[i])));
        }
    }
    function _nativeRoots() private pure returns(bytes32[3] memory){
        return [TEMPLATE,keccak256("portable DN template"),keccak256("portable STABLE template")];
    }

    function _root(bytes32[] memory x) internal pure returns (bytes32) {
        for (uint256 n = x.length; n > 1; n /= 2) {
            for (uint256 i; i < n; i += 2) {
                x[i / 2] = _pair(x[i], x[i + 1]);
            }
        }
        return x[0];
    }

    function _codeProof(uint256 index) internal view returns (bytes32[] memory p) {
        bytes32[] memory x = _leaves();
        p = new bytes32[](3);
        for (uint256 n = 8; n > 1; n /= 2) {
            p[n == 8 ? 0 : n == 4 ? 1 : 2] = x[index ^ 1];
            for (uint256 i; i < n; i += 2) {
                x[i / 2] = _pair(x[i], x[i + 1]);
            }
            index /= 2;
        }
    }

    function _index(bytes32 role) internal view returns (uint256) {
        for (uint256 i; i < roles.length; ++i) {
            if (roles[i] == role) return i;
        }
        revert();
    }

    function _deploy(bytes32 role, bytes memory args, bytes32 salt) internal returns (address made) {
        uint256 i = _index(role);
        made = sourceDeployer.deploy(role, prefixes[i], args, salt, _codeProof(i));
        componentRoles[made] = role;
        componentArguments[made] = args;
        componentPrefixes[made] = keccak256(prefixes[i]);
    }

    function _remember(address made, bytes32 role, bytes memory args) internal {
        componentRoles[made] = role;
        componentArguments[made] = args;
        componentPrefixes[made] = keccak256(prefixes[_index(role)]);
    }

    function setUp() public {
        vm.chainId(42161);
        vm.warp(100 days);
        vm.etch(founder, hex"00");
        dependency = address(new NetworkDependencyBoundary());
        nativeUnderlying = address(new NetworkUnderlyingFeedBoundary());
        dex = address(new NetworkDependencyBoundary());
        manager = address(new NetworkDependencyBoundary());
        dexRouter = address(new NetworkDependencyBoundary());
        singleton = new NetworkSingletonBoundary();
        for (uint256 i; i < 32; ++i) {
            safe = new NetworkSafeProxyBoundary(address(singleton));
            if (
                uint8(keccak256(abi.encodePacked(address(safe)))[0]) >> 4
                    != uint8(keccak256(abi.encodePacked(address(singleton)))[0]) >> 4
            ) break;
        }
        identities = _identities();
        treasury = address(new NetworkTreasuryBoundary(address(safe)));
        roles.push("REMOTE_COORDINATOR");
        prefixes.push(type(NetworkCoordinatorExportBoundary).creationCode);
        roles.push("STATE_VERIFIER");
        prefixes.push(type(V).creationCode);
        roles.push("CHECKPOINT_JOURNAL");
        prefixes.push(type(GovernanceCheckpointJournal).creationCode);
        roles.push("V3_FACTORY");
        prefixes.push(type(ApprovedPoolFactory).creationCode);
        roles.push("V3_VALIDATOR");
        prefixes.push(type(UniswapV3SuiteValidator).creationCode);
        roles.push("MARKET_RISK");
        prefixes.push(type(UniswapV3MarketRisk).creationCode);
        roles.push("NATIVE_USD_FEED");
        prefixes.push(type(SequencerCheckedAggregator).creationCode);
        roles.push("PROTECTED_TEMPLATES");
        prefixes.push(abi.encode(_nativeRoots()));
        bytes32 creationRoot = _root(_leaves());
        referenceDeployer = new Deployer(creationRoot);
        catalogue = new PoolCatalogue(founder, address(this), new GovernanceTreasuryInstallationGuard());
        vm.mockCall(address(this), abi.encodeWithSignature("catalogue()"), abi.encode(address(catalogue)));
        catalogue.configureGovernance(address(this));
        admissions = catalogue.admissionRegistry();
        Gateway gateway = new Gateway(address(this), address(catalogue), dependency);
        catalogue.configureChainGateway(address(gateway));
        commands = new GovernanceCommandJournal(gateway, ICommandCatalogue(address(catalogue)));
        GovernanceExposureJournal journal = new GovernanceExposureJournal(address(this));
        membershipExport = new GovernanceCheckpointJournal(address(journal), address(0), HOME);
        router = new NetworkRootDeliveryBoundary();
        roots = new CanonicalFinalityStore(address(this), address(0xE1), address(router));
        hub = new MultichainExposureHub(address(this), ICanonicalExposureHistory(address(journal)));
        hub.configure(address(admissions));
        roots.configureExposureHub(address(hub));
        roots.configureAdmissions(address(admissions));
        factory = new GovernanceMultichainFactory(address(admissions), roots);
        GovernanceMembership activationMembers = new GovernanceMembership(founder, address(0xF002), address(this), IGovernanceExposureJournal(address(journal)));
        activationGate = new GovernanceChainActivationGate(hub, IActivationMembership(address(activationMembers)));
        hub.configureActivationGate(address(activationGate));
        hub.sealInstallation();
        CompanyRemoteFamilyPolicy familyPolicy=new CompanyRemoteFamilyPolicy(address(admissions),creationRoot,roots,HOME);
        RemoteMirrorDeployer mirrors_ = new RemoteMirrorDeployer(address(this), address(admissions),familyPolicy);
        module = new Module(
            admissions,
            factory,
            referenceDeployer,
            identities,
            address(hub),
            address(commands),
            address(membershipExport),
            HOME,
            mirrors_
        );
        policyBook = module.policyBook();
        mirrors_.configureOwner(address(module));
        mirrors_.mirrorConstructor().proveNativeTemplates(_nativeRoots(),_codeProof(_index("PROTECTED_TEMPLATES")));
        provenance = module.componentProof();
        admissions.configureNetworkAdmissions(IRemoteNetworkAdmissions(address(module)));
        bytes32[] memory templates = new bytes32[](4);
        templates[0] = TEMPLATE;
        templates[1] = keccak256("local exposed template");
        templates[2] = _nativeRoots()[1];
        templates[3] = _nativeRoots()[2];
        bytes32[] memory venue = new bytes32[](1);
        venue[0] = keccak256("received venue");
        admissions.configure(templates, new bytes32[](0), address(this), venue, keccak256("received USD feeds"), bytes32(0));
        address homeTreasury = address(new NetworkTreasuryBoundary(founder));
        vm.prank(founder);
        admissions.registerChainSafe(42161, founder, homeTreasury, HOME, address(0));
        // Treat every remote-network test below as an extension made only
        // after the founding governance has been sealed and launched.
        admissions.seal();
        address proofVerifier = address(factory.verifier());
        vm.prank(founder);
        admissions.registerChainSafe(8453, address(safe), treasury, REMOTE, proofVerifier);
        vm.prank(founder);
        policyBook.registerChainUsdFeedsRoot(8453, keccak256("USD feeds"));
        vm.prank(founder);
        policyBook.registerChainSequencerFeed(8453, dependency);
        vm.prank(founder);
        policyBook.registerChainNativeOracle(8453,dependency,nativeUnderlying,3600);
        O.Source memory home = O.Source(42161, HOME, 2, address(this), address(this).codehash);
        vm.prank(founder);
        admissions.registerChainConsensus(home);
        // Synthetic received-network fixture: lifecycle receipts require a
        // nonrevocable authority. A real Base OP anchor is intentionally
        // rejected until an independently pinned irreversible client exists.
        policy = O.Source(8453, REMOTE, 2, address(this), address(this).codehash);
        vm.prank(founder);
        admissions.registerChainConsensus(policy);
        vm.prank(founder);
        admissions.registerChainTransportAdapter(8453, address(router), address(router).codehash, keccak256(abi.encode(home)));
        vm.prank(founder);
        admissions.registerChainRisk(8453, address(0), address(0), keccak256(abi.encode(new bytes32[](0))));
        catalogue.sealInstallation();
        cfg.chainId = 8453;
        cfg.network = REMOTE;
        cfg.sourceChainId = 42161;
        cfg.sourceNetwork = HOME;
        cfg.sourceGovernance = address(this);
        cfg.sourceCatalogue = address(catalogue);
        cfg.sourceGateway = address(gateway);
        cfg.sourceCommandJournal = address(commands);
        cfg.sourceCommandJournalCodeHash = address(commands).codehash;
        cfg.founder = founder;
        cfg.companySafe = address(safe);
        cfg.settlementUsdc = dependency;
        cfg.wrappedNative = dependency;
        cfg.nativeOraclePolicyHash = keccak256(abi.encode(dependency,nativeUnderlying,dependency,uint256(3600)));
        cfg.nativeConversionFee = 500;
        cfg.creationRoot = creationRoot;
        cfg.ethereumStateOracle = address(0xE1);
        cfg.ccipRouter = address(router);
        cfg.homeConsensusPolicyHash = keccak256(abi.encode(home));
        cfg.sourceMembershipJournal = address(membershipExport);
        cfg.sourceMembershipJournalCodeHash = address(membershipExport).codehash;
        vm.chainId(8453);
        sourceDeployer = new Deployer(creationRoot);
        cfg.componentDeployer = address(sourceDeployer);
        cfg.finalityStore = address(new CanonicalFinalityStore(address(this), address(0xE1), address(router)));
        cfg.commandVerifier = _deploy("STATE_VERIFIER", abi.encode(cfg.finalityStore), bytes32("source verifier"));
        cfg.settlementUsdFeed = _deploy("NATIVE_USD_FEED", abi.encode(nativeUnderlying,dependency,uint256(3600)), bytes32("native feed"));
        coordinator = NetworkCoordinatorExportBoundary(
            _deploy("REMOTE_COORDINATOR", abi.encode(cfg), bytes32("source coordinator"))
        );
        components.registry = dependency;
        components.voting = dependency;
        components.exposure = address(new GovernanceExposureJournal(address(coordinator)));
        components.treasury = treasury;
        components.nativeUsdFeed = cfg.settlementUsdFeed;
        components.settlementUsdFeed=components.nativeUsdFeed;
        for (uint256 i; i < 32; ++i) {
            exporter = GovernanceCheckpointJournal(
                _deploy("CHECKPOINT_JOURNAL", abi.encode(components.exposure, address(0), REMOTE), bytes32(i + 1))
            );
            if (
                uint8(keccak256(abi.encodePacked(address(exporter)))[0]) >> 4
                    != uint8(keccak256(abi.encodePacked(address(coordinator)))[0]) >> 4
            ) break;
        }
        components.checkpointJournal = address(exporter);
        coordinator.publish(components);
        risk = UniswapV3MarketRisk(_deploy("MARKET_RISK", abi.encode(components.registry), bytes32("source risk")));
        bindings = F.ChainBindings(
            founder,
            address(coordinator),
            components.registry,
            components.voting,
            components.exposure,
            treasury,
            dex,
            manager,
            dexRouter,
            dependency,
            components.nativeUsdFeed,
            address(safe)
        );
        validatorArgs = abi.encode(
            bindings, keccak256("USD feeds"), bytes32(0), dependency, risk, address(0), address(0), new bytes32[](0)
        );
        uint256 vi = _index("V3_VALIDATOR");
        vm.prank(address(coordinator));
        validator = UniswapV3SuiteValidator(
            sourceDeployer.deploySuiteComponent(
                prefixes[vi], validatorArgs, bytes32("validator"), _codeProof(vi), true, PROTOCOL, address(coordinator)
            )
        );
        _remember(address(validator), "V3_VALIDATOR", validatorArgs);
        bytes memory fa = abi.encode(address(coordinator), founder, address(coordinator));
        uint256 fi = _index("V3_FACTORY");
        vm.prank(address(coordinator));
        sourceFactory = ApprovedPoolFactory(
            sourceDeployer.deploySuiteComponent(
                prefixes[fi], fa, bytes32("factory"), _codeProof(fi), false, PROTOCOL, address(coordinator)
            )
        );
        _remember(address(sourceFactory), "V3_FACTORY", fa);
        F.PoolConfig memory c = _modelConfig();
        c.commissionBps = 1000;
        remoteModel = G.ModelPublication(
            keccak256("remote exposed model"),
            8453,
            PROTOCOL,
            address(sourceFactory),
            address(sourceFactory).codehash,
            address(validator),
            address(validator).codehash,
            TEMPLATE,
            validator.economicHash(c),
            validator.configurationDomain(),
            0,
            0,
            G.Profile.EXPOSED
        );
        vm.chainId(42161);
    }

    function _identities() internal returns (ReceivedCodeIdentity) {
        bytes32[] memory ids = new bytes32[](5);
        ReceivedCodeIdentity.Rule[] memory rules = new ReceivedCodeIdentity.Rule[](5);
        for (uint256 i; i < 5; ++i) {
            ids[i] = bytes32(i + 1);
            address a = i < 3 ? dependency : i == 3 ? address(safe) : address(singleton);
            rules[i] = ReceivedCodeIdentity.Rule(
                a.codehash, uint32(a.code.length), new uint32[](0), new uint8[](0), uint8(i + 1)
            );
        }
        return new ReceivedCodeIdentity(ids, rules);
    }

    function _rlp(bytes memory b) internal pure returns (bytes memory) {
        uint256 n = b.length;
        if (n == 1 && uint8(b[0]) < 128) return b;
        if (n <= 55) return bytes.concat(bytes1(uint8(n + 128)), b);
        if (n < 256) return bytes.concat(hex"b8", bytes1(uint8(n)), b);
        return bytes.concat(hex"b9", bytes2(uint16(n)), b);
    }

    function _list(bytes memory b) internal pure returns (bytes memory) {
        uint256 n = b.length;
        if (n <= 55) return bytes.concat(bytes1(uint8(n + 192)), b);
        if (n < 256) return bytes.concat(hex"f8", bytes1(uint8(n)), b);
        return bytes.concat(hex"f9", bytes2(uint16(n)), b);
    }

    function _storage(bytes32 slot, bytes32 value) internal pure returns (bytes memory) {
        uint256 n = 32;
        uint256 first;
        while (first < 32 && value[first] == 0) {
            ++first;
            --n;
        }
        bytes memory raw = new bytes(n);
        for (uint256 i; i < n; ++i) {
            raw[i] = value[first + i];
        }
        return _list(bytes.concat(_rlp(bytes.concat(hex"20", keccak256(abi.encode(slot)))), _rlp(_rlp(raw))));
    }

    function _account(bytes32 storageRoot, bytes32 codeHash) internal pure returns (bytes memory) {
        return _list(bytes.concat(hex"0180", _rlp(abi.encodePacked(storageRoot)), _rlp(abi.encodePacked(codeHash))));
    }

    function _recordRoot(bytes32 root) internal returns (bytes32 hash) {
        hash = keccak256(abi.encode(root, ++nonce));
        router.deliver(
            roots,
            address(0xE1),
            O.Root(policy, hash, root, nonce, uint64(block.timestamp), uint64(block.timestamp), address(0), false)
        );
    }

    function _single(address account, bytes32 codeHash, bytes32 slot, bytes32 value, bool hasSlot)
        private
        returns (StateAndProof memory p)
    {
        bytes32 storageRoot = keccak256(hex"80");
        if (hasSlot) {
            p.storageProof = new bytes[](1);
            p.storageProof[0] = _storage(slot, value);
            storageRoot = keccak256(p.storageProof[0]);
        }
        bytes memory leaf = _list(
            bytes.concat(
                _rlp(bytes.concat(hex"20", keccak256(abi.encodePacked(account)))), _rlp(_account(storageRoot, codeHash))
            )
        );
        bytes[] memory proof = new bytes[](1);
        proof[0] = leaf;
        p.state = V.State(8453, REMOTE, _recordRoot(keccak256(leaf)), account, codeHash, proof);
    }

    function _double(address a, bytes32 ar, address b, bytes32 br)
        private
        returns (V.State memory x, V.State memory y)
    {
        bytes memory ka = abi.encodePacked(keccak256(abi.encodePacked(a)));
        bytes memory kb = abi.encodePacked(keccak256(abi.encodePacked(b)));
        uint8 ia = uint8(ka[0]) >> 4;
        uint8 ib = uint8(kb[0]) >> 4;
        require(ia != ib, "test keys must differ at first nibble");
        ka[0] = bytes1(uint8(ka[0]) & 15 | 48);
        kb[0] = bytes1(uint8(kb[0]) & 15 | 48);
        bytes memory la = _list(bytes.concat(_rlp(ka), _rlp(_account(ar, a.codehash))));
        bytes memory lb = _list(bytes.concat(_rlp(kb), _rlp(_account(br, b.codehash))));
        bytes memory children;
        for (uint256 i; i < 16; ++i) {
            bytes memory child = hex"80";
            if (i == ia) child = _rlp(abi.encodePacked(keccak256(la)));
            else if (i == ib) child = _rlp(abi.encodePacked(keccak256(lb)));
            children = bytes.concat(children, child);
        }
        bytes memory branch = _list(bytes.concat(children, hex"80"));
        bytes32 hash = _recordRoot(keccak256(branch));
        bytes[] memory pa = new bytes[](2);
        pa[0] = branch;
        pa[1] = la;
        bytes[] memory pb = new bytes[](2);
        pb[0] = branch;
        pb[1] = lb;
        x = V.State(8453, REMOTE, hash, a, a.codehash, pa);
        y = V.State(8453, REMOTE, hash, b, b.codehash, pb);
    }

    function _proveComponent(address component) internal {
        bytes32 key = sourceDeployer.commitmentKey(component);
        StateAndProof memory p = _single(
            address(sourceDeployer),
            address(sourceDeployer).codehash,
            keccak256(abi.encode(key, uint256(0))),
            sourceDeployer.commitments(key),
            true
        );
        provenance.proveComponent(
            p.state,
            CanonicalComponentProof.Component(
                componentRoles[component], component, componentPrefixes[component], componentArguments[component]
            ),
            p.storageProof
        );
    }

    function _proveSafe() internal {
        bytes memory leaf = _storage(0, bytes32(uint256(uint160(address(singleton)))));
        (V.State memory proxy, V.State memory implementation) =
            _double(address(safe), keccak256(leaf), address(singleton), keccak256(hex"80"));
        bytes[] memory storageProof = new bytes[](1);
        storageProof[0] = leaf;
        provenance.proveSafe(
            proxy,
            address(safe).code,
            bytes32(uint256(4)),
            storageProof,
            implementation,
            address(singleton).code,
            bytes32(uint256(5))
        );
    }

    function _networkProof() internal returns (V.State memory s, bytes[] memory p, V.State memory e) {
        bytes32 key = N.networkKey(8453, REMOTE, address(coordinator));
        bytes memory leaf = _storage(keccak256(abi.encode(key, uint256(0))), coordinator.commitments(key));
        p = new bytes[](1);
        p[0] = leaf;
        (s, e) = _double(address(coordinator), keccak256(leaf), address(exporter), keccak256(hex"80"));
    }

    function _prepareNetwork() internal returns (bytes32 id) {
        StateAndProof memory transport = _single(address(router), address(router).codehash, bytes32(0), bytes32(0), false);
        provenance.proveRuntime(transport.state);
        _proveSafe();
        _proveComponent(address(coordinator));
        _proveComponent(cfg.commandVerifier);
        _proveComponent(address(exporter));
        _proveComponent(components.nativeUsdFeed);
        (V.State memory s, bytes[] memory p, V.State memory e) = _networkProof();
        return module.prepareNetwork(cfg, components, address(coordinator), s, p, e);
    }

    function _adopt(G.Action action, bytes memory data) internal returns (bytes32 id) {
        id = admissions.publish(action, data);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        catalogue.applyGovernanceAction(
            action, abi.encode(id), keccak256(abi.encode(id, ++nonce)), uint64(block.timestamp)
        );
        assertTrue(admissions.consumed(id));
    }

    function _installNetwork() internal {
        certificate = _prepareNetwork();
        _adopt(G.Action.AdmitChainReceiver, abi.encode(certificate));
        assertEq(hub.chainCount(), 0);
        _activateNetwork();
        assertEq(module.installedNetwork(8453), certificate);
        assertEq(hub.chainCount(), 1);
        address proofReader=module.canonicalReceiptAdapters(8453);
        assertTrue(factory.isProofReceiver(proofReader));
        (address anchor,bytes32 anchorHash,bool canonical)=admissions.recoveryAnchors(8453);
        assertEq(anchor,proofReader);
        assertEq(anchorHash,proofReader.codehash);
        assertTrue(canonical);
    }

    function _activateNetwork() internal {
        uint64 checkpointTime = uint64(block.timestamp / C.EPOCH * C.EPOCH);
        address wallet = address(0xA11CE);
        vm.chainId(8453);
        (bytes32 key, C.Exposure memory x) = exporter.publishExposure(wallet, checkpointTime);
        vm.chainId(42161);
        StateAndProof memory p = _single(
            address(exporter), address(exporter).codehash,
            keccak256(abi.encode(key, uint256(0))), exporter.commitments(key), true
        );
        V.State memory account = V.State(8453, REMOTE, p.state.blockHash, wallet, keccak256(""), p.state.accountProof);
        hub.submitExposure(8453, wallet, x, FinalizedCheckpointReceiver.Proof(p.state, p.storageProof), account);
        assertTrue(activationGate.prepare(8453, checkpointTime, 16));
        assertTrue(hub.sealEpoch(checkpointTime, 16));
    }

    function _handoff(address component) internal {
        bytes32 key = sourceDeployer.handoffKey(component);
        StateAndProof memory p = _single(
            address(sourceDeployer),
            address(sourceDeployer).codehash,
            keccak256(abi.encode(key, uint256(0))),
            sourceDeployer.commitments(key),
            true
        );
        provenance.proveSuiteHandoff(
            p.state, component, address(coordinator), PROTOCOL, address(coordinator), p.storageProof
        );
    }

    function _runtime(address component) internal {
        StateAndProof memory p = _single(component, component.codehash, 0, 0, false);
        provenance.proveRuntime(p.state);
    }

    function _modelProofs() internal {
        _proveComponent(address(sourceFactory));
        _proveComponent(address(validator));
        _proveComponent(address(risk));
        _runtime(address(sourceFactory));
        _runtime(address(validator));
        _runtime(address(risk));
        _handoff(address(sourceFactory));
        _handoff(address(validator));
        address[3] memory targets = [dex, manager, dexRouter];
        for (uint256 i; i < 3; ++i) {
            address target = targets[i];
            StateAndProof memory p = _single(target, target.codehash, 0, 0, false);
            provenance.proveCode(p.state, target.code, bytes32(i + 1));
        }
    }

    function testConstructorMptProvenanceNetworkConsumptionAndReplayProtection() public {
        assertEq(module.networkCount(), 0);
        certificate = _prepareNetwork();
        assertEq(module.network(certificate).coordinator, address(coordinator));
        bytes32 candidate = admissions.publish(G.Action.AdmitChainReceiver, abi.encode(certificate));
        vm.expectRevert();
        catalogue.validateAction(G.Action.AdmitChainReceiver, abi.encode(candidate));
        vm.warp(block.timestamp + 7 days);
        catalogue.applyGovernanceAction(
            G.Action.AdmitChainReceiver, abi.encode(candidate), keccak256("network decision"), uint64(block.timestamp)
        );
        assertTrue(admissions.consumed(candidate));
        assertEq(module.networkCount(), 1);
        assertEq(module.installedChains(0), 8453);
        assertEq(module.installedNetwork(8453), certificate);
        assertEq(hub.chainCount(), 0);
        assertEq(hub.snapshotTime(), uint64(block.timestamp));
        vm.expectRevert();
        activationGate.prepare(8453, uint64(block.timestamp / C.EPOCH * C.EPOCH), 16);
        _activateNetwork();
        assertEq(hub.chainCount(), 1);
        assertEq(
            address(hub.receivers(8453)),
            address(
                factory.createCheckpointReceiver(8453, REMOTE, address(exporter), address(exporter).codehash, 10 days)
            )
        );
        vm.expectRevert();
        module.assertNetworkCandidate(abi.encode(certificate));
        vm.expectRevert();
        module.installNetwork(abi.encode(certificate));
        assertEq(module.networkCount(), 1);
    }

    function testComponentProofRejectsWrongRoleArgumentsCodeAndDomain() public {
        address c = address(coordinator);
        bytes32 key = sourceDeployer.commitmentKey(c);
        StateAndProof memory p = _single(
            address(sourceDeployer),
            address(sourceDeployer).codehash,
            keccak256(abi.encode(key, uint256(0))),
            sourceDeployer.commitments(key),
            true
        );
        CanonicalComponentProof.Component memory item =
            CanonicalComponentProof.Component(componentRoles[c], c, componentPrefixes[c], componentArguments[c]);
        item.role = "V3_FACTORY";
        vm.expectRevert();
        provenance.proveComponent(p.state, item, p.storageProof);
        item.role = componentRoles[c];
        item.arguments = abi.encode(uint256(1));
        vm.expectRevert();
        provenance.proveComponent(p.state, item, p.storageProof);
        item.arguments = componentArguments[c];
        p.state.codeHash = keccak256("foreign deployer");
        vm.expectRevert();
        provenance.proveComponent(p.state, item, p.storageProof);
        p.state.codeHash = address(sourceDeployer).codehash;
        p.state.network = HOME;
        vm.expectRevert();
        provenance.proveComponent(p.state, item, p.storageProof);
        p.state.network = REMOTE;
        p.storageProof[0][p.storageProof[0].length - 1] =
            bytes1(uint8(p.storageProof[0][p.storageProof[0].length - 1]) ^ 1);
        vm.expectRevert();
        provenance.proveComponent(p.state, item, p.storageProof);
    }

    function testSafeProofRejectsWrongSingletonAndCodeFamily() public {
        bytes memory leaf = _storage(0, bytes32(uint256(uint160(dependency))));
        (V.State memory proxy, V.State memory implementation) =
            _double(address(safe), keccak256(leaf), address(singleton), keccak256(hex"80"));
        bytes[] memory p = new bytes[](1);
        p[0] = leaf;
        vm.expectRevert();
        provenance.proveSafe(
            proxy,
            address(safe).code,
            bytes32(uint256(4)),
            p,
            implementation,
            address(singleton).code,
            bytes32(uint256(5))
        );
        leaf = _storage(0, bytes32(uint256(uint160(address(singleton)))));
        (proxy, implementation) = _double(address(safe), keccak256(leaf), address(singleton), keccak256(hex"80"));
        p[0] = leaf;
        vm.expectRevert();
        provenance.proveSafe(
            proxy,
            address(safe).code,
            bytes32(uint256(1)),
            p,
            implementation,
            address(singleton).code,
            bytes32(uint256(5))
        );
        _proveSafe();
        (uint8 role,,) = provenance.receivedSafe(8453, address(safe));
        assertEq(role, 4);
    }

    function testNetworkPreparationRejectsUnprovedSafeWrongBindingsAndUnregisteredDomain() public {
        _proveComponent(address(coordinator));
        _proveComponent(cfg.commandVerifier);
        _proveComponent(address(exporter));
        _proveComponent(components.nativeUsdFeed);
        (V.State memory s, bytes[] memory p, V.State memory e) = _networkProof();
        vm.expectRevert();
        module.prepareNetwork(cfg, components, address(coordinator), s, p, e);
        _proveSafe();
        N.Config memory bad = cfg;
        bad.sourceGovernance = founder;
        vm.expectRevert();
        module.prepareNetwork(bad, components, address(coordinator), s, p, e);
        bad = cfg;
        bad.network = HOME;
        vm.expectRevert();
        module.prepareNetwork(bad, components, address(coordinator), s, p, e);
        bad = cfg;
        bad.sourceMembershipJournalCodeHash = bytes32("foreign exporter");
        vm.expectRevert();
        module.prepareNetwork(bad, components, address(coordinator), s, p, e);
        N.Components memory wrong = components;
        wrong.treasury = dependency;
        vm.expectRevert();
        module.prepareNetwork(cfg, wrong, address(coordinator), s, p, e);
        e.blockHash = bytes32("another finalized block");
        vm.expectRevert();
        module.prepareNetwork(cfg, components, address(coordinator), s, p, e);
    }

    function testRemoteModelRequiresProtocolHandoffRiskRoutingAndExactConstructorBindings() public {
        _installNetwork();
        _proveComponent(address(sourceFactory));
        _proveComponent(address(validator));
        _proveComponent(address(risk));
        _runtime(address(sourceFactory));
        _runtime(address(validator));
        _runtime(address(risk));
        vm.expectRevert();
        module.prepareModel(certificate, remoteModel, bindings, address(0), 0);
        _modelProofs();
        G.ModelPublication memory bad = remoteModel;
        bad.protocolId = bytes32("another protocol");
        vm.expectRevert();
        module.prepareModel(certificate, bad, bindings, address(0), 0);
        F.ChainBindings memory b = bindings;
        b.localCompanySafe = founder;
        vm.expectRevert();
        module.prepareModel(certificate, remoteModel, b, address(0), 0);
        bad = remoteModel;
        bad.configurationDomain = keccak256("candidate context");
        vm.expectRevert();
        module.prepareModel(certificate, bad, bindings, address(0), 0);
        bad = remoteModel;
        bad.profile = G.Profile.DN;
        vm.expectRevert();
        module.prepareModel(certificate, bad, bindings, address(0), 0);
        vm.expectRevert();
        module.registerRisk(8453, address(0), address(0), keccak256("different routes"));
        address mirror = module.prepareModel(certificate, remoteModel, bindings, address(0), 0);
        assertTrue(module.mirrors(mirror));
        assertTrue(admissions.canonicalFactories(mirror));
        assertTrue(admissions.canonicalValidators(mirror));
    }

    function testReceivedRoutingPolicyCannotBeReplacedByAnotherCanonicalValidator() public {
        _installNetwork();
        _modelProofs();
        bytes32[] memory routes = new bytes32[](1);
        routes[0] = keccak256("unreceived external route");
        bytes memory args =
            abi.encode(bindings, keccak256("USD feeds"), bytes32(0), dependency, risk, address(0), address(0), routes);
        uint256 vi = _index("V3_VALIDATOR");
        vm.chainId(8453);
        vm.prank(address(coordinator));
        address changed = sourceDeployer.deploySuiteComponent(
            prefixes[vi], args, bytes32("other routes"), _codeProof(vi), true, PROTOCOL, address(coordinator)
        );
        _remember(changed, "V3_VALIDATOR", args);
        vm.chainId(42161);
        _proveComponent(changed);
        _runtime(changed);
        _handoff(changed);
        G.ModelPublication memory different = remoteModel;
        different.validator = changed;
        different.validatorCodeHash = changed.codehash;
        different.configurationDomain = UniswapV3SuiteValidator(changed).configurationDomain();
        vm.expectRevert();
        module.prepareModel(certificate, different, bindings, address(0), 0);
    }

    function testFounderPinsSequencerPolicyOnceAndModelCannotDisableIt() public {
        (address feed,bool recorded)=policyBook.sequencerPolicies(8453);
        assertTrue(recorded);assertEq(feed,dependency);
        vm.prank(address(0xBAD));
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainSequencerFeed(999,address(0));
        vm.prank(founder);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainSequencerFeed(8453,address(0));
        vm.prank(founder);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainSequencerFeed(999,address(0)); // Safe not yet registered.
        address futureVerifier=address(factory.verifier());
        vm.prank(founder);
        admissions.registerChainSafe(999,address(safe),treasury,keccak256("future chain"),futureVerifier);
        vm.prank(founder);
        policyBook.registerChainSequencerFeed(999,address(0));
        (feed,recorded)=policyBook.sequencerPolicies(999);
        assertTrue(recorded);assertEq(feed,address(0));

        _installNetwork();_modelProofs();
        bytes memory arguments=abi.encode(bindings,keccak256("USD feeds"),bytes32(0),address(0),risk,address(0),address(0),new bytes32[](0));
        uint256 vi=_index("V3_VALIDATOR");
        vm.chainId(8453);
        vm.prank(address(coordinator));
        address changed=sourceDeployer.deploySuiteComponent(prefixes[vi],arguments,bytes32("no sequencer"),_codeProof(vi),true,PROTOCOL,address(coordinator));
        _remember(changed,"V3_VALIDATOR",arguments);
        vm.chainId(42161);
        _proveComponent(changed);_runtime(changed);_handoff(changed);
        G.ModelPublication memory bad=remoteModel;
        bad.validator=changed;bad.validatorCodeHash=changed.codehash;
        bad.configurationDomain=UniswapV3SuiteValidator(changed).configurationDomain();
        vm.expectRevert(Module.InvalidPublication.selector);
        module.prepareModel(certificate,bad,bindings,address(0),0);
    }

    function testSamePoolNetworkBlueprintBindsExactRegisteredChainAndResourceWithoutSafePoolSignature() public {
        bytes32 sourceId=keccak256("approved DEX family");
        G.ModelPublication memory sourcePlan;
        sourcePlan.modelId=sourceId;sourcePlan.chainId=42161;sourcePlan.protocolId=PROTOCOL;
        sourcePlan.factory=dex;sourcePlan.factoryCodeHash=dex.codehash;
        sourcePlan.validator=manager;sourcePlan.validatorCodeHash=manager.codehash;
        sourcePlan.templateRoot=keccak256("local exposed template");
        vm.mockCall(address(catalogue),abi.encodeWithSelector(catalogue.model.selector,sourceId),abi.encode(sourcePlan,true,uint64(1)));
        bytes32 packageId=_prepareNetwork();
        bytes32 prospectiveCertificate=keccak256(abi.encode(N.FUTURE_NETWORK_DOMAIN,cfg,components,address(coordinator)));
        assertEq(module.networkIdentity(prospectiveCertificate),packageId);
        assertEq(module.network(prospectiveCertificate).coordinatorCodeHash,address(coordinator).codehash);
        bytes32 id=admissions.publish(G.Action.AdmitChainReceiver,abi.encode(prospectiveCertificate));
        Policies.PoolNetworkPlan memory blueprint=Policies.PoolNetworkPlan(policyBook.POOL_NETWORK_PLAN_V2(),sourceId,8453,REMOTE,
            remoteModel.economicHash,id,bytes32("verifier"),bytes32("policy"),TEMPLATE,
            F.PlanTarget(address(sourceFactory),address(validator),cfg.settlementUsdc));
        F.PoolConfig memory c = _modelConfig();
        c.modelId=catalogue.publishConfiguration(abi.encode(blueprint));c.instanceId=keccak256("first pool");
        c.fee=500;c.commissionBps=1750;c.calibrationDigest=keccak256("calibration");c.operationalEvidenceDigest=keccak256("operations");
        c.token0=address(0x1100);c.token1=cfg.settlementUsdc;c.feed0=address(0x33);c.feed1=address(0x44);
        c.maxAge0=3600;c.maxAge1=3600;c.decimals0=18;c.decimals1=6;c.dexPool=dex;
        c.depositCooldown=4 hours;c.depositMaxCacheAge=900;c.refundDelay=1 days;c.dailyBotLimit=200;
        c.minDepositUsdE8=1e8;c.maxDepositUsdE8=5e8;c.initMultiSwapTvl=10000;c.botOperator=address(0xB07);
        c.token0Route=abi.encodePacked(c.token0,c.fee,c.token1);c.conversionMaxInput[0]=1 ether;
        c.conversionMinUsdc[0]=1e6;c.conversionCooldown[0]=1 hours;c.conversionSlippageBps[0]=100;
        c.strategyConfig=abi.encode(NativeV3Dossier.Strategy(900,900,3600,900,14400,3600,600,600,600,800,4000,300,4000,2000,2500,1250,5000,30,0));
        G.InstanceRequest memory r=G.InstanceRequest(c.instanceId,c.modelId,catalogue.publishConfiguration(abi.encode(c)),
            blueprint.economics,0,c.calibrationDigest,8453,c.fee, bytes32(0));
        address installer=module.mirrorDeployer().nativeInstallerPrediction(r.instanceId,blueprint.target.factory,blueprint.target.validator,
            blueprint.targetTemplateRoot,sourcePlan.profile,abi.encode(c));
        r.installationHash=F.predictedInstallationHash(8453,blueprint.target.factory,r.instanceId,r.configurationHash,installer,sourcePlan.profile);
        vm.warp(vm.getBlockTimestamp()+7 days);
        assertEq(admissions.candidateChain(G.Action.AdmitChainReceiver,abi.encode(id)),8453);
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPoolResource(G.Action.AdmitChainReceiver,id,abi.encode(packageId),r);
        // Existing reusable token and oracle approvals, independent of who will vote.
        vm.startPrank(founder);
        catalogue.externalAddressReview().approveToken(8453,c.token0);
        catalogue.externalAddressReview().approveToken(8453,c.token1);
        catalogue.externalAddressReview().approveUsdOracle(8453,c.token0,c.feed0,c.maxAge0,c.decimals0);
        catalogue.externalAddressReview().approveUsdOracle(8453,c.token1,c.feed1,c.maxAge1,c.decimals1);
        vm.stopPrank();
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPoolResource(G.Action.AdmitChainReceiver,id,abi.encode(packageId),r);
        _modelProofs();
        G.ModelPublication memory target=remoteModel;
        target.modelId=r.modelId;target.templateRoot=blueprint.targetTemplateRoot;
        module.mirrorDeployer().companyPolicy().proveNativePlanFamily(packageId,target,bindings);
        // A subsequently published installer for a distinct layout of the same DEX
        // preserves this already proven native family's receipt, prediction and routing.
        assertTrue(module.mirrorDeployer().companyPolicy().nativeTarget(8453,target.factory,target.validator));
        SushiCustomInstallerPortFixture otherLayout=new SushiCustomInstallerPortFixture();
        CompanyRemoteFamilyPolicy familyPolicy=module.mirrorDeployer().companyPolicy();
        vm.prank(founder);familyPolicy.publishInstallerPort(PROTOCOL,address(otherLayout));
        assertEq(module.installedNetwork(8453),0);
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPoolResource(G.Action.AdmitChainReceiver,id,abi.encode(packageId),r);
        _receiveExactDossier(c,target.profile);
        admissions.treasuryInstallationGuard().assertPoolPrerequisite(address(catalogue),G.Action.AdmitChainReceiver,abi.encode(id),r);
        bytes32 installation=r.installationHash;r.installationHash=keccak256("another initialization");
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPoolResource(G.Action.AdmitChainReceiver,id,abi.encode(packageId),r);
        r.installationHash=installation;
        Policies.Policy memory proposed;proposed.chain=8453;proposed.network=REMOTE;proposed.routingPolicy=keccak256(abi.encode(new bytes32[](0)));
        policyBook.assertPoolResource(G.Action.AdmitNetworkPolicy,blueprint.policyCandidate,abi.encode(proposed),r);
        proposed.routingPolicy=keccak256("unrelated venues");
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPoolResource(G.Action.AdmitNetworkPolicy,blueprint.policyCandidate,abi.encode(proposed),r);
        bytes32 originalEconomics=r.economicHash;r.economicHash=keccak256("different terms");
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPoolResource(G.Action.AdmitChainReceiver,id,abi.encode(packageId),r);
        r.economicHash=originalEconomics;
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPoolResource(G.Action.AdmitChainReceiver,bytes32("unrelated"),abi.encode(packageId),r);
        target.templateRoot=sourcePlan.templateRoot;
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPlannedModel(target);
        target.templateRoot=blueprint.targetTemplateRoot;
        policyBook.assertPlannedModel(target);policyBook.assertPlannedModel(target,cfg.settlementUsdc);
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPlannedModel(target,manager);
        target.factory=manager;
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPlannedModel(target);
        target.factory=blueprint.target.factory;target.protocolId=bytes32("other DEX");
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertPlannedModel(target);
        catalogue.applyGovernanceAction(G.Action.AdmitChainReceiver,abi.encode(id),keccak256("prospective receiver vote"),uint64(block.timestamp));
        assertTrue(admissions.consumed(id));assertEq(module.installedNetwork(8453),packageId);
        assertTrue(module.network(prospectiveCertificate).installed);
        target.protocolId=sourcePlan.protocolId;
        _activateNetwork();
        Mirror mirror=Mirror(module.prepareModel(packageId,target,bindings,address(0),0));
        assertTrue(mirror.dossierConfigurationValid(abi.encode(c),target.profile));
        (bool routesValid,bytes32 expectedRoutes)=policyBook.nativeRoutes(abi.encode(c),8453,cfg.settlementUsdc);
        (bool poolValid,bytes32 checkedRoutes)=policyBook.nativePoolRoutes(abi.encode(c),8453,cfg.settlementUsdc,target.profile);
        assertTrue(routesValid && poolValid);
        assertEq(checkedRoutes,expectedRoutes);
        c.commissionBps=1500;
        assertFalse(mirror.dossierConfigurationValid(abi.encode(c),target.profile));
        c.commissionBps=999;
        (poolValid,)=policyBook.nativePoolRoutes(abi.encode(c),8453,cfg.settlementUsdc,target.profile);
        assertFalse(poolValid);
        c.commissionBps=2001;
        (poolValid,)=policyBook.nativePoolRoutes(abi.encode(c),8453,cfg.settlementUsdc,target.profile);
        assertFalse(poolValid);
        c.commissionBps=1750;
        c.calibrationDigest=keccak256("different calibration");
        assertFalse(mirror.dossierConfigurationValid(abi.encode(c),target.profile));
    }

    function _receiveExactDossier(F.PoolConfig memory c,G.Profile profile) private {
        bytes memory raw=abi.encode(c);
        bytes32 hash=keccak256(raw);
        bytes32 slot=NativeV3Dossier.receiptSlot(hash,profile);
        vm.chainId(8453);
        vm.etch(c.token0,hex"00");
        vm.mockCall(c.token0,abi.encodeWithSignature("decimals()"),abi.encode(c.decimals0));
        vm.mockCall(bindings.uniswapFactory,abi.encodeWithSignature("getPool(address,address,uint24)",c.token0,c.token1,c.fee),abi.encode(c.dexPool));
        vm.mockCall(c.dexPool,abi.encodeWithSignature("token0()"),abi.encode(c.token0));
        vm.mockCall(c.dexPool,abi.encodeWithSignature("token1()"),abi.encode(c.token1));
        vm.mockCall(c.dexPool,abi.encodeWithSignature("fee()"),abi.encode(c.fee));
        int24 tick = -200311;
        vm.mockCall(c.dexPool,abi.encodeCall(IStartupMarket.slot0,()),
            abi.encode(V3TickMath.getSqrtRatioAtTick(tick),tick,uint16(0),uint16(3),uint16(3),uint8(0),true));
        NativeV3Dossier.Strategy memory strategy = abi.decode(c.strategyConfig,(NativeV3Dossier.Strategy));
        uint32 endAgo = uint32(block.timestamp % strategy.epoch);
        uint32[] memory windows = new uint32[](3);
        windows[0] = endAgo + strategy.strategic; windows[1] = endAgo + strategy.tactical; windows[2] = endAgo;
        _observeDossierMarket(c.dexPool,windows,tick);
        uint32[] memory shortWindow = new uint32[](2);
        shortWindow[0] = 300;
        _observeDossierMarket(c.dexPool,shortWindow,tick);
        uint32[] memory conversionWindows = new uint32[](4);
        conversionWindows[0] = 3600; conversionWindows[1] = 900; conversionWindows[2] = 300;
        _observeDossierMarket(c.dexPool,conversionWindows,tick);
        vm.mockCall(c.dexPool,abi.encodeWithSignature("liquidity()"),abi.encode(uint128(1e26)));
        vm.mockCall(c.dexPool,abi.encodeWithSignature("tickSpacing()"),abi.encode(int24(10)));
        for (uint256 i; i < 2; ++i) {
            address feed = i == 0 ? c.feed0 : c.feed1;
            vm.etch(feed,hex"00");
            vm.mockCall(feed,abi.encodeCall(IStartupFeed.decimals,()),abi.encode(uint8(8)));
            vm.mockCall(feed,abi.encodeCall(IStartupFeed.latestRoundData,()),
                abi.encode(uint80(1),i == 0 ? int256(2000e8) : int256(1e8),block.timestamp,block.timestamp,uint80(1)));
        }
        // The Treasury already settles USDC against a separate eighteen-decimal oracle.
        // Its own price normalization must work while the vault qualifies two eight-decimal wrappers.
        address settlementFeed = address(new NetworkUnderlyingFeedBoundary());
        vm.mockCall(settlementFeed,abi.encodeCall(IStartupFeed.decimals,()),abi.encode(uint8(18)));
        vm.mockCall(settlementFeed,abi.encodeCall(IStartupFeed.latestRoundData,()),
            abi.encode(uint80(1),int256(1e18),block.timestamp,block.timestamp,uint80(1)));
        vm.mockCall(bindings.treasury,abi.encodeWithSignature("assetSealed(address)",c.token1),abi.encode(true));
        vm.mockCall(bindings.treasury,abi.encodeWithSignature("effectiveConversionFeed(address)",c.token1),abi.encode(settlementFeed));
        vm.mockCall(bindings.treasury,abi.encodeWithSignature("swapFeedMaxAges(address)",c.token1),abi.encode(c.maxAge1));
        vm.mockCall(bindings.positionManager,abi.encodeWithSignature("factory()"),abi.encode(bindings.uniswapFactory));
        vm.mockCall(bindings.swapRouter,abi.encodeWithSignature("factory()"),abi.encode(bindings.uniswapFactory));
        // Both feeds already publish a fresh eight-decimal price and their addresses have been
        // approved. The destination still needs both of the wrappers its vault can actually use.
        for (uint256 i; i < 2; ++i) {
            address feed = i == 0 ? c.feed0 : c.feed1;
            vm.expectCall(feed,abi.encodeWithSignature("underlyingFeed()"));
            vm.expectRevert();
            validator.recordDossier(raw,profile);
            assertEq(vm.load(address(validator),slot),bytes32(0));
            vm.mockCall(feed,abi.encodeWithSignature("underlyingFeed()"),abi.encode(nativeUnderlying));
            vm.mockCall(feed,abi.encodeWithSignature("sequencerUptimeFeed()"),abi.encode(validator.sequencerFeed()));
            vm.mockCall(feed,abi.encodeWithSignature("gracePeriod()"),abi.encode(uint256(1 hours)));
        }
        validator.recordDossier(raw,profile);
        bytes32 value=vm.load(address(validator),slot);
        assertEq(value,bytes32(uint256(1)));
        vm.chainId(42161);
        StateAndProof memory witness=_single(address(validator),address(validator).codehash,slot,value,true);
        RemoteFamilyMirrorConstructor reader=module.mirrorDeployer().mirrorConstructor();
        vm.expectRevert();reader.proveNativeDossier(keccak256("another dossier"),profile,witness.state,witness.storageProof);
        vm.expectRevert();reader.proveNativeDossier(hash,G.Profile.DN,witness.state,witness.storageProof);
        reader.proveNativeDossier(hash,profile,witness.state,witness.storageProof);
        assertTrue(reader.nativeDossierProved(8453,address(validator),address(validator).codehash,hash,profile));
        assertFalse(reader.nativeDossierProved(8453,address(validator),address(validator).codehash,hash,G.Profile.DN));
        assertFalse(reader.nativeDossierProved(8453,address(validator),bytes32("other runtime"),hash,profile));
        assertFalse(reader.nativeDossierProved(8453,manager,address(validator).codehash,hash,profile));
        assertFalse(reader.nativeDossierProved(10,address(validator),address(validator).codehash,hash,profile));
    }

    function _observeDossierMarket(address pool,uint32[] memory windows,int24 tick) private {
        int56[] memory cumulatives = new int56[](windows.length);
        uint160[] memory liquiditySeconds = new uint160[](windows.length);
        for (uint256 i; i < windows.length; ++i) {
            cumulatives[i] = -int56(uint56(windows[i])) * tick;
            liquiditySeconds[i] = type(uint160).max - uint160((uint256(windows[i]) << 128) / 1e26);
        }
        vm.mockCall(pool,abi.encodeCall(IStartupMarket.observe,(windows)),abi.encode(cumulatives,liquiditySeconds));
    }

    function testGenesisTemplateProofBindsAllThreeNativeProfilesBeforeFinality() public {
        RemoteFamilyMirrorConstructor reader=module.mirrorDeployer().mirrorConstructor();
        bytes32[3] memory expected=_nativeRoots();
        bytes32[] memory proof=_codeProof(_index("PROTECTED_TEMPLATES"));
        reader.proveNativeTemplates(expected,proof);
        RemoteMirrorDeployer deployer=module.mirrorDeployer();
        for(uint8 i;i<3;++i){
            assertEq(reader.nativeTemplates(i),expected[i]);
            deployer.assertNativeTemplate(G.Profile(i),expected[i]);
            vm.expectRevert(Module.InvalidPublication.selector);deployer.assertNativeTemplate(G.Profile(i),expected[(i+1)%3]);
        }
        (expected[1],expected[2])=(expected[2],expected[1]);
        vm.expectRevert(RemoteFamilyMirrorConstructor.InvalidPublication.selector);reader.proveNativeTemplates(expected,proof);
        assertEq(module.installedNetwork(8453),0);
    }

    function testFirstFinalityClientCanProveFutureNativeTargetsBeforeAnyNetworkOrFamilyReceipt() public {
        RemoteFamilyMirrorConstructor reader=module.mirrorDeployer().mirrorConstructor();
        N.Config memory prospective=cfg;
        prospective.componentDeployer=module.mirrorDeployer().companyPolicy().portableComponentDeployer();
        N.Components memory parts=components;
        uint256 si=_index("STATE_VERIFIER");
        prospective.commandVerifier=reader.proveFutureComponent("STATE_VERIFIER",prefixes[si],abi.encode(prospective.finalityStore),bytes32("verifier"),address(0),0,_codeProof(si));
        uint256 ji=_index("CHECKPOINT_JOURNAL");
        parts.checkpointJournal=reader.proveFutureComponent("CHECKPOINT_JOURNAL",prefixes[ji],abi.encode(parts.exposure,address(0),prospective.network),
            bytes32("journal"),address(0),0,_codeProof(ji));
        uint256 ci=_index("REMOTE_COORDINATOR");
        address coord=reader.proveFutureComponent("REMOTE_COORDINATOR",prefixes[ci],abi.encode(prospective),bytes32("network"),address(0),0,_codeProof(ci));
        uint256 fi=_index("V3_FACTORY");
        address f=reader.proveFutureComponent("V3_FACTORY",prefixes[fi],abi.encode(coord,founder,coord),bytes32("factory"),coord,PROTOCOL,_codeProof(fi));
        F.ChainBindings memory b=bindings;b.governance=coord;
        bytes32[] memory venues=new bytes32[](2);venues[0]=keccak256("pool venue");venues[1]=keccak256("second venue");
        bytes memory args=abi.encode(b,keccak256("USD feeds"),bytes32(0),dependency,risk,address(0),address(0),venues);
        uint256 vi=_index("V3_VALIDATOR");
        address v=reader.proveFutureComponent("V3_VALIDATOR",prefixes[vi],args,bytes32("validator"),coord,PROTOCOL,_codeProof(vi));
        assertEq(reader.proveFutureComponent("V3_VALIDATOR",prefixes[vi],args,bytes32("validator"),coord,PROTOCOL,_codeProof(vi)),v);
        venues[1]=venues[0];
        bytes32[] memory validatorProof=_codeProof(vi);
        args=abi.encode(b,keccak256("USD feeds"),bytes32(0),dependency,risk,address(0),address(0),venues);
        vm.expectRevert(Policies.InvalidPublication.selector);
        reader.proveFutureComponent("V3_VALIDATOR",prefixes[vi],args,bytes32("validator"),coord,PROTOCOL,validatorProof);
        venues[1]=0;
        args=abi.encode(b,keccak256("USD feeds"),bytes32(0),dependency,risk,address(0),address(0),venues);
        vm.expectRevert(Policies.InvalidPublication.selector);
        reader.proveFutureComponent("V3_VALIDATOR",prefixes[vi],args,bytes32("validator"),coord,PROTOCOL,validatorProof);
        bytes32 cert=catalogue.publishConfiguration(abi.encode(N.FUTURE_NETWORK_DOMAIN,prospective,parts,coord));
        F.PlanTarget memory target=F.PlanTarget(f,v,prospective.settlementUsdc);
        bytes32 route=keccak256(abi.encode(address(0),keccak256(abi.encode(new bytes32[](0)))));
        policyBook.assertFutureTargets(cert,8453,PROTOCOL,target,G.Profile.EXPOSED,route);
        bytes32[] memory used=new bytes32[](1);used[0]=venues[0];
        policyBook.assertFutureTargets(cert,8453,PROTOCOL,target,G.Profile.EXPOSED,keccak256(abi.encode(address(0),keccak256(abi.encode(used)))));
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertFutureTargets(cert,8453,PROTOCOL,target,G.Profile.EXPOSED,keccak256("different venue"));
        address expectedJournal=parts.checkpointJournal;parts.checkpointJournal=manager;
        bytes32 unproved=catalogue.publishConfiguration(abi.encode(N.FUTURE_NETWORK_DOMAIN,prospective,parts,coord));
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertFutureTargets(unproved,8453,PROTOCOL,target,G.Profile.EXPOSED,route);
        parts.checkpointJournal=expectedJournal;
        bytes32 candidate=admissions.publish(G.Action.AdmitChainReceiver,abi.encode(cert));
        G.InstanceRequest memory r;r.chainId=8453;r.modelId=keccak256("first planned model");
        G.ModelPublication memory source;source.protocolId=PROTOCOL;
        CompanyRemoteFamilyPolicy familyPolicy=module.mirrorDeployer().companyPolicy();
        source.profile=G.Profile.EXPOSED;
        familyPolicy.assertPlanFamily(candidate,r,source,target,_nativeRoots()[0],0,route,true);
        vm.expectRevert(Policies.InvalidPublication.selector);familyPolicy.assertPlanFamily(candidate,r,source,target,_nativeRoots()[1],0,route,true);
        vm.expectRevert(Policies.InvalidPublication.selector);familyPolicy.assertPlanFamily(candidate,r,source,target,TEMPLATE,0,route,false);
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertFutureTargets(cert,8453,PROTOCOL,target,G.Profile.DN,route);
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertFutureTargets(cert,8453,PROTOCOL,target,G.Profile.STABLE,route);
        target.validator=address(validator);
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertFutureTargets(cert,8453,PROTOCOL,target,G.Profile.EXPOSED,route);
        FutureTwoTokenInstallerPortMock port=new FutureTwoTokenInstallerPortMock();
        bytes32 protocol=port.protocolId();
        vm.prank(founder);familyPolicy.publishInstallerPort(protocol,address(port));
        vm.expectRevert(Policies.InvalidPublication.selector);policyBook.assertFutureTargets(cert,8453,protocol,target,G.Profile.EXPOSED,route);
        port.receiveFutureTarget(8453,coord,target);policyBook.assertFutureTargets(cert,8453,protocol,target,G.Profile.EXPOSED,route);
        assertEq(module.installedNetwork(8453),0);
    }

    function testSafePinsExactNativeOraclePolicyAndOnlyOnce() public {
        assertEq(policyBook.nativeOraclePolicyHash(8453),cfg.nativeOraclePolicyHash);
        vm.expectRevert(Policies.InvalidPolicy.selector);vm.prank(founder);
        policyBook.registerChainNativeOracle(8453,dependency,address(0x123),3600);
        address newVerifier=address(factory.verifier());
        vm.prank(founder);admissions.registerChainSafe(999,address(safe),treasury,keccak256("future"),newVerifier);
        vm.expectRevert(Policies.InvalidPolicy.selector);vm.prank(founder);
        policyBook.registerChainNativeOracle(999,dependency,nativeUnderlying,3600);
        vm.prank(founder);policyBook.registerChainSequencerFeed(999,address(0));
        vm.expectRevert(Policies.InvalidPolicy.selector);vm.prank(address(0x123));
        policyBook.registerChainNativeOracle(999,dependency,nativeUnderlying,3600);
        vm.prank(founder);policyBook.registerChainNativeOracle(999,dependency,nativeUnderlying,3600);
        assertEq(policyBook.nativeOraclePolicyHash(999),keccak256(abi.encode(dependency,nativeUnderlying,address(0),uint256(3600))));
    }

    function _checkUnregisteredWrapper(address underlying,address sequencer)internal {
        vm.chainId(8453);
        components.nativeUsdFeed=_deploy("NATIVE_USD_FEED",abi.encode(underlying,sequencer,uint256(3600)),bytes32("alternate wrapper"));
        components.settlementUsdFeed=components.nativeUsdFeed;
        coordinator.publish(components);
        vm.chainId(42161);
        vm.expectRevert(Module.InvalidPublication.selector);
        this.prepareNativePolicyFixture();
    }
    function prepareNativePolicyFixture() external {
        require(msg.sender==address(this));
        _prepareNetwork();
    }
    function testNetworkRequiresExactSafePinnedNativeUsdUnderlying() public {
        _checkUnregisteredWrapper(address(new NetworkUnderlyingFeedBoundary()),dependency);
    }
    function testNetworkRejectsNativeOracleWrapperOutsideSafePinnedSequencerPolicy() public {
        _checkUnregisteredWrapper(nativeUnderlying,address(0));
    }
    function testSettlementFeedApprovalIsReusableAndBoundToTheExactAsset() public {
        address stable=address(0x7001);
        address settlementFeed=address(0x7002);
        bytes memory args=abi.encode(nativeUnderlying,dependency,uint256(3600));
        vm.expectRevert(Policies.InvalidPublication.selector);
        policyBook.assertTreasuryOracles(8453,dependency,stable,settlementFeed,cfg.nativeOraclePolicyHash,args);
        bytes32 leaf=keccak256(abi.encode(uint256(8453),stable,settlementFeed,uint32(2 days),bytes32("USD")));
        vm.prank(founder);
        policyBook.registerChainUsdFeedsRoot(8453,leaf);
        policyBook.assertTreasuryOracles(8453,dependency,stable,settlementFeed,cfg.nativeOraclePolicyHash,args);
        vm.expectRevert(Policies.InvalidPublication.selector);
        policyBook.assertTreasuryOracles(8453,dependency,address(0x7003),settlementFeed,cfg.nativeOraclePolicyHash,args);
    }

    function testIrrevocableNetworkPolicyCannotBeRevokedAfterPreparation() public {
        certificate = _prepareNetwork();
        bytes32 blockHash = module.network(certificate).blockHash;
        vm.expectRevert(CanonicalFinalityStore.InvalidRoot.selector);
        router.deliver(
            roots,
            address(0xE1),
            O.Root(
                policy,
                blockHash,
                bytes32(uint256(1)),
                1,
                uint64(block.timestamp),
                uint64(block.timestamp),
                address(0),
                true
            )
        );
        module.assertNetworkCandidate(abi.encode(certificate));
        admissions.assertPublication(G.Action.AdmitChainReceiver, abi.encode(certificate));
        assertEq(module.installedNetwork(8453), 0);
        assertEq(hub.chainCount(), 0);
    }

    function testNetworkWithoutIrrevocableReceiptRootCannotActivate() public {
        certificate = _prepareNetwork();
        bytes32 blockHash = module.network(certificate).blockHash;
        vm.mockCall(
            address(roots),
            abi.encodeWithSelector(CanonicalFinalityStore.irrevocableReceiptRoot.selector, uint256(8453), REMOTE, blockHash),
            abi.encode(false)
        );
        vm.expectRevert(Module.InvalidPublication.selector);
        module.assertNetworkCandidate(abi.encode(certificate));
        vm.expectRevert();
        admissions.assertPublication(G.Action.AdmitChainReceiver, abi.encode(certificate));
        assertEq(module.installedNetwork(8453), 0);
    }

    function testReviewedNetworkPolicyAddsFutureModelResourcesWithoutFounderSignatureOrReplacement() public {
        _installNetwork();
        _modelProofs();
        bytes32[] memory routes = new bytes32[](1);
        routes[0] = keccak256("new reviewed routing venue");
        bytes memory arguments =
            abi.encode(bindings, keccak256("USD feeds"), bytes32(0), dependency, risk, address(0), address(0), routes);
        uint256 vi = _index("V3_VALIDATOR");
        vm.chainId(8453);
        vm.prank(address(coordinator));
        address changed = sourceDeployer.deploySuiteComponent(
            prefixes[vi], arguments, bytes32("reviewed routes"), _codeProof(vi), true, PROTOCOL, address(coordinator)
        );
        _remember(changed, "V3_VALIDATOR", arguments);
        vm.chainId(42161);
        _proveComponent(changed);
        _runtime(changed);
        _handoff(changed);
        G.ModelPublication memory different = remoteModel;
        different.validator = changed;
        different.validatorCodeHash = changed.codehash;
        different.configurationDomain = UniswapV3SuiteValidator(changed).configurationDomain();
        vm.expectRevert();
        module.prepareModel(certificate, different, bindings, address(0), 0);
        O.Source memory empty;
        bytes32 routing = keccak256(abi.encode(routes));
        bytes memory data = abi.encode(
            uint256(8453), REMOTE, address(router), cfg.homeConsensusPolicyHash, address(0), address(0), routing, empty
        );
        vm.expectRevert();
        module.installNetworkPolicy(data);
        _adopt(G.Action.AdmitNetworkPolicy, data);
        assertTrue(module.resourcePolicies(8453, keccak256(abi.encode(address(0), address(0), routing))));
        assertTrue(
            module.resourcePolicies(
                8453, keccak256(abi.encode(address(0), address(0), keccak256(abi.encode(new bytes32[](0)))))
            )
        );
        assertTrue(module.mirrors(module.prepareModel(certificate, different, bindings, address(0), 0)));
        bytes memory replacement = abi.encode(
            uint256(8453),
            REMOTE,
            dependency,
            cfg.homeConsensusPolicyHash,
            address(0),
            address(0),
            keccak256("another resources"),
            empty
        );
        vm.expectRevert();
        module.assertNetworkPolicy(replacement);
        O.Source memory changedConsensus = policy;
        changedConsensus.anchor = dependency;
        changedConsensus.codeHash = dependency.codehash;
        replacement = abi.encode(
            uint256(8453),
            REMOTE,
            address(router),
            cfg.homeConsensusPolicyHash,
            address(0),
            address(0),
            keccak256("another resources"),
            changedConsensus
        );
        vm.expectRevert();
        module.assertNetworkPolicy(replacement);
        assertEq(roots.policies(8453, REMOTE), keccak256(abi.encode(policy)));
        (address approvedSafe, address approvedTreasury,,,) = admissions.chains(8453);
        assertEq(approvedSafe, address(safe));
        assertEq(approvedTreasury, treasury);
    }

    function testNetworkPolicyCannotAddAnUnpinnedAaveCustodyPair() public {
        O.Source memory empty;
        address fakeProvider = address(new NetworkDependencyBoundary());
        address fakePool = address(new NetworkDependencyBoundary());
        bytes memory data = abi.encode(
            uint256(8453), REMOTE, address(router), cfg.homeConsensusPolicyHash,
            fakeProvider, fakePool, keccak256("candidate route"), empty
        );
        vm.expectRevert(A.InvalidPublication.selector);
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, data);
        vm.prank(address(admissions));
        vm.expectRevert(Policies.InvalidPublication.selector);
        module.installNetworkPolicy(data);
        assertFalse(module.resourcePolicies(8453, keccak256(abi.encode(fakeProvider, fakePool, keccak256("candidate route")))));
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainAavePair(8453, fakeProvider, fakePool);
        vm.prank(founder);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainAavePair(8453, address(0), fakePool);
        vm.prank(founder);
        policyBook.registerChainAavePair(8453, fakeProvider, fakePool);
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, data);
        _adopt(G.Action.AdmitNetworkPolicy, data);
        assertTrue(module.resourcePolicies(8453, keccak256(abi.encode(fakeProvider, fakePool, keccak256("candidate route")))));
        bytes memory substituted = abi.encode(
            uint256(8453), REMOTE, address(router), cfg.homeConsensusPolicyHash,
            fakeProvider, address(new NetworkDependencyBoundary()), keccak256("another route"), empty
        );
        vm.expectRevert(A.InvalidPublication.selector);
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, substituted);
    }

    function testPinnedAaveCustodyPairCanPrepareADnModel() public {
        _installNetwork();
        _modelProofs();
        address provider = address(new NetworkDependencyBoundary());
        address pool = address(new NetworkDependencyBoundary());
        bytes32 routing = keccak256(abi.encode(new bytes32[](0)));
        vm.prank(founder);
        policyBook.registerChainAavePair(8453, provider, pool);
        O.Source memory empty;
        _adopt(G.Action.AdmitNetworkPolicy, abi.encode(
            uint256(8453), REMOTE, address(router), cfg.homeConsensusPolicyHash,
            provider, pool, routing, empty
        ));
        bytes memory arguments = abi.encode(
            bindings, keccak256("USD feeds"), bytes32(0), dependency,
            risk, provider, pool, new bytes32[](0)
        );
        uint256 vi = _index("V3_VALIDATOR");
        vm.chainId(8453);
        vm.prank(address(coordinator));
        address changed = sourceDeployer.deploySuiteComponent(
            prefixes[vi], arguments, bytes32("pinned Aave"), _codeProof(vi), true, PROTOCOL, address(coordinator)
        );
        _remember(changed, "V3_VALIDATOR", arguments);
        vm.chainId(42161);
        _proveComponent(changed);
        _runtime(changed);
        _handoff(changed);
        G.ModelPublication memory dn = remoteModel;
        dn.profile = G.Profile.DN;
        dn.validator = changed;
        dn.validatorCodeHash = changed.codehash;
        dn.configurationDomain = UniswapV3SuiteValidator(changed).configurationDomain();
        vm.expectRevert(Module.InvalidPublication.selector);module.prepareModel(certificate,dn,bindings,address(0),0);
        dn.templateRoot = _nativeRoots()[1];
        assertTrue(module.mirrors(module.prepareModel(certificate, dn, bindings, address(0), 0)));
    }

    function testRemoteModelCannotChooseAnUnpinnedUsdFeedRoot() public {
        _installNetwork();
        _modelProofs();
        bytes memory arguments = abi.encode(
            bindings, keccak256("candidate USD feeds"), bytes32(0), dependency,
            risk, address(0), address(0), new bytes32[](0)
        );
        uint256 vi = _index("V3_VALIDATOR");
        vm.chainId(8453);
        vm.prank(address(coordinator));
        address changed = sourceDeployer.deploySuiteComponent(
            prefixes[vi], arguments, bytes32("candidate feeds"), _codeProof(vi), true, PROTOCOL, address(coordinator)
        );
        _remember(changed, "V3_VALIDATOR", arguments);
        vm.chainId(42161);
        _proveComponent(changed);
        _runtime(changed);
        _handoff(changed);
        G.ModelPublication memory different = remoteModel;
        different.validator = changed;
        different.validatorCodeHash = changed.codehash;
        different.configurationDomain = UniswapV3SuiteValidator(changed).configurationDomain();
        vm.expectRevert(Module.InvalidPublication.selector);
        module.prepareModel(certificate, different, bindings, address(0), 0);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainUsdFeedsRoot(8453, keccak256("candidate USD feeds"));
        vm.prank(founder);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainUsdFeedsRoot(8453, bytes32(0));
        vm.prank(founder);
        policyBook.registerChainUsdFeedsRoot(8453, keccak256("candidate USD feeds"));
        assertTrue(module.mirrors(module.prepareModel(certificate, different, bindings, address(0), 0)));
        vm.prank(founder);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainUsdFeedsRoot(8453, keccak256("candidate USD feeds"));
    }

    function testRemoteStableModelNeedsIndependentlyPinnedPairRoot() public {
        _installNetwork();
        _modelProofs();
        bytes32 stableRoot = keccak256("received remote STABLE pair");
        bytes memory arguments = abi.encode(bindings, keccak256("USD feeds"), stableRoot,
            dependency, risk, address(0), address(0), new bytes32[](0));
        uint256 vi = _index("V3_VALIDATOR");
        vm.chainId(8453);
        vm.prank(address(coordinator));
        address changed = sourceDeployer.deploySuiteComponent(
            prefixes[vi], arguments, bytes32("stable validator"), _codeProof(vi), true, PROTOCOL, address(coordinator)
        );
        _remember(changed, "V3_VALIDATOR", arguments);
        vm.chainId(42161);
        _proveComponent(changed);
        _runtime(changed);
        _handoff(changed);
        G.ModelPublication memory stable = remoteModel;
        stable.profile = G.Profile.STABLE;
        stable.validator = changed;
        stable.validatorCodeHash = changed.codehash;
        stable.configurationDomain = UniswapV3SuiteValidator(changed).configurationDomain();
        vm.expectRevert(Module.InvalidPublication.selector);module.prepareModel(certificate,stable,bindings,address(0),0);
        stable.templateRoot = _nativeRoots()[2];
        vm.expectRevert(Module.InvalidPublication.selector);
        module.prepareModel(certificate, stable, bindings, address(0), 0);
        vm.prank(founder);
        policyBook.registerChainStablePairsRoot(8453, stableRoot);
        assertTrue(module.mirrors(module.prepareModel(certificate, stable, bindings, address(0), 0)));
        vm.prank(founder);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        policyBook.registerChainStablePairsRoot(8453, keccak256("another pair set"));
    }

    function testRealNetworkPolicyBookRejectsAStalePublicationWithObjectiveSelector() public {
        O.Source memory empty;
        bytes memory data = abi.encode(
            uint256(8453), REMOTE, address(router), cfg.homeConsensusPolicyHash,
            address(0), address(0), keccak256("reviewed additional routing"), empty
        );
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, data);
        _adopt(G.Action.AdmitNetworkPolicy, data);
        vm.expectRevert(A.InvalidPublication.selector);
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, data);
    }

    function testNewNetworkPolicyCannotNominateItsOwnConsensusAnchor() public {
        bytes32 newNetwork = keccak256("future network");
        address proofVerifier = address(factory.verifier());
        vm.prank(founder);
        admissions.registerChainSafe(999, address(safe), treasury, newNetwork, proofVerifier);
        O.Source memory unpinned = O.Source(999, newNetwork, 2, address(this), address(this).codehash);
        bytes memory data = abi.encode(uint256(999), newNetwork, address(router), cfg.homeConsensusPolicyHash,
            address(0), address(0), keccak256("resources"), unpinned);
        vm.expectRevert(A.InvalidPublication.selector);
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, data);
        vm.prank(founder);
        admissions.registerChainConsensus(unpinned);
        // Consensus alone must not let a member ballot choose the first
        // message router, which becomes the remote store's trust root.
        vm.expectRevert(A.InvalidPublication.selector);
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, data);
        vm.prank(founder);
        admissions.registerChainTransport(999, address(router), cfg.homeConsensusPolicyHash);
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, data);
        O.Source memory substituted = unpinned;
        substituted.anchor = address(new NetworkDependencyBoundary());
        substituted.codeHash = substituted.anchor.codehash;
        bytes memory attack = abi.encode(uint256(999), newNetwork, address(router), cfg.homeConsensusPolicyHash,
            address(0), address(0), keccak256("resources"), substituted);
        vm.expectRevert(A.InvalidPublication.selector);
        admissions.assertPublication(G.Action.AdmitNetworkPolicy, attack);
    }

    function testFutureTransportAdapterIsSafePinnedBeforeNetworkAdmission() public {
        uint256 futureChain = 999;
        bytes32 newNetwork = keccak256("future EVM network");
        address proofVerifier = address(factory.verifier());
        vm.prank(founder);
        admissions.registerChainSafe(futureChain, address(safe), treasury, newNetwork, proofVerifier);
        vm.prank(address(0xBAD));
        vm.expectRevert(A.Unauthorized.selector);
        admissions.registerChainTransportAdapter(futureChain, address(router), address(router).codehash, cfg.homeConsensusPolicyHash);
        vm.prank(founder);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        admissions.registerChainTransportAdapter(futureChain, address(router), bytes32(0), cfg.homeConsensusPolicyHash);
        vm.prank(founder);
        admissions.registerChainTransportAdapter(futureChain, address(router), address(router).codehash, cfg.homeConsensusPolicyHash);
        Policies.Transport memory transport = policyBook.transport(futureChain);
        assertEq(transport.router, address(router));
        assertEq(transport.adapterCodeHash, address(router).codehash);
        vm.prank(founder);
        vm.expectRevert(Policies.InvalidPolicy.selector);
        admissions.registerChainTransportAdapter(futureChain, address(router), address(router).codehash, cfg.homeConsensusPolicyHash);
        // A new network still needs an independent finality policy and proof
        // of the transport's remote runtime before it can be prepared.
        assertEq(roots.policies(futureChain, newNetwork), bytes32(0));
        CanonicalComponentProof.Code memory received = provenance.code(futureChain, address(router), 2);
        assertEq(received.codeHash, bytes32(0));
    }

    function testSealedLaunchCanRegisterUnknownChainAndBothFuturePorts() public {
        assertTrue(admissions.installationSealed());
        uint256 futureChain = 9_999_999;
        bytes32 network = keccak256("chain invented after launch");
        address originalGovernance = address(catalogue.governance());
        V verifier = factory.verifier();
        FutureStateProofIdentityBoundary adapter =
            new FutureStateProofIdentityBoundary(address(roots), futureChain, network);

        vm.prank(founder);
        admissions.registerChainSafe(futureChain, address(safe), treasury, network, address(verifier));
        vm.prank(founder);
        verifier.pinAdapter(futureChain, network, address(adapter), address(adapter).codehash);
        vm.prank(founder);
        admissions.registerChainTransportAdapter(
            futureChain, address(router), address(router).codehash, cfg.homeConsensusPolicyHash
        );
        O.Source memory futurePolicy = O.Source(futureChain, network, 2, address(this), address(this).codehash);
        vm.prank(founder);
        admissions.registerChainConsensus(futurePolicy);

        (address pinned, bytes32 codeHash, bytes32 domain) = verifier.adapters(futureChain);
        assertEq(pinned, address(adapter));
        assertEq(codeHash, address(adapter).codehash);
        assertEq(domain, network);
        assertEq(policyBook.transport(futureChain).router, address(router));
        assertEq(roots.policies(futureChain, network), keccak256(abi.encode(futurePolicy)));
        assertEq(address(catalogue.governance()), originalGovernance);
        vm.prank(founder);
        vm.expectRevert(V.InvalidProof.selector);
        verifier.pinAdapter(futureChain, network, address(adapter), address(adapter).codehash);
    }

    function testRootStoreRejectsTransportWhoseRuntimeChanges() public {
        assertEq(roots.routerCodeHash(), address(router).codehash);
        vm.etch(address(router), hex"60006000fd");
        Message.Inbound memory message;
        vm.prank(address(router));
        vm.expectRevert(CanonicalFinalityStore.Unauthorized.selector);
        roots.ccipReceive(message);
    }

    function testRemoteTransportMustMatchSafePinnedCodeAtFinalizedRoot() public {
        StateAndProof memory wrong = _single(address(router), keccak256("wrong transport runtime"), bytes32(0), bytes32(0), false);
        provenance.proveRuntime(wrong.state);
        _proveSafe();
        _proveComponent(address(coordinator));
        _proveComponent(cfg.commandVerifier);
        _proveComponent(address(exporter));
        _proveComponent(components.nativeUsdFeed);
        (V.State memory source, bytes[] memory proof, V.State memory exporterState) = _networkProof();
        vm.expectRevert(Module.InvalidPublication.selector);
        module.prepareNetwork(cfg, components, address(coordinator), source, proof, exporterState);
        assertEq(module.networkCount(), 0);
        assertTrue(_prepareNetwork() != bytes32(0));
    }

    function testDeploymentScriptAttachesTheCanonicalPolicyAndMirrorPorts() public {
        PoolCatalogue fresh = new PoolCatalogue(founder,tx.origin,new GovernanceTreasuryInstallationGuard());
        A registry=fresh.admissionRegistry();
        CanonicalFinalityStore store=new CanonicalFinalityStore(address(this),address(0xE1),address(router));
        store.configureExposureHub(address(hub));
        store.configureAdmissions(address(registry));
        GovernanceMultichainFactory ports=new GovernanceMultichainFactory(address(registry),store);
        vm.setEnv("CHAINID",vm.toString(block.chainid));
        vm.setEnv("GOVERNANCE_ADMISSION_REGISTRY",vm.toString(address(registry)));
        vm.setEnv("GOVERNANCE_EXTENSION_GENESIS_FILE","test/fixtures/network-admission-genesis.json");
        vm.setEnv("GOVERNANCE_MULTICHAIN_FACTORY_ADDRESS",vm.toString(address(ports)));
        vm.setEnv("GOVERNANCE_CODE_IDENTITY_ADDRESS",vm.toString(address(identities)));
        vm.setEnv("GOVERNANCE_MULTICHAIN_HUB_ADDRESS",vm.toString(address(hub)));
        vm.setEnv("GOVERNANCE_COMMAND_JOURNAL_ADDRESS",vm.toString(address(commands)));
        vm.setEnv("GOVERNANCE_CHECKPOINT_JOURNAL_ADDRESS",vm.toString(address(membershipExport)));
        vm.setEnv("GOVERNANCE_NETWORK_ID",vm.toString(HOME));
        DeployNetworkAdmissions deployment=DeployNetworkAdmissions(deployCode("DeployNetworkAdmissions.s.sol:DeployNetworkAdmissions"));
        Module attached=deployment.run();
        assertEq(address(registry.networkAdmissions()),address(attached));
        assertEq(attached.mirrorDeployer().owner(),address(attached));
        assertEq(address(attached.policyBook()),vm.computeCreateAddress(address(attached.mirrorDeployer().companyPolicy()),1));
        assertEq(attached.policyBook().parent(),address(attached));
        assertEq(address(attached.policyBook().poolConfigurationVerifier()),address(attached.mirrorDeployer().companyPolicy()));
    }

    function testInitialNetworkAdmissionHelpersKeepAtLeastOneKiBOfRuntimeMargin() public view {
        RemoteMirrorDeployer mirrors=module.mirrorDeployer();
        bytes memory constructorArgs=abi.encode(admissions,factory,referenceDeployer,identities,module.exposureHub(),
            module.commandJournal(),module.membershipJournal(),module.homeNetwork(),mirrors);
        assertEq(constructorArgs.length,9*32);
        assertLe(type(Module).creationCode.length+constructorArgs.length,49_152-1024);
        assertLe(type(RemoteMirrorDeployer).creationCode.length+abi.encode(address(this),address(admissions),mirrors.companyPolicy()).length,49_152-1024);
        assertLe(type(CompanyRemoteFamilyPolicy).creationCode.length+abi.encode(address(admissions),referenceDeployer.creationRoot(),roots,HOME).length,49_152-1024);
        bytes memory mirrorArguments=abi.encode(address(this),founder,address(catalogue),address(coordinator),certificate,
            remoteModel,bindings,address(0),bytes32(0),address(0),bytes32(0));
        assertLe(type(Mirror).creationCode.length+mirrorArguments.length,49_152-1024);
        assertEq(address(module.policyBook()),vm.computeCreateAddress(address(mirrors.companyPolicy()),1));
        assertEq(module.policyBook().parent(),address(module));
        assertEq(address(module.policyBook().poolConfigurationVerifier()),address(mirrors.companyPolicy()));
        assertLe(address(module).code.length, 23552);
        assertLe(address(provenance).code.length, 22528);
        assertLe(address(module.policyBook()).code.length, 22528);
        assertLe(address(module.mirrorDeployer()).code.length, 22528);
        assertLe(address(module.mirrorDeployer().companyPolicy()).code.length, 22528);
        assertLe(address(module.mirrorDeployer().mirrorConstructor()).code.length, 22528);
    }

    function testProtectionObservationBindsFinalizedMarketTimeToRemoteFamily() public {
        _installNetwork();
        _modelProofs();
        Mirror mirror = Mirror(module.prepareModel(certificate, remoteModel, bindings, address(0), 0));
        RemoteFamilyMirrorConstructor reader = module.mirrorDeployer().mirrorConstructor();
        bytes32 hash = keccak256("installed alternative configuration");
        G.Profile profile = remoteModel.profile;
        bytes32 slot = G.protectionMarketSlot(hash, profile);
        uint64 observedAt = uint64(vm.getBlockTimestamp());
        StateAndProof memory w = _single(remoteModel.validator, remoteModel.validatorCodeHash, slot, bytes32(uint256(observedAt)), true);
        vm.expectRevert(); reader.proveProtectionMarket(keccak256("different configuration"), profile, w.state, w.storageProof);
        vm.expectRevert(); reader.proveProtectionMarket(hash, G.Profile.DN, w.state, w.storageProof);
        assertTrue(reader.proveProtectionMarket(hash, profile, w.state, w.storageProof));
        assertFalse(reader.proveProtectionMarket(hash, profile, w.state, w.storageProof));
        assertEq(mirror.protectionMarketObservedAt(hash, profile), observedAt);
        assertEq(reader.protectionMarketObservedAt(10, remoteModel.validator, remoteModel.validatorCodeHash, hash, profile), 0);
        assertEq(reader.protectionMarketObservedAt(8453, manager, remoteModel.validatorCodeHash, hash, profile), 0);
        assertEq(reader.protectionMarketObservedAt(8453, remoteModel.validator, bytes32("other code"), hash, profile), 0);
        vm.warp(uint256(observedAt) + 24 hours);
        w = _single(remoteModel.validator, remoteModel.validatorCodeHash, slot, bytes32(uint256(observedAt)), true);
        vm.expectRevert(); reader.proveProtectionMarket(hash, profile, w.state, w.storageProof);
        uint64 nowAt = uint64(vm.getBlockTimestamp());
        w = _single(remoteModel.validator, remoteModel.validatorCodeHash, slot, bytes32(uint256(nowAt) + 1), true);
        vm.expectRevert(); reader.proveProtectionMarket(hash, profile, w.state, w.storageProof);
        w = _single(remoteModel.validator, remoteModel.validatorCodeHash, slot, bytes32(uint256(nowAt)), true);
        assertTrue(reader.proveProtectionMarket(hash, profile, w.state, w.storageProof));
        assertEq(mirror.protectionMarketObservedAt(hash, profile), nowAt);
        vm.mockCall(address(roots), abi.encodeCall(roots.irrevocableReceiptRoot, (uint256(8453), REMOTE, w.state.blockHash)),
            abi.encode(false));
        vm.expectRevert(RemoteFamilyMirrorConstructor.InvalidPublication.selector);
        reader.proveProtectionMarket(hash, profile, w.state, w.storageProof);
    }

    function testReceivedMirrorModelIsAdmittedAndPredictsTheActualRemoteInstaller() public {
        _installNetwork();
        _modelProofs();
        address made = module.prepareModel(certificate, remoteModel, bindings, address(0), 0);
        Mirror mirror = Mirror(made);
        vm.prank(founder);catalogue.publishFactory(made);
        G.ModelPublication memory local = remoteModel;
        local.factory = made;
        local.validator = made;
        local.factoryCodeHash = made.codehash;
        local.validatorCodeHash = made.codehash;
        local.technicalFingerprint = catalogue.publicationFingerprint(local);
        vm.prank(founder);catalogue.publishModel(local);
        (G.ModelPublication memory received, bool admitted,) = catalogue.model(local.modelId);
        assertTrue(admitted);
        assertEq(received.factory, made);
        assertEq(mirror.remoteModel(local.modelId).factory, address(sourceFactory));
        F.PoolConfig memory c = _modelConfig();
        c.instanceId = keccak256("new instance");
        c.modelId = local.modelId;
        c.token0 = address(0x1000);
        c.token1 = address(0x2000);
        c.dexPool = dependency;
        c.feed0 = dependency;
        c.feed1 = dependency;
        c.fee = 500;
        c.commissionBps = 1000;
        c.calibrationDigest = keccak256("calibration");
        c.operationalEvidenceDigest = keccak256("operational proof");
        (,,,,bytes32 economics)=mirror.configurationSummary(abi.encode(c));
        assertEq(economics,local.economicHash);
        c.hedgeCriticalBps=777;c.hedgeAdjustCooldown=1 hours;
        vm.chainId(8453);bytes32 remoteTerms=validator.economicHash(c);vm.chainId(42161);
        assertEq(mirror.economicHash(c),remoteTerms);assertNotEq(remoteTerms,economics);
        (,,,,bytes32 changedEconomics)=mirror.configurationSummary(abi.encode(c));assertEq(changedEconomics,remoteTerms);
        assertFalse(mirror.dossierConfigurationValid(abi.encode(c),G.Profile.EXPOSED));
        c.hedgeCriticalBps=0;c.hedgeAdjustCooldown=0;
        address predicted = mirror.predictedInstaller(
            c.instanceId, IPoolSuiteValidator(address(validator)), TEMPLATE, G.Profile.EXPOSED, abi.encode(c)
        );
        assertEq(
            predicted,
            sourceFactory.predictedInstaller(
                c.instanceId, IPoolSuiteValidator(address(validator)), TEMPLATE, G.Profile.EXPOSED, abi.encode(c)
            )
        );
        c.commissionBps = 0;
        vm.chainId(8453);remoteTerms=validator.economicHash(c);vm.chainId(42161);
        assertEq(mirror.economicHash(c),remoteTerms);
        vm.expectRevert();
        mirror.predictedInstaller(
            c.instanceId, IPoolSuiteValidator(address(validator)), TEMPLATE, G.Profile.EXPOSED, abi.encode(c)
        );
        c.commissionBps = 1000;
        c.fee = 3001;
        vm.expectRevert();
        mirror.validateConfiguration(abi.encode(c), G.Profile.EXPOSED);
        assertEq(mirror.founder(), founder);
        assertEq(mirror.chainBindings().localCompanySafe, address(safe));
    }
    function _companyFamily() internal returns(G.ModelPublication memory p){
        vm.chainId(8453);
        FuturePoolFactory next=new FuturePoolFactory(address(coordinator),founder,IPoolCatalogue(address(coordinator)));
        FutureSuiteValidator v=new FutureSuiteValidator(bindings,keccak256("USD feeds"),0,dependency,
            new UniswapV3MarketRisk(components.registry),address(0),address(0),new bytes32[](0));
        next.configureProtocol(bytes32("FUTURE_V3"));v.configureProtocol(bytes32("FUTURE_V3"));
        p=remoteModel;p.modelId=keccak256("genuinely new approved family");p.protocolId=bytes32("FUTURE_V3");
        p.factory=address(next);p.factoryCodeHash=address(next).codehash;p.validator=address(v);p.validatorCodeHash=address(v).codehash;
        p.configurationDomain=v.configurationDomain();p.templateRoot=keccak256(type(FutureStrategyEngine).creationCode);
        assertNotEq(p.factoryCodeHash,remoteModel.factoryCodeHash);assertNotEq(p.validatorCodeHash,remoteModel.validatorCodeHash);
        assertNotEq(p.configurationDomain,remoteModel.configurationDomain);assertNotEq(p.templateRoot,remoteModel.templateRoot);
        vm.chainId(42161);
    }
    function _companyApprovalProof(G.ModelPublication memory p,F.ChainBindings memory b) internal returns(StateAndProof memory proof){
        vm.prank(address(safe));coordinator.approveCompanyModel(p,b);
        bytes32 key=N.companyModelKey(keccak256(abi.encode(p)));
        assertEq(coordinator.commitments(key),keccak256(abi.encode(p,b)));
        return _single(address(coordinator),address(coordinator).codehash,keccak256(abi.encode(key,uint256(0))),coordinator.commitments(key),true);
    }
    function testCompanyFutureFamilyReceivedPublishedAndDiscoverableWithoutReplacingGovernance() public {
        _installNetwork();RemoteMirrorDeployer mirrors=module.mirrorDeployer();
        address beforeGov=catalogue.governance();bytes32 beforeCode=beforeGov.codehash;
        bytes32 beforeGenesis=provenance.creationRoot();address beforeModule=address(admissions.networkAdmissions());
        G.ModelPublication memory p=_companyFamily();
        // The old canonical path cannot receive this new validator/factory.
        vm.expectRevert();module.prepareModel(certificate,p,bindings,address(0),0);
        StateAndProof memory proof=_companyApprovalProof(p,bindings);
        vm.prank(founder);address made=mirrors.createCompany(certificate,p,bindings,proof.state,proof.storageProof);
        assertTrue(module.mirrors(made),"public discovery accepts the additive received family");
        assertTrue(mirrors.companyMirrors(made));
        vm.prank(founder);assertEq(mirrors.createCompany(certificate,p,bindings,proof.state,proof.storageProof),made,"idempotent receive");
        vm.prank(founder);catalogue.publishFactory(made);
        G.ModelPublication memory local=abi.decode(abi.encode(p),(G.ModelPublication));local.factory=made;local.validator=made;local.factoryCodeHash=made.codehash;local.validatorCodeHash=made.codehash;
        local.technicalFingerprint=catalogue.publicationFingerprint(local);vm.prank(founder);catalogue.publishModel(local);
        (G.ModelPublication memory received,bool admitted,)=catalogue.model(p.modelId);assertTrue(admitted);assertEq(received.factory,made);
        assertEq(Mirror(made).remoteModelHash(),keccak256(abi.encode(p)));
        assertEq(catalogue.governance(),beforeGov);assertEq(beforeGov.codehash,beforeCode);assertEq(provenance.creationRoot(),beforeGenesis);
        assertEq(address(admissions.networkAdmissions()),beforeModule);assertEq(module.networkCount(),1);
        F.PoolConfig memory c = _modelConfig();c.instanceId=keccak256("future instance");c.modelId=p.modelId;c.token0=address(0x1000);c.token1=address(0x2000);
        c.dexPool=dependency;c.feed0=dependency;c.feed1=dependency;c.fee=500;c.commissionBps=1000;c.calibrationDigest=keccak256("calibration");c.operationalEvidenceDigest=keccak256("costs");
        assertEq(Mirror(made).predictedInstaller(c.instanceId,IPoolSuiteValidator(p.validator),p.templateRoot,p.profile,abi.encode(c)),
            ApprovedPoolFactory(p.factory).predictedInstaller(c.instanceId,IPoolSuiteValidator(p.validator),p.templateRoot,p.profile,abi.encode(c)));
        c.maxAge0=3600;c.maxAge1=3600;c.decimals0=18;c.decimals1=6;
        F.FamilyVenueEnvelope memory venue=F.FamilyVenueEnvelope(
            keccak256("LIQUIDHUB_FAMILY_VENUE_V1"),keccak256("FUTURE_V3_ASSET_SCHEMA"),
            abi.encode(bytes32("independent venue binding")),hex"1234");
        c.liquidityRoutes=abi.encode(venue);
        G.FamilyAssetDependencies memory descriptor=abi.decode(
            Mirror(made).dependencyDescriptor(abi.encode(c),p.profile),(G.FamilyAssetDependencies));
        assertEq(descriptor.schema,venue.schema);assertEq(descriptor.modelId,p.modelId);
        assertEq(descriptor.protocolId,p.protocolId);assertEq(descriptor.treasury,bindings.treasury);
        assertEq(descriptor.venueData,venue.venueData);assertEq(descriptor.liquidityRoutes,venue.routes);
        c.liquidityRoutes=hex"";
        G.AssetDependencies memory compatibleV3=abi.decode(Mirror(made).dependencyDescriptor(abi.encode(c),p.profile),
            (G.AssetDependencies));
        assertEq(compatibleV3.dexFactory,bindings.uniswapFactory);
        assertEq(compatibleV3.positionManager,bindings.positionManager);
        venue.marker=bytes32("wrong schema");c.liquidityRoutes=abi.encode(venue);
        // The malformed marker cannot claim V2. Its V1 descriptor still must
        // pass the independently pinned V3 dependency policy before a vote.
        G.AssetDependencies memory fallbackV3=abi.decode(Mirror(made).dependencyDescriptor(abi.encode(c),p.profile),
            (G.AssetDependencies));
        assertEq(fallbackV3.dexFactory,bindings.uniswapFactory);
        assertLe(address(mirrors.companyPolicy()).code.length,22528);
    }
    function testFutureInstallerLayoutPortIsSafePublishedAndPinnedWithoutGovernorReplacement() public {
        _installNetwork();RemoteMirrorDeployer mirrors=module.mirrorDeployer();
        address governorBefore=catalogue.governance();
        FutureInstallerPortMock port=new FutureInstallerPortMock();
        CompanyRemoteFamilyPolicy familyPolicy=mirrors.companyPolicy();
        vm.expectRevert();familyPolicy.publishInstallerPort(bytes32("FUTURE_V3"),address(port));
        vm.prank(founder);familyPolicy.publishInstallerPort(bytes32("FUTURE_V3"),address(port));
        vm.prank(founder);vm.expectRevert();familyPolicy.publishInstallerPort(bytes32("FUTURE_V3"),address(port));
        G.ModelPublication memory p=_companyFamily();StateAndProof memory proof=_companyApprovalProof(p,bindings);
        vm.prank(founder);address made=mirrors.createCompany(certificate,p,bindings,proof.state,proof.storageProof);
        F.PoolConfig memory c = _modelConfig();c.instanceId=keccak256("future installer");c.modelId=p.modelId;
        c.token0=address(0x1000);c.token1=address(0x2000);c.dexPool=dependency;
        c.feed0=dependency;c.feed1=dependency;c.fee=500;c.commissionBps=1000;
        c.calibrationDigest=keccak256("calibration");c.operationalEvidenceDigest=keccak256("costs");
        assertEq(Mirror(made).predictedInstaller(c.instanceId,IPoolSuiteValidator(p.validator),p.templateRoot,
            p.profile,abi.encode(c)),address(port.sourceInstaller()));
        bytes memory raw=abi.encode(c);
        assertTrue(Mirror(made).dossierConfigurationValid(raw,p.profile));
        // A future DEX adapter's affirmative routing review cannot change the protocol fee bounds.
        c.commissionBps=2001;
        bytes memory outsideBounds=abi.encode(c);
        vm.mockCall(address(port),abi.encodeCall(port.dossierTerms,(p.chainId,founder,bindings.treasury,
            bindings.settlementUsdc,p.profile,outsideBounds)),abi.encode(true,p.economicHash,bytes32(0)));
        assertFalse(Mirror(made).dossierConfigurationValid(outsideBounds,p.profile));
        c.commissionBps=1000;
        (,F.Suite memory suite)=port.predictInstallation(c.instanceId,p.factory,p.validator,p.templateRoot,p.profile,raw);
        vm.chainId(p.chainId);
        F.Suite memory installed=port.sourceInstaller().install(p.profile);
        assertEq(keccak256(abi.encode(suite)),keccak256(abi.encode(installed)));
        vm.chainId(42161);
        bytes32 expected=keccak256(abi.encode(p.chainId,p.factory,c.instanceId,keccak256(raw),suite));
        assertNotEq(expected,F.predictedInstallationHash(p.chainId,p.factory,c.instanceId,keccak256(raw),address(port.sourceInstaller()),p.profile));
        assertEq(Mirror(made).previewInstallationHash(c.instanceId,made,p.templateRoot,p.profile,raw),expected);
        port.setInvalid();
        assertFalse(Mirror(made).dossierConfigurationValid(raw,p.profile));
        vm.expectRevert(Mirror.InvalidRemoteModel.selector);
        Mirror(made).previewInstallationHash(c.instanceId,made,p.templateRoot,p.profile,raw);
        assertEq(catalogue.governance(),governorBefore);
        vm.etch(address(port),hex"00");
        vm.expectRevert(Mirror.InvalidRemoteModel.selector);
        Mirror(made).predictedInstaller(c.instanceId,IPoolSuiteValidator(p.validator),p.templateRoot,
            p.profile,abi.encode(c));
    }
    function testCompanyFutureTwoTokenFamilyDoesNotRequireV3PositionManager() public {
        _installNetwork();RemoteMirrorDeployer mirrors=module.mirrorDeployer();
        address governorBefore=catalogue.governance();
        F.ChainBindings memory b=bindings;b.positionManager=address(0);
        vm.chainId(8453);
        FuturePoolFactory next=new FuturePoolFactory(address(coordinator),founder,IPoolCatalogue(address(coordinator)));
        next.configureProtocol(bytes32("FUTURE_2TOKEN"));
        FutureTwoTokenValidatorBoundary v=new FutureTwoTokenValidatorBoundary(
            b,address(new UniswapV3MarketRisk(components.registry)),address(coordinator));
        G.ModelPublication memory p=remoteModel;p.modelId=keccak256("future two-token model");
        p.protocolId=bytes32("FUTURE_2TOKEN");p.factory=address(next);p.factoryCodeHash=address(next).codehash;
        p.validator=address(v);p.validatorCodeHash=address(v).codehash;
        p.configurationDomain=v.configurationDomain();p.templateRoot=keccak256(type(FutureStrategyEngine).creationCode);
        vm.chainId(42161);
        StateAndProof memory proof=_companyApprovalProof(p,b);
        vm.prank(founder);vm.expectRevert();mirrors.createCompany(certificate,p,b,proof.state,proof.storageProof);
        FutureTwoTokenInstallerPortMock port=new FutureTwoTokenInstallerPortMock();
        CompanyRemoteFamilyPolicy familyPolicy=mirrors.companyPolicy();
        vm.prank(founder);familyPolicy.publishInstallerPort(p.protocolId,address(port));
        vm.prank(founder);address made=mirrors.createCompany(certificate,p,b,proof.state,proof.storageProof);
        assertTrue(module.mirrors(made));
        assertEq(Mirror(made).installerPort(),address(port));
        assertEq(Mirror(made).chainBindings().positionManager,address(0));
        assertEq(catalogue.governance(),governorBefore);
    }
    function testCompanyFutureFamilyRejectsUnapprovedTamperedBindingsWrongChainCallerAndStaleProof() public {
        _installNetwork();RemoteMirrorDeployer mirrors=module.mirrorDeployer();G.ModelPublication memory p=_companyFamily();
        bytes32 key=N.companyModelKey(keccak256(abi.encode(p)));
        StateAndProof memory proof=_single(address(coordinator),address(coordinator).codehash,keccak256(abi.encode(key,uint256(0))),bytes32(uint256(1)),true);
        vm.prank(founder);vm.expectRevert();mirrors.createCompany(certificate,p,bindings,proof.state,proof.storageProof);
        proof=_companyApprovalProof(p,bindings);
        vm.expectRevert();mirrors.createCompany(certificate,p,bindings,proof.state,proof.storageProof);
        F.ChainBindings memory b=bindings;b.treasury=address(0xBAD);
        vm.prank(founder);vm.expectRevert();mirrors.createCompany(certificate,p,b,proof.state,proof.storageProof);
        b=bindings;b.swapRouter=address(0xBAD);
        vm.prank(founder);vm.expectRevert();mirrors.createCompany(certificate,p,b,proof.state,proof.storageProof);
        vm.prank(founder);vm.expectRevert();mirrors.createCompany(bytes32(uint256(1)),p,bindings,proof.state,proof.storageProof);
        proof.state.chainId=10;vm.prank(founder);vm.expectRevert();mirrors.createCompany(certificate,p,bindings,proof.state,proof.storageProof);
        proof.state.chainId=8453;vm.warp(block.timestamp+10 days+1);
        vm.prank(founder);vm.expectRevert();mirrors.createCompany(certificate,p,bindings,proof.state,proof.storageProof);
        assertEq(module.networkCount(),1);assertEq(catalogue.modelCount(),0);
    }

}

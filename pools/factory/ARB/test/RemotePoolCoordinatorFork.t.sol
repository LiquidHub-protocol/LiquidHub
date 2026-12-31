// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {RemoteTreasuryInstallationGuard} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {SharedMarketDepositAssertions} from "./SharedMarketDepositAssertions.sol";
import {Vm}from "forge-std/Vm.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {RemotePoolCoordinator}from "../src/remote/RemotePoolCoordinator.sol";
import {RemoteNetworkValidation}from "../src/remote/RemoteNetworkValidation.sol";
import {RemoteInstallationValidation}from "../src/remote/RemoteInstallationValidation.sol";
import {RemoteInstallationBook}from "../src/remote/RemoteInstallationBook.sol";
import {RemoteNetworkTypes as N}from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {CanonicalComponentDeployer as Deployer}from "liquidhub-governance/multichain/CanonicalComponentDeployer.sol";
import {CanonicalFinalityStore}from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {RollupStateOracle}from "liquidhub-governance/multichain/RollupStateOracle.sol";
import {GovernanceEligibilityMirror}from "liquidhub-governance/multichain/GovernanceEligibilityMirror.sol";
import {FinalizedCheckpointReceiver}from "liquidhub-governance/multichain/FinalizedCheckpointReceiver.sol";
import {GovernanceCheckpointJournal}from "liquidhub-governance/multichain/GovernanceCheckpointJournal.sol";
import {FinalizedStateProofVerifier}from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {GovernanceChainGateway as Gateway}from "liquidhub-governance/GovernanceChainGateway.sol";
import {GovernanceCCIPMessage}from "liquidhub-governance/GovernanceChainReceiver.sol";
import {GovernanceTypes as G}from "liquidhub-governance/GovernanceTypes.sol";
import {ExternalDependencyLib as D}from "liquidhub-governance/ExternalDependencyLib.sol";
import {GovernanceAdmissionRegistry}from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {GovernanceExposureJournal}from "liquidhub-governance/GovernanceExposureJournal.sol";
import {ObjectivePoolSafety}from "liquidhub-governance/ObjectivePoolSafety.sol";
import {LPPrincipalWitness}from "liquidhub-governance/LPPrincipalWitness.sol";
import {IPoolCatalogue}from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {LiquidHubVaultRegistry as Registry}from "registry/LiquidHubVaultRegistry.sol";
import {DepositorVoting}from "depositor/DepositorVoting.sol";
import {FactoryTypes as F}from "../src/FactoryTypes.sol";
import {ApprovedPoolFactory}from "../src/ApprovedPoolFactory.sol";
import {NativeV3StartupValidation} from "../src/NativeV3StartupValidation.sol";
import {UniswapV3SuiteValidator}from "../src/UniswapV3SuiteValidator.sol";
import {UniswapV3MarketRisk}from "../src/UniswapV3MarketRisk.sol";
import {PoolSuiteInstaller}from "../src/PoolSuiteInstaller.sol";
import {MultiUserVault as Vault}from "standard/MultiUserVault.sol";
import {RangeManager}from "standard/RangeManager.sol";
import {RangeStrategyEngine as Engine}from "standard/RangeStrategyEngine.sol";
import {PauseController}from "standard/PauseController.sol";
import {SecureBotModule}from "standard/SecureBotModule.sol";
import {Treasury}from "standard/Treasury.sol";
import {SequencerCheckedAggregator as Wrapper}from "standard/SequencerCheckedAggregator.sol";
import {GovernanceFeeRebate}from "liquidhub-governance/GovernanceFeeRebate.sol";
import {IERC20}from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {PauseController as DnPause}from "dn/PauseController.sol";
import {MultiUserVault as DnVault}from "dn/MultiUserVault.sol";
import {RangeManager as DnRange}from "dn/RangeManager.sol";
import {AaveHedgeManager as DnHedge}from "dn/AaveHedgeManager.sol";
import {RangeStrategyEngine as DnEngine}from "dn/RangeStrategyEngine.sol";
import {SecureBotModule as DnModule}from "dn/SecureBotModule.sol";
import {ISwapRouter}from "v3-periphery/contracts/interfaces/ISwapRouter.sol";
import {IUniswapV3Pool} from "v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {INonfungiblePositionManager} from "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

interface IRealSafeFactoryRemote {function createProxyWithNonce(address,bytes calldata,uint256)external returns(address);}
interface IBaseCompanySafe {
    function nonce() external view returns(uint256);
    function getTransactionHash(address,uint256,bytes calldata,uint8,uint256,uint256,uint256,address,address,uint256) external view returns(bytes32);
    function execTransaction(address,uint256,bytes calldata,uint8,uint256,uint256,uint256,address,address payable,bytes calldata) external returns(bool);
}

/// Fork-only, six-decimal deposit receipt backed one-for-one by actual Base USDC.
contract BaseTestReceipt is ERC20 {
    IERC20 private immutable backing;
    constructor(address asset) ERC20("Fork USDC receipt", "rUSDC") { backing=IERC20(asset); }
    function decimals() public pure override returns(uint8) { return 6; }
    function deposit(uint256 amount) external { require(backing.transferFrom(msg.sender,address(this),amount)); _mint(msg.sender,amount); }
    function redeem(uint256 amount) external { _burn(msg.sender,amount); require(backing.transfer(msg.sender,amount)); }
}

/// @notice Real Base token/DEX/Safe and actual source implementations. The
/// Arbitrum decision/finality boundary is deliberately injected: this suite
/// verifies MPT receipt composition and source operations, not a live CCIP DON
/// or seven future days of consensus. Independent live finality has its own test.
abstract contract RemotePoolCoordinatorBaseFixture is SharedMarketDepositAssertions {
    address internal constant WETH=0x4200000000000000000000000000000000000006;
    address internal constant USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant DEX=0xc35DADB65012eC5796536bD9864eD8773aBc74C4;
    address internal constant NPM=0x80C7DD17B01855a6D2347444a0FCC36136a314de;
    address internal constant ROUTER=0xFB7eF66a7e61224DD6FcD0D7d9C3be5C8B049b9f;
    address internal constant MARKET=0x57713F7716e0b0F65ec116912F834E49805480d2;
    address internal constant ETH_FEED=0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    address internal constant USDC_FEED=0x7e860098F58bBFC8648a4311b374B1D669a2bc6B;
    address internal constant SEQUENCER=0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
    address internal constant CCIP=0x881e3A65B4d4a04dD529061dd0071cf975F58bCD;
    address internal constant SAFE_FACTORY=0xa6B71E26C5e0845f74c812102Ca7114b6a896AB2;
    address internal constant SAFE_SINGLETON=0xd9Db270c1B5E3Bd161E8c8503c55cEABeE709552;
    bytes32[]internal roles;
    bytes[]internal prefixes;
    Deployer internal deployer;
    RemotePoolCoordinator internal coordinator;
    CanonicalFinalityStore internal roots;
    FinalizedStateProofVerifier internal verifier;
    N.Config internal cfg;
    N.Components internal components;
    uint256 internal beforeNetworkInitialization;
    N.ComponentCertificate[]internal certificates;
    N.ComponentCertificate internal factoryCertificate;
    N.ComponentCertificate internal validatorCertificate;
    N.ComponentCertificate internal riskCertificate;
    RollupStateOracle.Source internal homePolicy;
    F.PoolConfig internal poolConfig;
    N.Installation internal command;
    uint64 internal sourceHeight;
    ApprovedPoolFactory internal factory;
    UniswapV3SuiteValidator internal validator;
    bytes[]internal poolPrefixes;
    bytes32[][]internal poolProofs;
    address internal user=address(0xACCE);
    address internal keeper=address(0xBE22);

    function _pair(bytes32 a,bytes32 b)internal pure returns(bytes32){return a<b?keccak256(abi.encodePacked(a,b)):keccak256(abi.encodePacked(b,a));}
    function _root(bytes32[]memory leaves)internal pure returns(bytes32){for(uint256 width=leaves.length;width>1;width/=2)for(uint256 i;i<width;i+=2)leaves[i/2]=_pair(leaves[i],leaves[i+1]);return leaves[0];}
    function _proof(bytes32[]memory leaves,uint256 index)internal pure returns(bytes32[]memory p){
        uint256 depth;for(uint256 n=leaves.length;n>1;n/=2)++depth;p=new bytes32[](depth);
        for(uint256 width=leaves.length;width>1;width/=2){p[p.length-depth]=leaves[index^1];--depth;for(uint256 i;i<width;i+=2)leaves[i/2]=_pair(leaves[i],leaves[i+1]);index/=2;}
    }
    function _role(bytes32 role,bytes memory prefix)internal{roles.push(role);prefixes.push(prefix);}
    function _index(bytes32 role)internal view returns(uint256){for(uint256 i;i<roles.length;++i)if(roles[i]==role)return i;revert("Missing role");}
    function _codeLeaves()internal view returns(bytes32[]memory list){list=new bytes32[](32);for(uint256 i;i<roles.length;++i)list[i]=keccak256(abi.encode(roles[i],keccak256(prefixes[i])));}
    function _modelCode(G.Profile profile) internal pure returns (bytes[] memory code) {
        code=new bytes[](profile==G.Profile.DN?7:6);
        if(profile==G.Profile.DN){
            code[0]=type(DnPause).creationCode;code[1]=type(DnVault).creationCode;code[2]=type(DnRange).creationCode;
            code[3]=type(DnHedge).creationCode;code[4]=type(DnEngine).creationCode;code[5]=type(DnModule).creationCode;code[6]=type(GovernanceFeeRebate).creationCode;
        }else{
            code[0]=type(PauseController).creationCode;code[1]=type(Vault).creationCode;code[2]=type(RangeManager).creationCode;
            code[3]=type(Engine).creationCode;code[4]=type(SecureBotModule).creationCode;code[5]=type(GovernanceFeeRebate).creationCode;
        }
    }
    function _protectedTemplates()internal pure returns(bytes32[3]memory templates){
        for(uint8 profile;profile<3;++profile){
            bytes[] memory code = _modelCode(G.Profile(profile));
            bytes32[]memory leaves=new bytes32[](8);
            for(uint8 i;i<code.length;++i)leaves[i]=keccak256(abi.encode(i,keccak256(code[i]),keccak256(abi.encode("LIQUIDHUB_NATIVE_V3_CONSTRUCTOR_V1",profile,i))));
            templates[profile]=_root(leaves);
        }
    }
    function _deploy(bytes32 role,bytes memory args)internal returns(address made){
        uint256 i=_index(role);made=deployer.deploy(role,prefixes[i],args,keccak256(abi.encode(role,keccak256(args))),_proof(_codeLeaves(),i));
        certificates.push(N.ComponentCertificate(role,made,keccak256(prefixes[i]),args));
    }
    function _forkBlock() internal view virtual returns (uint256) {
        return vm.envOr("REMOTE_BASE_FORK_BLOCK", uint256(54887180));
    }
    function _sourceBindings() internal virtual {
        cfg.sourceGovernance=address(0x71001);cfg.sourceCatalogue=address(0x71002);cfg.sourceGateway=address(0x71003);cfg.sourceCommandJournal=address(0x71004);
        cfg.sourceCommandJournalCodeHash=keccak256("injected fixed CommandJournal runtime boundary");
        cfg.sourceMembershipJournal=address(0x71005);cfg.sourceMembershipJournalCodeHash=keccak256("injected fixed MembershipJournal runtime boundary");
        cfg.founder=address(0xF012);
    }
    function setUp()public virtual{
        string memory rpc=vm.envOr("BASE_FORK_RPC_URL",string(""));
        if(bytes(rpc).length==0){vm.skip(true);return;}
        vm.createSelectFork(rpc,_forkBlock());vm.setEvmVersion("prague");
        _role("REMOTE_NETWORK_VALIDATION",type(RemoteNetworkValidation).creationCode);
        _role("REMOTE_INSTALL_VALIDATION",type(RemoteInstallationValidation).creationCode);
        _role("FINALITY_STORE",type(CanonicalFinalityStore).creationCode);_role("STATE_VERIFIER",type(FinalizedStateProofVerifier).creationCode);
        _role("REMOTE_COORDINATOR",type(RemotePoolCoordinator).creationCode);
        // The JS deployment-tooling replay also authenticates the Registry
        // runtime compiled with its own release profile, not the test profile.
        string memory artifact=vm.envOr("REMOTE_COMPANY_REGISTRY_ARTIFACT",string(""));
        _role("REGISTRY",bytes(artifact).length==0?type(Registry).creationCode:vm.parseJsonBytes(vm.readFile(artifact),".bytecode.object"));
        _role("DEPOSITOR_VOTING",type(DepositorVoting).creationCode);
        _role("EXPOSURE_JOURNAL",type(GovernanceExposureJournal).creationCode);_role("TREASURY",type(Treasury).creationCode);
        _role("PRINCIPAL_WITNESS",type(LPPrincipalWitness).creationCode);_role("OBJECTIVE_SAFETY",type(ObjectivePoolSafety).creationCode);
        _role("ELIGIBILITY_MIRROR",type(GovernanceEligibilityMirror).creationCode);_role("CHECKPOINT_RECEIVER",type(FinalizedCheckpointReceiver).creationCode);
        _role("CHECKPOINT_JOURNAL",type(GovernanceCheckpointJournal).creationCode);_role("ADMISSION_GUARD",type(GovernanceAdmissionRegistry).creationCode);
        _role("NATIVE_USD_FEED",type(Wrapper).creationCode);
        _role("V3_FACTORY",type(ApprovedPoolFactory).creationCode);_role("V3_VALIDATOR",type(UniswapV3SuiteValidator).creationCode);_role("MARKET_RISK",type(UniswapV3MarketRisk).creationCode);
        // This constructor fixture uses Foundry's real local library links;
        // the production preparer instead commits every portable library hash.
        _role("PORTABLE_LIBRARIES",abi.encode(new address[](0),new bytes32[](0)));
        _role("PROTECTED_TEMPLATES",abi.encode(_protectedTemplates()));
        cfg.creationRoot=_root(_codeLeaves());deployer=new Deployer(cfg.creationRoot);
        cfg.chainId=block.chainid;cfg.network=keccak256("Base canonical test network");cfg.sourceChainId=42161;cfg.sourceNetwork=keccak256("Arbitrum canonical test network");
        _sourceBindings();
        cfg.nativeOraclePolicyHash=keccak256(abi.encode(WETH,ETH_FEED,SEQUENCER,uint256(3600)));
        cfg.componentDeployer=address(deployer);cfg.settlementUsdc=USDC;cfg.wrappedNative=WETH;cfg.nativeConversionFee=500;cfg.nativeConversionMaxInput=0.02 ether;
        cfg.ethereumStateOracle=address(0xE710);cfg.ccipRouter=CCIP;
        address[]memory owners=new address[](3);owners[0]=vm.addr(101);owners[1]=vm.addr(102);owners[2]=vm.addr(103);
        cfg.companySafe=IRealSafeFactoryRemote(SAFE_FACTORY).createProxyWithNonce(SAFE_SINGLETON,
            abi.encodeWithSignature("setup(address[],uint256,address,bytes,address,address,uint256,address)",owners,2,address(0),bytes(""),address(0),address(0),0,address(0)),2026110801);
        homePolicy=RollupStateOracle.Source(42161,cfg.sourceNetwork,2,address(0xA110),keccak256("injected Nitro L1 policy boundary"));
        cfg.homeConsensusPolicyHash=keccak256(abi.encode(homePolicy));
        cfg.networkValidation=_deploy("REMOTE_NETWORK_VALIDATION","");cfg.networkValidationCreationHash=keccak256(prefixes[_index("REMOTE_NETWORK_VALIDATION")]);
        cfg.installationValidation=_deploy("REMOTE_INSTALL_VALIDATION","");cfg.installationValidationCreationHash=keccak256(prefixes[_index("REMOTE_INSTALL_VALIDATION")]);
        roots=CanonicalFinalityStore(_deploy("FINALITY_STORE",abi.encode(address(this),cfg.ethereumStateOracle,CCIP)));cfg.finalityStore=address(roots);
        verifier=FinalizedStateProofVerifier(_deploy("STATE_VERIFIER",abi.encode(roots)));cfg.commandVerifier=address(verifier);
        cfg.settlementUsdFeed=_deploy("NATIVE_USD_FEED",abi.encode(USDC_FEED,SEQUENCER,uint256(3600)));
        coordinator=RemotePoolCoordinator(_deploy("REMOTE_COORDINATOR",abi.encode(cfg)));
        components.registry=_deploy("REGISTRY",abi.encode(address(coordinator)));
        components.voting=_deploy("DEPOSITOR_VOTING",abi.encode(components.registry));
        components.exposure=_deploy("EXPOSURE_JOURNAL",abi.encode(address(coordinator)));
        uint256 ti=_index("TREASURY");bytes memory ta=abi.encode(USDC,ROUTER,6e6,true,2e6);
        components.treasury=coordinator.deployTreasury(prefixes[ti],ta,bytes32("remote treasury"),_proof(_codeLeaves(),ti));
        certificates.push(N.ComponentCertificate("TREASURY",components.treasury,keccak256(prefixes[ti]),ta));
        components.principalWitness=_deploy("PRINCIPAL_WITNESS","");components.safety=_deploy("OBJECTIVE_SAFETY",abi.encode(address(coordinator),components.principalWitness));
        address mr=_deploy("CHECKPOINT_RECEIVER",abi.encode(uint256(42161),cfg.sourceNetwork,cfg.sourceMembershipJournal,cfg.sourceMembershipJournalCodeHash,verifier,uint64(10 days)));
        components.eligibilityMirror=_deploy("ELIGIBILITY_MIRROR",abi.encode(mr,components.principalWitness));
        components.checkpointJournal=_deploy("CHECKPOINT_JOURNAL",abi.encode(components.exposure,address(0),cfg.network));
        components.admissionGuard=_deploy("ADMISSION_GUARD",abi.encode(address(coordinator),cfg.founder,address(coordinator),coordinator.treasuryInstallationGuard()));
        components.nativeUsdFeed=_deploy("NATIVE_USD_FEED",abi.encode(ETH_FEED,SEQUENCER,uint256(3600)));
        components.settlementUsdFeed=cfg.settlementUsdFeed;
        components.treasuryMarketRisk=_deploy("MARKET_RISK",abi.encode(components.registry));
        riskCertificate=certificates[certificates.length-1];
        uint256 li=_index("PORTABLE_LIBRARIES");
        certificates.push(N.ComponentCertificate("PORTABLE_LIBRARIES",address(deployer),keccak256(prefixes[li]),
            abi.encode(new address[](0),new bytes32[](0),_proof(_codeLeaves(),li))));
        uint256 pt=_index("PROTECTED_TEMPLATES");
        certificates.push(N.ComponentCertificate("PROTECTED_TEMPLATES",address(deployer),keccak256(prefixes[pt]),
            abi.encode(_protectedTemplates(),_proof(_codeLeaves(),pt))));
        roots.configureRemoteAdmissions(address(coordinator), keccak256(abi.encodeCall(
            RemotePoolCoordinator.initialize, (components, certificates, homePolicy)
        )));
        beforeNetworkInitialization=vm.snapshotState();
        coordinator.initialize(components,certificates,homePolicy);
        _preparePool(bytes32("SUSHISWAP_V3"),false);
    }
    function _preparePool(bytes32 protocol,bool aliasModel)internal{
        address f1=components.settlementUsdFeed;
        address risk=components.treasuryMarketRisk;
        F.ChainBindings memory bindings=F.ChainBindings(cfg.founder,address(coordinator),components.registry,components.voting,components.exposure,components.treasury,DEX,NPM,ROUTER,USDC,components.nativeUsdFeed,cfg.companySafe);
        bytes32 feed0Leaf=keccak256(abi.encode(block.chainid,WETH,components.nativeUsdFeed,uint32(172800),bytes32("USD")));
        bytes32 feed1Leaf=keccak256(abi.encode(block.chainid,USDC,f1,uint32(172800),bytes32("USD")));
        bytes memory va=abi.encode(bindings,_pair(feed0Leaf,feed1Leaf),bytes32(0),SEQUENCER,risk,address(0),address(0),new bytes32[](0));
        uint256 vi=_index("V3_VALIDATOR");validator=UniswapV3SuiteValidator(coordinator.deploySuiteComponent(prefixes[vi],va,bytes32("remote validator"),_proof(_codeLeaves(),vi),true,protocol));
        validatorCertificate=N.ComponentCertificate("V3_VALIDATOR",address(validator),keccak256(prefixes[vi]),va);
        bytes memory fa=abi.encode(address(coordinator),cfg.founder,address(coordinator));uint256 fi=_index("V3_FACTORY");
        factory=ApprovedPoolFactory(coordinator.deploySuiteComponent(prefixes[fi],fa,bytes32("remote factory"),_proof(_codeLeaves(),fi),false,protocol));
        factoryCertificate=N.ComponentCertificate("V3_FACTORY",address(factory),keccak256(prefixes[fi]),fa);
        poolConfig.instanceId=aliasModel?keccak256("alias Base source EXPOSED instance"):keccak256("real Base source EXPOSED instance");
        poolConfig.modelId=aliasModel?keccak256("alias Base source EXPOSED model"):keccak256("real Base source EXPOSED model");
        poolConfig.token0=WETH;poolConfig.token1=USDC;poolConfig.dexPool=MARKET;poolConfig.feed0=components.nativeUsdFeed;poolConfig.feed1=f1;
        poolConfig.maxAge0=172800;poolConfig.maxAge1=172800;poolConfig.fee=500;poolConfig.decimals0=18;poolConfig.decimals1=6;
        poolConfig.feed0Proof=new bytes32[](1);poolConfig.feed0Proof[0]=feed1Leaf;
        poolConfig.feed1Proof=new bytes32[](1);poolConfig.feed1Proof[0]=feed0Leaf;
        poolConfig.depositCooldown=4 hours;poolConfig.depositMaxCacheAge=900;poolConfig.refundDelay=24 hours;poolConfig.dailyBotLimit=200;
        // This real market has only about 16 USD of conservative one-tick
        // capacity at the pinned block. Respect the native half-capacity guard;
        // the fixture proves installation, not production-market economics.
        poolConfig.minDepositUsdE8=1e8;poolConfig.maxDepositUsdE8=5e8;poolConfig.initMultiSwapTvl=10000;poolConfig.commissionBps=1000;poolConfig.botOperator=address(0xB07);
        poolConfig.strategyConfig=abi.encode(Engine.InitialConfig(900,900,3600,900,14400,3600,600,600,600,800,4000,300,4000,2000,2500,1250,5000,30,0));
        poolConfig.token0Route=abi.encodePacked(WETH,uint24(500),USDC);poolConfig.conversionMaxInput[0]=Treasury(payable(components.treasury)).conversionMaxInput(WETH);poolConfig.conversionMinUsdc[0]=1e6;
        poolConfig.conversionCooldown[0]=1 hours;poolConfig.conversionSlippageBps[0]=100;poolConfig.maxPoolTvlUsd=5_000_000;
        poolConfig.calibrationDigest=keccak256("FORK TEST ONLY");poolConfig.operationalEvidenceDigest=keccak256("FORK TEST ONLY");
        _prepareModel(protocol,G.Profile.EXPOSED);
    }

    function _prepareModel(bytes32 protocol,G.Profile profile) internal {
        delete poolPrefixes;delete poolProofs;
        bytes[] memory code = _modelCode(profile);
        bytes32[] memory leaves = new bytes32[](8);
        for (uint8 i; i < code.length; ++i) {
            poolPrefixes.push(code[i]);
            leaves[i] = keccak256(abi.encode(i, keccak256(code[i]), validator.argumentSchema(profile, i)));
        }
        for (uint256 i; i < code.length; ++i) {
            bytes32[] memory copy = new bytes32[](8);
            for (uint256 j; j < leaves.length; ++j) copy[j] = leaves[j];
            poolProofs.push(_proof(copy, i));
        }
        G.ModelPublication memory p=G.ModelPublication(poolConfig.modelId,block.chainid,protocol,address(factory),address(factory).codehash,address(validator),address(validator).codehash,_root(leaves),validator.economicHash(poolConfig),validator.configurationDomain(),bytes32(0),keccak256("local fixture review"),profile);
        _prepareCommand(p);
    }

    function _poolConfiguration() internal view virtual returns (bytes memory) { return abi.encode(poolConfig); }

    function _prepareCommand(G.ModelPublication memory p) internal virtual {
        bytes memory data = _poolConfiguration();
        bytes32 installHash = factory.previewInstallationHash(poolConfig.instanceId,validator,p.templateRoot,p.profile,data);
        G.InstanceRequest memory r=G.InstanceRequest(poolConfig.instanceId,poolConfig.modelId,keccak256(data),p.economicHash,installHash,poolConfig.calibrationDigest,block.chainid,poolConfig.fee, poolConfig.botOperator == address(0) ? keccak256("tested RPC capabilities") : bytes32(0));
        uint64 now_=uint64(block.timestamp);bytes32 decision=keccak256("injected adopted source decision");
        G.InstanceAuthorization memory a=G.InstanceAuthorization(r,decision,bytes32(0),address(0),now_,now_,0,1,1,1,G.InstanceState.Available);
        Gateway.Envelope memory e=Gateway.Envelope(Gateway.Kind.Installation,42161,block.chainid,decision,poolConfig.instanceId,poolConfig.modelId,keccak256(data),bytes32(0),1,now_,now_+57 days-1,0);
        command=N.Installation(e,p,a,data,address(0),bytes32(0),keccak256(validator.dependencyDescriptor(poolConfig,p.profile)),keccak256(abi.encode(_review(p))));
    }
    function _review(G.ModelPublication memory model) internal view returns(N.DependencyReview memory r){
        r.registry=address(0x71006);r.registryCodeHash=keccak256("fixed Arbitrum review fixture");r.suspensionSlot=1;
        (D.Dependency[] memory entries,,)=D.requirements(model.protocolId,validator.dependencyDescriptor(poolConfig,model.profile));
        r.keys=new bytes32[](entries.length+3);
        bytes32 family=keccak256(abi.encode(block.chainid,bytes32(uint256(uint160(DEX))),model.templateRoot,model.profile));
        r.keys[entries.length]=keccak256(abi.encode("LIQUIDHUB_MODEL_HOLD_V1",uint8(0),model.modelId));
        r.keys[entries.length+1]=keccak256(abi.encode("LIQUIDHUB_MODEL_HOLD_V1",uint8(1),family));
        r.keys[entries.length+2]=keccak256(abi.encode("LIQUIDHUB_MODEL_HOLD_V1",uint8(2),model.technicalFingerprint));
        for(uint256 i;i<entries.length;++i)r.keys[i]=entries[i].key;
    }
    function _create(address from,uint8 nonce)internal pure returns(address){return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694",from,bytes1(nonce))))));}
    function _state(bytes32 key,bytes32 value)internal returns(FinalizedStateProofVerifier.State memory state,bytes[]memory proof){
        return _journalState(cfg.sourceCommandJournal,cfg.sourceCommandJournalCodeHash,key,value);
    }
    function _journalState(address source,bytes32 runtime,bytes32 key,bytes32 value)internal returns(FinalizedStateProofVerifier.State memory state,bytes[]memory proof){
        bytes32 slot=keccak256(abi.encode(key,uint256(0)));proof=new bytes[](1);
        proof[0]=bytes.concat(hex"f844a120",keccak256(abi.encode(slot)),hex"a1a0",value);
        state=_accountRoot(source,runtime,keccak256(proof[0]));
    }
    function _accountRoot(address subject,bytes32 codeHash,bytes32 storageRoot)internal returns(FinalizedStateProofVerifier.State memory state){
        bytes memory account=bytes.concat(hex"f8448080a0",storageRoot,hex"a0",codeHash);
        bytes[]memory accounts=new bytes[](1);accounts[0]=bytes.concat(hex"f86aa120",keccak256(abi.encodePacked(subject)),hex"b846",account);
        uint64 number=++sourceHeight;
        bytes32 blockHash=keccak256(abi.encode(accounts[0],block.timestamp,number));
        RollupStateOracle.Root memory root=RollupStateOracle.Root(homePolicy,blockHash,keccak256(accounts[0]),number,uint64(block.timestamp),uint64(block.timestamp),address(0),false);
        GovernanceCCIPMessage.Inbound memory message=GovernanceCCIPMessage.Inbound(keccak256(abi.encode(root)),5009297550715157269,abi.encode(cfg.ethereumStateOracle),abi.encode(block.chainid,address(roots),root),new GovernanceCCIPMessage.TokenAmount[](0));
        vm.prank(CCIP);roots.ccipReceive(message);
        state=FinalizedStateProofVerifier.State(42161,cfg.sourceNetwork,blockHash,subject,codeHash,accounts);
    }
    function _dependencyState(N.DependencyReview memory review,bytes32 suspended)internal returns(FinalizedStateProofVerifier.State memory s,bytes[][]memory proofs){
        bytes[] memory path;
        bytes32 root=keccak256(hex"80");
        if(suspended!=0){
            bytes32 slot=keccak256(abi.encode(suspended,review.suspensionSlot));
            path=new bytes[](1);path[0]=bytes.concat(hex"e3a120",keccak256(abi.encode(slot)),hex"01");
            root=keccak256(path[0]);
        }else path=new bytes[](0);
        proofs=new bytes[][](review.keys.length);
        for(uint256 i;i<proofs.length;++i)proofs[i]=path;
        s=_accountRoot(review.registry,review.registryCodeHash,root);
    }
    function _importCommand()internal{
        bytes32 digest=keccak256(abi.encode(cfg.sourceGateway,command.envelope));
        (FinalizedStateProofVerifier.State memory s,bytes[]memory p)=_state(N.installationKey(digest),keccak256(abi.encode(command)));
        assertTrue(coordinator.importInstallation(command,s,p,factoryCertificate,validatorCertificate,riskCertificate));
        assertFalse(coordinator.importInstallation(command,s,p,factoryCertificate,validatorCertificate,riskCertificate));
    }
    function _import()internal{
        _importCommand();
        N.DependencyReview memory review=_review(command.model);
        (FinalizedStateProofVerifier.State memory s,bytes[][]memory proofs)=_dependencyState(review,bytes32(0));
        assertTrue(coordinator.installationBook().refreshDependencyProofs(poolConfig.instanceId,review,s,proofs));
    }
    function _preparedSuite()internal returns(F.Suite memory suite){
        _import();vm.prank(keeper);address workspace=factory.start(poolConfig.instanceId,command.configuration,poolPrefixes[0],poolProofs[0]);
        for(uint256 i=1;i<poolPrefixes.length;++i){vm.prank(keeper);factory.advance(poolConfig.instanceId,poolPrefixes[i],poolProofs[i]);}
        suite=PoolSuiteInstaller(workspace).suite();
        vm.prank(keeper);vm.expectRevert();
        Treasury(payable(components.treasury)).installApprovedSource(poolConfig.instanceId,address(factory));
        assertFalse(Treasury(payable(components.treasury)).revenueSourceSealed(suite.vault));
    }
    function _installedSuite()internal returns(F.Suite memory suite){
        suite=_preparedSuite();
        vm.prank(keeper);factory.finish(poolConfig.instanceId);
        assertTrue(Treasury(payable(components.treasury)).revenueSourceSealed(suite.vault));
    }
    function _finishAfterPredecessorRetired(F.Suite memory predecessor) internal returns(F.Suite memory suite) {
        suite=_preparedSuite();
        bytes memory duplicate=abi.encodeWithSelector(Registry.DuplicatePool.selector,predecessor.vault);
        vm.expectRevert(duplicate); vm.prank(keeper); factory.finish(poolConfig.instanceId);
        vm.prank(cfg.companySafe); PauseController(predecessor.pause).closeForSafety(2,keccak256("fork incident"));
        vm.expectRevert(duplicate); vm.prank(keeper); factory.finish(poolConfig.instanceId);
        Registry(components.registry).governanceFinalizeRetired(predecessor.vault);
        vm.prank(keeper); factory.finish(poolConfig.instanceId);
        assertTrue(Treasury(payable(components.treasury)).revenueSourceSealed(suite.vault));
    }
    function _invest(F.Suite memory suite)internal{ _investAmount(suite,5e6); }
    // The ownership key includes the pair. Exercise the five-pool floor with
    // five genuinely different markets on the fork's Sushi factory.
    function _createReceiptMarket() internal returns(address token,address market) {
        BaseTestReceipt receipt=new BaseTestReceipt(USDC);
        token=address(receipt);
        address first=token<USDC?token:USDC;
        address second=token<USDC?USDC:token;
        uint256 amount=2_000_000e6;
        deal(USDC,address(this),2*amount);
        IERC20(USDC).approve(token,amount);
        receipt.deposit(amount);
        // Start inside tick zero. At an exact tick boundary the smaller of the
        // two conservative one-tick exit capacities is correctly zero.
        uint160 sqrtPrice=uint160((uint256(1)<<96)*1_000_025/1_000_000);
        market=INonfungiblePositionManager(NPM).createAndInitializePoolIfNecessary(first,second,100,sqrtPrice);
        // Preserve the initial observation when the first vault mints two hours later.
        IUniswapV3Pool(market).increaseObservationCardinalityNext(16);
        IERC20(first).approve(NPM,amount);
        IERC20(second).approve(NPM,amount);
        INonfungiblePositionManager(NPM).mint(INonfungiblePositionManager.MintParams(first,second,100,-100,100,amount,amount,amount/2,amount/2,address(this),block.timestamp));
    }
    function _installReceiptPeer(address token,address market,uint256 minimum) internal returns(F.Suite memory) {
        bool first=token<USDC;
        poolConfig.token0=first?token:USDC; poolConfig.token1=first?USDC:token;
        poolConfig.feed0=components.settlementUsdFeed; poolConfig.feed1=components.settlementUsdFeed;
        poolConfig.decimals0=6; poolConfig.decimals1=6; poolConfig.fee=100;
        poolConfig.dexPool=market; poolConfig.minDepositUsdE8=minimum; poolConfig.maxDepositUsdE8=minimum*2;
        poolConfig.instanceId=keccak256(abi.encode("receipt pool",token));
        poolConfig.modelId=keccak256(abi.encode("receipt model",token));
        bytes32 leaf0=keccak256(abi.encode(block.chainid,poolConfig.token0,poolConfig.feed0,uint32(172800),bytes32("USD")));
        bytes32 leaf1=keccak256(abi.encode(block.chainid,poolConfig.token1,poolConfig.feed1,uint32(172800),bytes32("USD")));
        poolConfig.feed0Proof[0]=leaf1;poolConfig.feed1Proof[0]=leaf0;
        bytes32 pair=keccak256(abi.encode(block.chainid,poolConfig.token0,poolConfig.token1,bytes32("STABLE")));
        bytes memory args=abi.encode(validator.chainBindings(),_pair(leaf0,leaf1),pair,SEQUENCER,components.treasuryMarketRisk,address(0),address(0),new bytes32[](0));
        uint256 vi=_index("V3_VALIDATOR");bytes32 protocol=command.model.protocolId;
        validator=UniswapV3SuiteValidator(coordinator.deploySuiteComponent(prefixes[vi],args,bytes32("receipt model"),_proof(_codeLeaves(),vi),true,protocol));
        validatorCertificate=N.ComponentCertificate("V3_VALIDATOR",address(validator),keccak256(prefixes[vi]),args);
        poolConfig.strategyConfig=abi.encode(Engine.InitialConfig(900,900,3600,900,14400,3600,100,100,50,300,4000,300,4000,2000,2500,1250,5000,5,0));
        poolConfig.stableVotingBounds=[uint32(200),500,50,7200,28800,7200,1000,2500,500,2000,4000,500];
        delete poolConfig.token0Route;delete poolConfig.token1Route;
        delete poolConfig.conversionMaxInput;delete poolConfig.conversionMinUsdc;delete poolConfig.conversionCooldown;delete poolConfig.conversionSlippageBps;
        bytes memory route=abi.encodePacked(token,uint24(100),USDC);
        if(first)poolConfig.token0Route=route;else poolConfig.token1Route=route;
        uint256 index=first?0:1;
        poolConfig.conversionMaxInput[index]=26e6;poolConfig.conversionMinUsdc[index]=1e6;
        poolConfig.conversionCooldown[index]=1 hours;poolConfig.conversionSlippageBps[index]=100;
        _prepareModel(protocol,G.Profile.STABLE);
        return _installedSuite();
    }
    function _seedFivePeers(uint256 minimum,uint256 amount) internal {
        address[5] memory tokens;address[5] memory markets;
        for(uint256 i;i<5;++i)(tokens[i],markets[i])=_createReceiptMarket();
        vm.warp(vm.getBlockTimestamp()+2 hours);
        for(uint256 i;i<5;++i){
            F.Suite memory peer=_installReceiptPeer(tokens[i],markets[i],minimum);
            _investAmount(peer,amount);
            assertEq(Vault(payable(peer.vault)).minDepositUSD(),minimum);
        }
    }
    function _investAmount(F.Suite memory suite, uint256 amountUsdc)internal{
        _processDeposit(suite,amountUsdc);
        coordinator.publishStarted(poolConfig.instanceId);
    }
    function _processDeposit(F.Suite memory suite, uint256 amountUsdc)internal{
        bool usdcFirst=poolConfig.token0==USDC;
        deal(USDC,user,amountUsdc);vm.startPrank(user);IERC20(USDC).approve(suite.vault,amountUsdc);
        Vault(payable(suite.vault)).deposit(usdcFirst?amountUsdc:0,usdcFirst?0:amountUsdc);vm.stopPrank();
        if (Engine(suite.engine).checkpointDue()) { vm.prank(keeper); Engine(suite.engine).checkpointMarketState(); }
        RangeManager(suite.rangeManager).refreshPriceCache();
        (bool zero,uint256 amount)=Vault(payable(suite.vault)).getDepositSwapParams();uint256[]memory inputs=new uint256[](amount==0?0:1);uint256[]memory outputs=new uint256[](inputs.length);
        if(amount>0){(uint128 p0,uint128 p1,,,,)=RangeManager(suite.rangeManager).priceCache();inputs[0]=amount;
            uint256 unit0=10**uint256(poolConfig.decimals0); uint256 unit1=10**uint256(poolConfig.decimals1);
            outputs[0]=zero?amount*uint256(p0)*unit1/uint256(p1)/unit0*99/100:amount*uint256(p1)*unit0/uint256(p0)/unit1*99/100;}
        vm.prank(keeper);Vault(payable(suite.vault)).processDepositPermissionless(inputs,outputs,zero?poolConfig.token0:poolConfig.token1,zero?poolConfig.token1:poolConfig.token0);
    }
    function _retirement(F.Suite memory suite,bytes32 evidence)internal view returns(N.Retirement memory retirement){
        bytes32 pool=keccak256(abi.encode(block.chainid,suite.vault,poolConfig.instanceId));
        uint64 now_=uint64(block.timestamp);
        retirement=N.Retirement(Gateway.Envelope(Gateway.Kind.Retirement,42161,block.chainid,keccak256("adopted global retirement"),
            poolConfig.instanceId,poolConfig.modelId,keccak256(abi.encode(pool,uint8(1),evidence)),pool,2,now_,now_+7 days,1),1,evidence);
    }
}

contract RemotePoolCoordinatorBaseForkTest is RemotePoolCoordinatorBaseFixture {
    using stdStorage for StdStorage;

    function _signLocalCall(uint256 key,bytes32 digest) private pure returns(bytes memory) {
        (uint8 v,bytes32 r,bytes32 s)=vm.sign(key,digest);
        return abi.encodePacked(r,s,v);
    }

    function testManualCompanySafeAndCanonicalKeeperReceipt() public {
        F.Suite memory suite=_preparedSuite();
        PoolSuiteInstaller installer=PoolSuiteInstaller(factory.installers(poolConfig.instanceId));
        vm.prank(address(factory));
        installer.configure();
        assertNotEq(cfg.founder,cfg.companySafe);
        assertEq(coordinator.founder(),cfg.founder);
        assertEq(coordinator.companySafe(),cfg.companySafe);
        bytes32 protocol=command.model.protocolId;
        bytes memory data=abi.encodeCall(coordinator.registerCompanyVault,
            (suite.vault,suite.engine,suite.hedge,poolConfig.modelId,uint8(command.model.profile),protocol,1));
        vm.prank(cfg.founder);
        vm.expectRevert(RemotePoolCoordinator.Unauthorized.selector);
        coordinator.registerCompanyVault(suite.vault,suite.engine,suite.hedge,poolConfig.modelId,uint8(command.model.profile),protocol,1);
        IBaseCompanySafe safe=IBaseCompanySafe(cfg.companySafe);
        bytes32 digest=safe.getTransactionHash(address(coordinator),0,data,0,0,0,0,address(0),address(0),safe.nonce());
        bytes memory a=_signLocalCall(101,digest);
        bytes memory b=_signLocalCall(102,digest);
        bytes memory signatures=vm.addr(101)<vm.addr(102)?bytes.concat(a,b):bytes.concat(b,a);
        assertTrue(safe.execTransaction(address(coordinator),0,data,0,0,0,0,address(0),payable(address(0)),signatures));
        bytes32 instance=keccak256(abi.encode("company-manual",block.chainid,suite.vault));
        bytes32 canonical=keccak256(abi.encode(block.chainid,suite.vault,instance));
        bytes32 receipt=keccak256(abi.encode(block.chainid,suite.vault,poolConfig.modelId,suite.engine,suite.hedge,protocol,uint32(1)));
        assertTrue(coordinator.companyInstalled(suite.vault));
        assertEq(coordinator.poolVault(canonical),suite.vault);
        assertEq(coordinator.companyInstallationHash(canonical),receipt);
        assertEq(coordinator.companyInstallationHash(instance),bytes32(0));
        assertTrue(Registry(components.registry).isDepositorVotingPool(suite.vault,suite.engine,suite.hedge,poolConfig.modelId));
        _processDeposit(suite,5e6);
        (uint256 shares,,,,,,,,)=Vault(payable(suite.vault)).userInfo(user);
        assertGt(shares,0);
        coordinator.publishCompanyStarted(canonical);
        assertTrue(Registry(components.registry).isCanonicalActive(suite.vault));
        // Optional isolated replay of the actual contracts by the JS exporter and keepers.
        string memory output=vm.envOr("REMOTE_COMPANY_KEEPER_FIXTURE",string(""));
        if(bytes(output).length!=0){
            vm.writeFile(string.concat(output,"/receipt.hex"),vm.toString(abi.encode(
                address(coordinator),cfg.companySafe,cfg.founder,components.registry,components.treasury,
                suite,receipt,canonical,data,shares)));
            vm.dumpState(string.concat(output,"/allocs.json"));
        }
        vm.warp(block.timestamp+4 hours+1);vm.roll(block.number+1);
        vm.prank(user);Vault(payable(suite.vault)).withdrawPercentage(100);
        (shares,,,,,,,,)=Vault(payable(suite.vault)).userInfo(user);
        assertEq(shares,0);
    }

    function testManualRegistrationRequiresTheBaseSafeAsTreasurySigner() public {
        F.Suite memory suite = _preparedSuite();
        PoolSuiteInstaller installer = PoolSuiteInstaller(factory.installers(poolConfig.instanceId));
        vm.prank(address(factory));
        installer.configure();
        Treasury treasury = Treasury(payable(components.treasury));
        uint256 beforeRegistration = vm.snapshotState();
        stdstore.target(address(treasury)).sig("company()").enable_packed_slots().checked_write(keeper);
        vm.prank(cfg.companySafe);
        vm.expectRevert(RemoteTreasuryInstallationGuard.InvalidPublication.selector);
        coordinator.registerCompanyVault(suite.vault, suite.engine, suite.hedge, poolConfig.modelId,
            uint8(command.model.profile), command.model.protocolId, 1);
        assertFalse(coordinator.companyInstalled(suite.vault));
        assertFalse(Registry(components.registry).isRegistered(suite.vault));
        assertTrue(vm.revertToState(beforeRegistration));
        assertEq(treasury.company(), cfg.companySafe);
        vm.prank(cfg.companySafe);
        coordinator.registerCompanyVault(suite.vault, suite.engine, suite.hedge, poolConfig.modelId,
            uint8(command.model.profile), command.model.protocolId, 1);
        assertTrue(coordinator.companyInstalled(suite.vault));
        assertTrue(Registry(components.registry).isRegistered(suite.vault));
    }

    function testNativeFeesSettleBeforeAnyPoolIsInstalled() public {
        Treasury t=Treasury(payable(components.treasury));
        assertTrue(t.assetSealed(WETH));assertTrue(t.assetSealed(USDC));
        assertEq(t.conversionMaxInput(WETH),cfg.nativeConversionMaxInput);
        assertEq(t.swapFeeds(USDC),components.settlementUsdFeed);
        vm.deal(address(this),0.002 ether);
        (bool wrapped,)=WETH.call{value:0.002 ether}(abi.encodeWithSignature("deposit()"));
        assertTrue(wrapped);assertTrue(IERC20(WETH).transfer(address(t),0.002 ether));
        uint256 before=IERC20(USDC).balanceOf(address(t));
        vm.prank(keeper);uint256 received=t.convertFeesToUSDC(WETH);
        assertGt(received,1e6);assertEq(IERC20(USDC).balanceOf(address(t))-before,received);
    }
    function testSafeSuspensionsGuardInTransitAndInstallingPoolsUntilActivation() public {
        RemoteInstallationBook book=coordinator.installationBook();
        N.DependencyReview memory review=_review(command.model);
        bytes32 id=poolConfig.instanceId;
        bytes32 key=review.keys[0];bytes32 evidence=keccak256("outage");
        vm.expectRevert(RemoteInstallationBook.Unauthorized.selector);book.setDependencySuspended(key,true,evidence);
        vm.prank(cfg.companySafe);book.setDependencySuspended(key,true,evidence);
        _importCommand();
        vm.expectRevert();coordinator.assertCanStart(id);
        (FinalizedStateProofVerifier.State memory first,bytes[][] memory clearProof)=_dependencyState(review,bytes32(0));
        book.refreshDependencyProofs(id,review,first,clearProof);
        vm.expectRevert();coordinator.assertCanStart(id);
        vm.prank(cfg.companySafe);book.setDependencySuspended(key,false,evidence);
        _start();
        for(uint256 i=1;i<6;++i){vm.prank(keeper);factory.advance(id,poolPrefixes[i],poolProofs[i]);}
        (FinalizedStateProofVerifier.State memory second,bytes[][] memory blockedProof)=_dependencyState(review,key);
        vm.expectRevert();coordinator.assertCanContinue(id);
        assertFalse(book.refreshDependencyProofs(id,review,second,blockedProof));
        assertFalse(coordinator.externalDependenciesApproved(command.model.protocolId,validator.dependencyDescriptor(poolConfig,G.Profile.EXPOSED)));
        vm.expectRevert();book.refreshDependencyProofs(id,review,first,clearProof);
        vm.startPrank(cfg.companySafe);
        book.setDependencySuspended(key,true,evidence);book.setDependencySuspended(key,false,evidence);
        vm.stopPrank();
        vm.expectRevert();factory.finish(id);
        (FinalizedStateProofVerifier.State memory third,bytes[][] memory restoredProof)=_dependencyState(review,bytes32(0));
        assertTrue(book.refreshDependencyProofs(id,review,third,restoredProof));
        vm.prank(keeper);factory.finish(id);
        assertEq(uint8(coordinator.authorization(id).state),uint8(G.InstanceState.Activated));
    }
    function testTwoModelsShareApprovedExternalServicesButKeepIndependentInstallationProofs() public {
        _importCommand();
        bytes32 first = poolConfig.instanceId;
        bytes memory firstRaw = command.configuration;
        N.DependencyReview memory firstReview = _review(command.model);
        bytes memory descriptor = validator.dependencyDescriptor(poolConfig,G.Profile.EXPOSED);
        poolConfig.instanceId = keccak256("second instance");
        poolConfig.modelId = keccak256("second model");
        G.ModelPublication memory secondModel = command.model;
        secondModel.modelId = poolConfig.modelId;
        _prepareCommand(secondModel);
        _importCommand();
        assertEq(command.dependencyDigest,keccak256(descriptor));
        N.DependencyReview memory secondReview = _review(command.model);
        bytes32 modelHold = secondReview.keys[secondReview.keys.length-N.MODEL_HOLD_COUNT];
        (FinalizedStateProofVerifier.State memory state,bytes[][] memory proofs) = _dependencyState(secondReview,modelHold);
        RemoteInstallationBook book = coordinator.installationBook();
        assertTrue(book.refreshDependencyProofs(first,firstReview,state,proofs));
        assertFalse(book.refreshDependencyProofs(poolConfig.instanceId,secondReview,state,proofs));
        assertTrue(coordinator.externalDependenciesApproved(secondModel.protocolId,descriptor));
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);
        coordinator.assertCanStart(poolConfig.instanceId);
        bytes32 firstModelHold = firstReview.keys[firstReview.keys.length-N.MODEL_HOLD_COUNT];
        vm.prank(cfg.companySafe);
        book.setDependencySuspended(firstModelHold,true,keccak256("local review"));
        assertTrue(coordinator.externalDependenciesApproved(secondModel.protocolId,descriptor));
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);
        coordinator.assertCanStart(first);
        vm.prank(cfg.companySafe);
        book.setDependencySuspended(firstModelHold,false,keccak256("local review closed"));
        vm.startPrank(keeper);
        factory.start(first,firstRaw,poolPrefixes[0],poolProofs[0]);
        for (uint256 i=1;i<6;++i) factory.advance(first,poolPrefixes[i],poolProofs[i]);
        factory.finish(first);
        vm.stopPrank();
        assertTrue(coordinator.finalizedInstallation(first));
    }

    function testGovernedEconomicsRecheckedBeforeRemoteActivation() public {
        poolConfig.commissionBps = 1750;
        assertEq(validator.economicHash(poolConfig),command.model.economicHash);
        _prepareCommand(command.model);
        _import();
        bytes32 instance = poolConfig.instanceId;
        address installer = factory.start(instance,abi.encode(poolConfig),poolPrefixes[0],poolProofs[0]);
        for (uint256 i=1;i<6;++i) factory.advance(instance,poolPrefixes[i],poolProofs[i]);
        F.Suite memory suite = PoolSuiteInstaller(installer).suite();
        // This read belongs to the common economic guard, after the DEX
        // configuration and Treasury source installation would otherwise pass.
        vm.mockCall(components.treasury,abi.encodeWithSignature("governancePolicy()"),abi.encode(address(coordinator),address(coordinator),address(0)));
        vm.expectRevert(bytes4(keccak256("InvalidPublication()")));
        factory.finish(instance);
        assertFalse(coordinator.finalizedInstallation(instance));
        assertFalse(Treasury(payable(components.treasury)).revenueSourceSealed(suite.vault));
        vm.clearMockedCalls();
        vm.expectCall(address(coordinator.treasuryInstallationGuard()),abi.encodeWithSignature(
            "assertGovernedEconomics(address,address,address,address,address,address,address,address)",
            cfg.companySafe,address(coordinator),address(coordinator),components.registry,components.treasury,
            suite.vault,suite.engine,suite.hedge));
        factory.finish(instance);
        assertTrue(coordinator.finalizedInstallation(instance));
        assertEq(Vault(payable(suite.vault)).commissionRate(),1750);
        assertEq(GovernanceFeeRebate(suite.rebate).NORMAL_BPS(),1750);
        assertEq(GovernanceFeeRebate(suite.rebate).AUTHOR_BPS(),100);
        // An otherwise permitted rate still has to match this particular vote.
        vm.mockCall(suite.vault,abi.encodeWithSignature("commissionRate()"),abi.encode(uint256(1500)));
        RemoteTreasuryInstallationGuard guard = coordinator.treasuryInstallationGuard();
        vm.expectRevert(bytes4(keccak256("InvalidPublication()")));
        guard.assertAuthorBinding(address(coordinator),instance,suite.vault);
    }

    function testImportedAddressApprovalCannotRaiseLocalRouteCapacity() public {
        assertEq(block.chainid, 8453);
        D.Routing memory routes;
        // Existing Base cbBTC, proposed as a bridge token. This checks permissions, not swap depth.
        routes.hedgeBridgeToken = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
        assertGt(routes.hedgeBridgeToken.code.length, 0);
        routes.hedgeBridgeFee0 = 500;
        routes.hedgeBridgeFee1 = 500;
        poolConfig.liquidityRoutes = abi.encode(routes);
        _prepareCommand(command.model);
        bytes32 key = validator.routeCapacityKey(WETH, USDC, poolConfig.fee, poolConfig.liquidityRoutes);
        bytes memory descriptor = validator.dependencyDescriptor(poolConfig, G.Profile.EXPOSED);
        bytes32 protocol = command.model.protocolId;
        assertFalse(coordinator.externalDependenciesApproved(protocol, descriptor));
        _import();
        assertTrue(coordinator.externalDependenciesApproved(protocol, descriptor));
        (uint64 capital, uint32 swap, uint16 share) = validator.externalRouteEnvelopes(key);
        assertEq(capital, 0); assertEq(swap, 0); assertEq(share, 0);
        bytes32 evidence = keccak256("fork-only capacity qualification");
        vm.prank(address(coordinator));
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        validator.setExternalRouteEnvelope(WETH, USDC, poolConfig.fee, poolConfig.liquidityRoutes, 250000, 100000, 1000, evidence);
        vm.prank(cfg.companySafe);
        validator.setExternalRouteEnvelope(WETH, USDC, poolConfig.fee, poolConfig.liquidityRoutes, 250000, 100000, 1000, evidence);
        N.DependencyReview memory review = _review(command.model);
        (FinalizedStateProofVerifier.State memory state, bytes[][] memory proofs) = _dependencyState(review, bytes32(0));
        assertTrue(coordinator.installationBook().refreshDependencyProofs(poolConfig.instanceId, review, state, proofs));
        (capital, swap, share) = validator.externalRouteEnvelopes(key);
        assertEq(capital, 250000); assertEq(swap, 100000); assertEq(share, 1000);
    }

    function testDependencyProofMustMatchTheExactReviewAndExpireAfterTenDays() public {
        _importCommand();
        bytes32 id=poolConfig.instanceId;
        N.DependencyReview memory review=_review(command.model);
        (FinalizedStateProofVerifier.State memory s,bytes[][] memory proofs)=_dependencyState(review,bytes32(0));
        RemoteInstallationBook book=coordinator.installationBook();
        bytes32 key=review.keys[0];
        review.keys[0]=keccak256("other dependency");
        vm.expectRevert();book.refreshDependencyProofs(id,review,s,proofs);
        review.keys[0]=key;assertTrue(book.refreshDependencyProofs(id,review,s,proofs));
        uint256 observedAt=vm.getBlockTimestamp();
        vm.warp(observedAt+10 days);coordinator.assertCanStart(id);
        vm.warp(observedAt+10 days+1);vm.expectRevert();coordinator.assertCanStart(id);
        (s,proofs)=_dependencyState(review,bytes32(0));
        _exportKeeperReplay(book,id,review,s,proofs);
        assertTrue(book.refreshDependencyProofs(id,review,s,proofs));
        coordinator.assertCanStart(id);
    }
    /// @dev Optional local Anvil signer fixture. Capture only the real runtime
    /// and storage touched by the public proof method, before the transaction.
    function _exportKeeperReplay(RemoteInstallationBook book,bytes32 id,N.DependencyReview memory review,
        FinalizedStateProofVerifier.State memory state,bytes[][] memory proofs) internal {
        string memory output=vm.envOr("REMOTE_KEEPER_SIGNER_FIXTURE",string(""));
        if(bytes(output).length==0)return;
        uint256 snapshot=vm.snapshotState();
        vm.record();
        assertTrue(book.refreshDependencyProofs(id,review,state,proofs));
        address[5] memory accounts=[address(book),cfg.installationValidation,cfg.commandVerifier,cfg.finalityStore,address(coordinator)];
        bytes32[][] memory slots=new bytes32[][](accounts.length);
        for(uint256 i;i<accounts.length;++i)(slots[i],)=vm.accesses(accounts[i]);
        assertTrue(vm.revertToStateAndDelete(snapshot));
        bytes[] memory runtimes=new bytes[](accounts.length);
        bytes32[][] memory values=new bytes32[][](accounts.length);
        for(uint256 i;i<accounts.length;++i){
            runtimes[i]=accounts[i].code;
            values[i]=new bytes32[](slots[i].length);
            for(uint256 j;j<slots[i].length;++j)values[i][j]=vm.load(accounts[i],slots[i][j]);
        }
        vm.writeFile(output,vm.toString(abi.encode(vm.getBlockTimestamp(),id,review,state,proofs,accounts,runtimes,slots,values)));
    }
    function testBaseTwoFactoryVaultsShareTheSealedRouteWithIndependentConversionCapacity() public {
        Treasury treasury = Treasury(payable(components.treasury));
        uint256 chainCapacity = treasury.conversionMaxInput(WETH);
        F.Suite memory first = _installedSuite();
        uint256 firstCapacity = poolConfig.conversionMaxInput[0];
        poolConfig.instanceId = keccak256("same model second fee source");
        poolConfig.conversionMaxInput[0] = firstCapacity * 99 / 100;
        _prepareCommand(command.model);
        F.Suite memory second = _finishAfterPredecessorRetired(first);
        (uint256 firstLimit,,) = treasury.sourceConversionLimits(first.vault,WETH);
        (uint256 secondLimit,uint256 minimum,uint64 cadence) = treasury.sourceConversionLimits(second.vault,WETH);
        assertEq(firstLimit,firstCapacity);
        assertEq(secondLimit,firstCapacity * 99 / 100);
        assertEq(minimum,1e6); assertEq(cadence,1 hours);
        assertEq(treasury.conversionMaxInput(WETH),chainCapacity);
        assertEq(treasury.rescueSafe(),cfg.companySafe);
    }

    function testBaseTwoStableFactoryPoolsReuseApprovedDependencies() public {
        // Base's real bridged/native USDC pair at the pinned block. Its bridged USD
        // reference is the underlying feed used by Aave's capped USDC adapter.
        address bridged = 0xd9aAEc86B65D86f6A7B5B1b0c42FFA531710b6CA;
        address bridgedFeed = address(new Wrapper(0x1550207eAeB590D1557a6E6C066D3d57B5A4Dc65, SEQUENCER, 3600));
        poolConfig.instanceId = keccak256("Base STABLE first");
        poolConfig.modelId = keccak256("Base STABLE model");
        poolConfig.token0 = USDC;
        poolConfig.token1 = bridged;
        poolConfig.decimals0 = 6;
        poolConfig.decimals1 = 6;
        poolConfig.dexPool = 0xD3f749adA01aF29a713545Fb6b8E782B49A75a20;
        poolConfig.fee = 100;
        poolConfig.feed0 = components.settlementUsdFeed;
        poolConfig.feed1 = bridgedFeed;
        bytes32 leaf0 = keccak256(abi.encode(block.chainid,USDC,poolConfig.feed0,uint32(172800),bytes32("USD")));
        bytes32 leaf1 = keccak256(abi.encode(block.chainid,bridged,bridgedFeed,uint32(172800),bytes32("USD")));
        bytes32 stablePair = keccak256(abi.encode(block.chainid,USDC,bridged,bytes32("STABLE")));
        poolConfig.feed0Proof[0] = leaf1;
        poolConfig.feed1Proof[0] = leaf0;
        bytes memory args = abi.encode(validator.chainBindings(),_pair(leaf0,leaf1),stablePair,SEQUENCER,components.treasuryMarketRisk,address(0),address(0),new bytes32[](0));
        uint256 vi = _index("V3_VALIDATOR");
        bytes32 protocol = command.model.protocolId;
        validator = UniswapV3SuiteValidator(coordinator.deploySuiteComponent(prefixes[vi],args,bytes32("Base stable validator"),_proof(_codeLeaves(),vi),true,protocol));
        validatorCertificate = N.ComponentCertificate("V3_VALIDATOR",address(validator),keccak256(prefixes[vi]),args);
        poolConfig.strategyConfig = abi.encode(Engine.InitialConfig(900,900,3600,900,14400,3600,100,100,50,300,4000,300,4000,2000,2500,1250,5000,5,0));
        poolConfig.stableVotingBounds = [uint32(200),500,50,7200,28800,7200,1000,2500,500,2000,4000,500];
        delete poolConfig.token0Route;
        poolConfig.token1Route = abi.encodePacked(bridged,uint24(100),USDC);
        poolConfig.conversionMaxInput = [uint256(0),uint256(26e6)];
        poolConfig.conversionMinUsdc = [uint256(0),uint256(1e6)];
        poolConfig.conversionCooldown = [uint64(0),uint64(1 hours)];
        poolConfig.conversionSlippageBps = [uint16(0),uint16(100)];
        _prepareModel(protocol,G.Profile.STABLE);
        bytes32 reviewed = keccak256(validator.dependencyDescriptor(poolConfig,G.Profile.STABLE));
        // The historical Sushi market is below the protocol's TVL filter.
        // Seed an actual V3 position only on this fork and keep all admission checks.
        vm.expectRevert(bytes("TVL below filter"));
        validator.validateProposalConfiguration(abi.encode(poolConfig),G.Profile.STABLE);
        address marketMaker = makeAddr("Base stable fork liquidity provider");
        deal(USDC,marketMaker,100_000e6);
        deal(bridged,marketMaker,100_000e6);
        vm.startPrank(marketMaker);
        IERC20(USDC).approve(NPM,100_000e6);
        IERC20(bridged).approve(NPM,100_000e6);
        INonfungiblePositionManager(NPM).mint(INonfungiblePositionManager.MintParams({
            token0:USDC, token1:bridged, fee:100, tickLower:-100, tickUpper:100,
            amount0Desired:100_000e6, amount1Desired:100_000e6, amount0Min:40_000e6, amount1Min:40_000e6,
            recipient:marketMaker, deadline:block.timestamp
        }));
        vm.stopPrank();
        // Newly minted spot liquidity alone cannot qualify the proposed deposit cap.
        vm.expectRevert(UniswapV3SuiteValidator.InvalidConfiguration.selector);
        validator.validateProposalConfiguration(abi.encode(poolConfig),G.Profile.STABLE);
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        validator.validateProposalConfiguration(abi.encode(poolConfig),G.Profile.STABLE);
        F.Suite memory first = _installedSuite();
        poolConfig.instanceId = keccak256("Base STABLE second");
        _prepareCommand(command.model);
        assertEq(keccak256(validator.dependencyDescriptor(poolConfig,G.Profile.STABLE)),reviewed);
        F.Suite memory second = _finishAfterPredecessorRetired(first);
        assertNotEq(first.vault,second.vault);
        Treasury t = Treasury(payable(components.treasury));
        assertTrue(t.revenueSourceSealed(first.vault));
        assertTrue(t.revenueSourceSealed(second.vault));
        assertEq(t.sourceOf(second.rebate),second.vault);
        assertEq(Vault(payable(second.vault)).commissionRate(),1000);
        assertEq(uint8(Engine(second.engine).profile()),uint8(G.Profile.STABLE));
        assertEq(t.rescueSafe(),cfg.companySafe);
    }

    function testActualBasePublicInstallationMintFeesAndExitPreserveSafeRights()public{
        bytes memory descriptor=validator.dependencyDescriptor(poolConfig,G.Profile.EXPOSED);
        assertFalse(coordinator.externalDependenciesApproved(bytes32("UNISWAP_V3"),descriptor));
        F.Suite memory suite=_installedSuite();
        assertTrue(coordinator.externalDependenciesApproved(command.model.protocolId,descriptor));
        assertFalse(coordinator.externalDependenciesApproved(bytes32("OTHER_FAMILY"),descriptor));
        assertEq(Vault(payable(suite.vault)).owner(),cfg.companySafe);assertEq(Vault(payable(suite.vault)).commissionRate(),1000);
        assertEq(Treasury(payable(components.treasury)).owner(),cfg.companySafe);assertEq(Treasury(payable(components.treasury)).company(),cfg.companySafe);
        assertEq(Treasury(payable(components.treasury)).rescueSafe(),cfg.companySafe);assertEq(Treasury(payable(components.treasury)).installer(),address(0));
        assertFalse(Registry(components.registry).isCanonicalActive(suite.vault));assertTrue(coordinator.finalizedInstallation(poolConfig.instanceId));
        _invest(suite);
        assertTrue(Vault(payable(suite.vault)).initialPositionEstablished());coordinator.publishStarted(poolConfig.instanceId);
        assertTrue(Registry(components.registry).isCanonicalActive(suite.vault));
        assertEq(IERC20(USDC).balanceOf(components.treasury),0,"empty bounty budget must not block execution");
        // Real trading, not an injected accounting balance, must generate the
        // commission on the received venue before testing the complete exit.
        address trader=address(0x7ADE);deal(USDC,trader,5e6);
        vm.startPrank(trader);IERC20(USDC).approve(ROUTER,5e6);
        uint256 bought=ISwapRouter(ROUTER).exactInputSingle(ISwapRouter.ExactInputSingleParams(
            USDC,WETH,500,trader,block.timestamp,5e6,0,0));
        IERC20(WETH).approve(ROUTER,bought);
        ISwapRouter(ROUTER).exactInputSingle(ISwapRouter.ExactInputSingleParams(
            WETH,USDC,500,trader,block.timestamp,bought,0,0));vm.stopPrank();
        vm.prank(keeper);Vault(payable(suite.vault)).syncFeesForDeposits();
        assertGt(IERC20(WETH).balanceOf(components.treasury)+IERC20(USDC).balanceOf(components.treasury),0,
            "real Base LP fees fund the company Treasury");
        vm.warp(block.timestamp+4 hours+1);vm.roll(block.number+1);vm.prank(user);Vault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(RangeManager(suite.rangeManager).getOwnerPositions().length,0);assertGt(IERC20(USDC).balanceOf(user)+IERC20(WETH).balanceOf(user),0);
        vm.expectRevert();coordinator.initialize(components,certificates,homePolicy);
    }
    function testExpiredFeedPolicyStillRejectsDossierPreparation()public{
        validator.validateProposalConfiguration(abi.encode(poolConfig),G.Profile.EXPOSED);
        // At this pinned Base block the USDC daily feed is over one hour old.
        // Applying the received age before the first cache must not weaken it.
        poolConfig.maxAge1=3600;
        vm.expectRevert();validator.validateProposalConfiguration(abi.encode(poolConfig),G.Profile.EXPOSED);
    }

    function testProtectionMarketObservationRequiresInstalledConfigurationAndCurrentMarket() public {
        bytes memory raw = abi.encode(poolConfig);
        N.DependencyReview memory review = _review(command.model);
        bytes32 slot = G.protectionMarketSlot(keccak256(raw), command.model.profile);
        NativeV3StartupValidation observer = validator.marketRisk().startupValidation();
        vm.expectRevert(); validator.recordProtectionMarket(keccak256(raw), command.model.profile);
        vm.expectRevert(); observer.observeProtectionMarket(address(validator), raw, command.model.profile, review);
        _installedSuite();
        observer.observeProtectionMarket(address(validator), raw, command.model.profile, review);
        bytes32 observed = vm.load(address(validator), slot);
        assertEq(observed, bytes32(block.timestamp));
        vm.warp(block.timestamp + 1);
        RemoteInstallationBook book = coordinator.installationBook();
        bytes32 hold = review.keys[review.keys.length - 1];
        vm.prank(cfg.companySafe); book.setDependencySuspended(hold, true, keccak256("review"));
        vm.expectRevert(); observer.observeProtectionMarket(address(validator), raw, command.model.profile, review);
        vm.prank(cfg.companySafe); book.setDependencySuspended(hold, false, keccak256("cleared"));
        vm.mockCallRevert(poolConfig.feed0, abi.encodeWithSignature("latestRoundData()"), bytes("unavailable"));
        vm.expectRevert(); observer.observeProtectionMarket(address(validator), raw, command.model.profile, review);
        assertEq(vm.load(address(validator), slot), observed);
    }

    function testWrongDependencyDigestSourceCodeAndDirectBookCallsAreRejected()public{
        bytes32 digest=keccak256(abi.encode(cfg.sourceGateway,command.envelope));
        (FinalizedStateProofVerifier.State memory s,bytes[]memory p)=_state(N.installationKey(digest),keccak256(abi.encode(command)));
        s.codeHash=keccak256("fake journal");vm.expectRevert();coordinator.importInstallation(command,s,p,factoryCertificate,validatorCertificate,riskCertificate);
        s.codeHash=cfg.sourceCommandJournalCodeHash;command.dependencyDigest=keccak256("unreviewed feeds");
        (s,p)=_state(N.installationKey(digest),keccak256(abi.encode(command)));vm.expectRevert();coordinator.importInstallation(command,s,p,factoryCertificate,validatorCertificate,riskCertificate);
        assertFalse(coordinator.externalDependenciesApproved(bytes32("UNISWAP_V3"),validator.dependencyDescriptor(poolConfig,G.Profile.EXPOSED)));
        RemoteInstallationBook book=coordinator.installationBook();
        vm.expectRevert();book.activate(address(factory),poolConfig.instanceId,user,bytes32(0));
    }
    function testProtectedTemplatesRejectHostileRootDespiteValidArbitrumStorageProof()public{
        RemoteInstallationBook book=coordinator.installationBook();bytes32[3]memory expected=_protectedTemplates();
        assertTrue(book.templatesConfigured());
        for(uint256 i;i<3;++i)assertEq(book.protectedTemplates(i),expected[i]);
        vm.expectRevert(RemoteInstallationBook.Unauthorized.selector);book.configureTemplates(expected);
        vm.expectRevert(RemoteInstallationBook.Unauthorized.selector);vm.prank(address(coordinator));book.configureTemplates(expected);
        command.model.templateRoot=keccak256("foreign custody template attested by compromised transport");
        bytes32 digest=keccak256(abi.encode(cfg.sourceGateway,command.envelope));bytes32 value=keccak256(abi.encode(command));
        (FinalizedStateProofVerifier.State memory state,bytes[]memory proof)=_state(N.installationKey(digest),value);
        (uint256 actual,)=verifier.storageValue(state,keccak256(abi.encode(N.installationKey(digest),uint256(0))),proof);
        assertEq(bytes32(actual),value,"the independent source template guard is tested after a valid authenticated command witness");
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);
        coordinator.importInstallation(command,state,proof,factoryCertificate,validatorCertificate,riskCertificate);
        assertEq(book.commandHash(digest),bytes32(0));
        assertEq(book.protectedTemplates(0),expected[0]);
    }
    function testTreasuryGuardIsTheFixedThirdConstructorChild()public view{
        assertEq(address(coordinator.treasuryInstallationGuard()),_create(address(coordinator),3));
        assertEq(address(coordinator.treasuryInstallationGuard()).codehash, keccak256(type(RemoteTreasuryInstallationGuard).runtimeCode));
        assertEq(address(GovernanceAdmissionRegistry(components.admissionGuard).treasuryInstallationGuard()),address(coordinator.treasuryInstallationGuard()));
    }
    function testBootstrapRequiresTheCertifiedRuntimeAndCanRetryAfterRollback() public {
        assertTrue(vm.revertToState(beforeNetworkInitialization));
        address helper = cfg.installationValidation;
        bytes memory certifiedCode = helper.code;
        address originalOwner = Treasury(payable(components.treasury)).owner();
        bytes[2] memory unavailableOrChanged = [bytes(""), bytes(hex"00")];
        for (uint256 i; i < unavailableOrChanged.length; ++i) {
            vm.etch(helper, unavailableOrChanged[i]);
            vm.expectRevert(RemotePoolCoordinator.InvalidComponent.selector);
            coordinator.initialize(components, certificates, homePolicy);
            assertFalse(coordinator.installationSealed());
            assertEq(coordinator.networkComponents().treasury, address(0));
            assertEq(Treasury(payable(components.treasury)).owner(), originalOwner);
        }
        vm.etch(helper, certifiedCode);
        coordinator.initialize(components, certificates, homePolicy);
        assertTrue(coordinator.installationSealed());
        assertEq(Treasury(payable(components.treasury)).owner(), cfg.companySafe);
        vm.expectRevert(RemotePoolCoordinator.Unauthorized.selector);
        coordinator.initialize(components, certificates, homePolicy);
    }
    function testRemoteNetworkPinsExactNativeUsdOracleBeforeInitialization() public {
        assertTrue(vm.revertToState(beforeNetworkInitialization));
        N.Config memory candidate=cfg;
        RemoteNetworkValidation validation=coordinator.networkValidation();
        validation.assertNetwork(address(coordinator),candidate,components,certificates,homePolicy);
        candidate.settlementUsdFeed=components.nativeUsdFeed;
        vm.expectRevert(RemoteNetworkValidation.InvalidComponent.selector);
        validation.assertNetwork(address(coordinator),candidate,components,certificates,homePolicy);
        candidate.settlementUsdFeed=cfg.settlementUsdFeed;
        candidate.nativeOraclePolicyHash=keccak256(abi.encode(WETH,USDC_FEED,SEQUENCER,uint256(3600)));
        vm.expectRevert(RemoteNetworkValidation.InvalidComponent.selector);
        validation.assertNetwork(address(coordinator),candidate,components,certificates,homePolicy);
    }
    function testOnlyTheCommittedNetworkCanInitializeEvenWithCertifiedComponents() public {
        assertTrue(vm.revertToState(beforeNetworkInitialization));
        N.Components memory altered = components;
        altered.settlementUsdFeed = components.nativeUsdFeed;
        address initialTreasuryOwner = Treasury(payable(components.treasury)).owner();
        vm.expectRevert(RemotePoolCoordinator.InvalidComponent.selector);
        coordinator.initialize(altered, certificates, homePolicy);
        assertFalse(coordinator.installationSealed());
        assertEq(coordinator.networkComponents().treasury, address(0));
        assertEq(Treasury(payable(components.treasury)).owner(), initialTreasuryOwner);
        vm.prank(address(0xBEEF));
        coordinator.initialize(components, certificates, homePolicy);
        assertTrue(coordinator.installationSealed());
        assertEq(Treasury(payable(components.treasury)).owner(), cfg.companySafe);
    }
    function testSafeQuarantineAfterReserveGuardsContinuationAndFinish() public {
        _import();_start();
        bytes32 id=poolConfig.instanceId;
        for(uint256 i=1;i<6;++i){vm.prank(keeper);factory.advance(id,poolPrefixes[i],poolProofs[i]);}
        vm.prank(cfg.companySafe);coordinator.quarantineModel(poolConfig.modelId);
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);coordinator.assertCanContinue(id);
        vm.expectRevert();factory.finish(id);
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);
        coordinator.isPreparingTreasurySource(id,address(factory),address(0x123));
        assertEq(uint8(coordinator.authorization(id).state),uint8(G.InstanceState.Installing));
    }
    function testSourceModelProtectionRequiresARefreshedClearProofAfterReserve() public {
        _import();_start();
        N.DependencyReview memory review=_review(command.model);
        bytes32 id=poolConfig.instanceId;
        bytes32 key=review.keys[review.keys.length-1];
        (FinalizedStateProofVerifier.State memory state,bytes[][] memory proof)=_dependencyState(review,key);
        assertFalse(coordinator.installationBook().refreshDependencyProofs(id,review,state,proof));
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);coordinator.assertCanContinue(id);
        (state,proof)=_dependencyState(review,bytes32(0));
        assertTrue(coordinator.installationBook().refreshDependencyProofs(id,review,state,proof));
        coordinator.assertCanContinue(id);
    }
    function testSourceHoldExpiresAtTheCertifiedTimestamp() public {
        _import();_start();
        N.DependencyReview memory review=_review(command.model);
        bytes32 id=poolConfig.instanceId;
        bytes32 modelKey=review.keys[review.keys.length-1];
        uint32 until=uint32(block.timestamp+1 hours);
        bytes32 slot=keccak256(abi.encode(modelKey,review.suspensionSlot));
        bytes[] memory path=new bytes[](1);
        path[0]=bytes.concat(hex"e8a120",keccak256(abi.encode(slot)),hex"8584",bytes4(until));
        bytes[][] memory proofs=new bytes[][](review.keys.length);
        for(uint256 i;i<proofs.length;++i)proofs[i]=path;
        FinalizedStateProofVerifier.State memory s=_accountRoot(review.registry,review.registryCodeHash,keccak256(path[0]));
        assertFalse(coordinator.installationBook().refreshDependencyProofs(id,review,s,proofs));
        vm.warp(until);
        assertFalse(coordinator.installationBook().refreshDependencyProofs(id,review,s,proofs));
        s=_accountRoot(review.registry,review.registryCodeHash,keccak256(path[0]));
        assertTrue(coordinator.installationBook().refreshDependencyProofs(id,review,s,proofs));
        coordinator.assertCanContinue(id);
    }
    function testProtocolLabelAliasCannotBypassOrRechargeTheSafeQuarantine()public{
        _import();bytes32 original=poolConfig.modelId;
        vm.prank(cfg.companySafe);coordinator.quarantineModel(original);
        assertTrue(coordinator.isModelQuarantined(original));
        uint256 until=block.timestamp+10 days;
        _preparePool(bytes32("SUSHI_V3_COSMETIC_ALIAS"),true);_import();
        assertTrue(coordinator.isModelQuarantined(poolConfig.modelId));
        bytes32 key=keccak256(abi.encode(block.chainid,DEX,command.model.templateRoot,command.model.profile));
        assertEq(coordinator.quarantineUntil(key),until);
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);
        factory.start(poolConfig.instanceId,abi.encode(poolConfig),poolPrefixes[0],poolProofs[0]);
        vm.expectRevert(RemotePoolCoordinator.Unauthorized.selector);vm.prank(cfg.companySafe);coordinator.quarantineModel(poolConfig.modelId);
        vm.warp(until);assertFalse(coordinator.isModelQuarantined(original));assertFalse(coordinator.isModelQuarantined(poolConfig.modelId));
        coordinator.assertCanStart(poolConfig.instanceId);
        vm.expectRevert(RemotePoolCoordinator.Unauthorized.selector);vm.prank(cfg.companySafe);coordinator.quarantineModel(poolConfig.modelId);
    }
    function _olderArbitrumLock(uint64 age)internal{
        command.authorization.startedAt=uint64(block.timestamp)-age;
        command.authorization.eta=uint64(block.timestamp)-age;
        command.envelope.notBefore=command.authorization.eta;
        command.envelope.expiresAt=command.authorization.eta+57 days-1;
    }
    function _start()internal returns(address workspace){
        vm.prank(keeper);workspace=factory.start(poolConfig.instanceId,abi.encode(poolConfig),poolPrefixes[0],poolProofs[0]);
    }
    function testInstallationClockStartsOnceAtSourceReserveAfterFinalityDelay()public{
        // A reservation past the former global cutoff still gets exactly seven
        // days when that is the earlier of the two destination deadlines.
        _olderArbitrumLock(49 days);_import();
        assertEq(coordinator.sourceReservedAt(poolConfig.instanceId),0);
        uint64 reserved=uint64(block.timestamp);_start();
        assertEq(coordinator.sourceReservedAt(poolConfig.instanceId),reserved);
        assertEq(coordinator.suiteCreatedAt(poolConfig.instanceId),reserved);
        vm.warp(uint256(reserved)+7 days-1);
        G.InstanceAuthorization memory a=coordinator.assertCanContinue(poolConfig.instanceId);
        assertEq(uint8(a.state),uint8(G.InstanceState.Installing));
        assertEq(a.startedAt,command.authorization.startedAt,"authenticated Arbitrum identity must remain unchanged");
        vm.warp(uint256(reserved)+7 days);vm.expectRevert(RemoteInstallationBook.Expired.selector);coordinator.assertCanContinue(poolConfig.instanceId);
        assertEq(coordinator.sourceReservedAt(poolConfig.instanceId),reserved,"expired calls cannot recharge the clock");
    }
    function testInstallationEnvelopeRequiresExactGlobalWindow()public{
        uint64 deadline=command.authorization.eta+57 days;
        // Validate the wire commitment independently of the current time.
        for(uint8 i;i<2;++i){
            command.envelope.expiresAt=i==0?deadline-2:deadline;
            bytes32 digest=keccak256(abi.encode(cfg.sourceGateway,command.envelope));
            (FinalizedStateProofVerifier.State memory s,bytes[]memory p)=_state(N.installationKey(digest),keccak256(abi.encode(command)));
            vm.expectRevert(RemoteInstallationValidation.InvalidCommand.selector);
            coordinator.importInstallation(command,s,p,factoryCertificate,validatorCertificate,riskCertificate);
        }
        command.envelope.expiresAt=deadline-1;
        _importCommand();
    }
    function testGlobalExpiryCannotBeExtendedByLateSourceReserve()public{
        _olderArbitrumLock(56 days);_import();_start();
        uint256 deadline=uint256(command.authorization.eta)+57 days;
        assertEq(command.envelope.expiresAt,deadline-1);
        vm.warp(deadline-1);coordinator.assertCanContinue(poolConfig.instanceId);
        vm.warp(deadline);vm.expectRevert(RemoteInstallationBook.Expired.selector);coordinator.assertCanContinue(poolConfig.instanceId);
    }
    function testGlobalExpiryCannotStartOrImportAtCutoff()public{
        _olderArbitrumLock(56 days);
        uint256 cutoff=uint256(command.authorization.eta)+57 days;
        uint256 snap=vm.snapshotState();
        _import();vm.warp(cutoff-1);coordinator.assertCanStart(poolConfig.instanceId);
        vm.warp(cutoff);vm.expectRevert(RemoteInstallationBook.Expired.selector);coordinator.assertCanStart(poolConfig.instanceId);
        assertTrue(vm.revertToState(snap));
        vm.warp(cutoff);
        bytes32 digest=keccak256(abi.encode(cfg.sourceGateway,command.envelope));
        (FinalizedStateProofVerifier.State memory s,bytes[]memory p)=_state(N.installationKey(digest),keccak256(abi.encode(command)));
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);
        coordinator.importInstallation(command,s,p,factoryCertificate,validatorCertificate,riskCertificate);
    }
    function testSafeOwnsBountySettingsAndNoPublicBootstrapPrivilegeRemains()public{
        F.Suite memory suite=_installedSuite();
        Treasury t=Treasury(payable(components.treasury));
        assertTrue(t.configurationSealed());assertEq(t.owner(),cfg.companySafe);
        (uint256 amount,uint256 cap)=t.sourceBounty(suite.vault,0);assertEq(amount,2e6);assertEq(cap,6e6);
        vm.expectRevert();t.setSourceBounty(suite.vault,0,1e6,10e6);
        vm.expectRevert();vm.prank(address(coordinator));t.setSourceBounty(suite.vault,0,1e6,10e6);
        vm.prank(cfg.companySafe);t.setSourceBounty(suite.vault,0,1e6,10e6);
        (amount,cap)=t.sourceBounty(suite.vault,0);assertEq(amount,1e6);assertEq(cap,10e6);
        vm.expectRevert();vm.prank(cfg.companySafe);t.setSourceBounty(suite.vault,0,6e6,10e6);
        vm.expectRevert();vm.prank(cfg.companySafe);t.setSourceBounty(suite.vault,0,1e6,51e6);
        vm.expectRevert();coordinator.deployTreasury(prefixes[_index("TREASURY")],"",0,new bytes32[](0));
        vm.expectRevert();roots.configureAdmissions(address(this));
        vm.expectRevert();roots.installPolicy(homePolicy);
    }
    function _startFiveInvestablePeers() internal {
        _seedFivePeers(1e8,1_100_000);
        Registry registry = Registry(components.registry);
        address target = registry.vaultAt(0);
        assertEq(registry.vaultCount(), 6);
        PauseController peerPause=PauseController(Vault(payable(registry.vaultAt(5))).pauseController());
        vm.prank(cfg.companySafe);peerPause.pauseInflows();
        vm.expectRevert(Registry.ActivePoolFloor.selector);
        registry.requireDepositFloor(target);
        vm.prank(cfg.companySafe);peerPause.unpauseInflows();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.roll(vm.getBlockNumber() + 1);
        _refreshFloorPeers(registry, keeper);
        registry.requireDepositFloor(target);
    }

    function testProvedRemoteCapacityBindsChainPoolOrderAndTier() public {
        poolConfig.maxDepositUsdE8 = 150_000_000;
        _prepareCommand(command.model);
        F.Suite memory suite = _installedSuite();
        _investAmount(suite, 1_100_000);
        bytes32 pool = keccak256(abi.encode(block.chainid, suite.vault, poolConfig.instanceId));
        uint64 eta = uint64(block.timestamp);
        uint64 order = 37;
        bytes32 key = keccak256(abi.encode("POOL_CAPACITY_V1",block.chainid,pool,order));
        (FinalizedStateProofVerifier.State memory state,bytes[] memory proof) =
            _state(key,keccak256(abi.encode(uint8(1),eta)));
        coordinator.publishCapacityState(pool);
        bytes32 observation = G.capacityReceiptId(block.chainid,pool,0,0,0);
        assertEq(coordinator.commitments(N.receiptKey(observation,6)), keccak256(abi.encode(G.CapacityState(1,0,0x5b))));
        vm.expectRevert(); coordinator.applyCapacity(pool,order,0,eta,state,proof);
        vm.expectRevert(Registry.ActivePoolFloor.selector);
        coordinator.applyCapacity(pool, order, 1, eta, state, proof);
        assertEq(Registry(components.registry).nextCapacityChangeAt(suite.vault), 0);
        _startFiveInvestablePeers();
        coordinator.publishCapacityState(pool);
        assertEq(coordinator.commitments(N.receiptKey(observation,6)), keccak256(abi.encode(G.CapacityState(2,0,0x43))));
        coordinator.applyCapacity(pool,order,1,eta,state,proof);
        assertEq(ISourcePoolCapacity(suite.pause).maxPoolTvlUsd(), ISourcePoolCapacity(suite.pause).capacityTierUsd(1));
        bytes32 receipt = G.capacityReceiptId(block.chainid,pool,order,1,eta);
        assertEq(coordinator.commitments(N.receiptKey(receipt,6)), keccak256(abi.encode(G.CapacityState(3,order,0x45))));
        (state,proof) = _state(keccak256(abi.encode("POOL_CAPACITY_V1",block.chainid,pool,order+1)),keccak256(abi.encode(uint8(1),eta)));
        vm.expectRevert(); coordinator.applyCapacity(pool,order+1,1,eta,state,proof);
        assertEq(coordinator.commitments(N.receiptKey(G.capacityReceiptId(block.chainid,pool,order+1,1,eta),6)),bytes32(0));
        (state,proof) = _state(key,keccak256(abi.encode(uint8(1),eta)));
        vm.expectRevert(); coordinator.applyCapacity(pool,order,1,eta,state,proof);
        vm.warp(uint256(eta) + 30 days);
        vm.expectRevert(); coordinator.applyCapacity(pool,order,1,eta,state,proof);
    }

    function testRemoteCapacityCooldownUsesActualDestinationExecutionAndLeavesSafeProtectionImmediate() public {
        poolConfig.maxDepositUsdE8 = 150_000_000;
        _prepareCommand(command.model);
        F.Suite memory suite = _installedSuite();
        _investAmount(suite, 1_100_000);
        bytes32 pool = keccak256(abi.encode(block.chainid,suite.vault,poolConfig.instanceId));
        uint64 eta = uint64(vm.getBlockTimestamp());
        _startFiveInvestablePeers();
        vm.warp(uint256(eta) + 1 days);
        Registry registry = Registry(components.registry);
        _refreshFloorPeers(registry, keeper);
        (FinalizedStateProofVerifier.State memory state,bytes[] memory proof) =
            _state(N.capacityKey(block.chainid,pool,7),keccak256(abi.encode(uint8(0),eta)));
        coordinator.applyCapacity(pool,7,0,eta,state,proof);
        uint64 next = Registry(components.registry).nextCapacityChangeAt(suite.vault);
        assertEq(next, uint256(eta)+31 days);
        PauseController pause = PauseController(suite.pause);
        vm.startPrank(cfg.companySafe);
        pause.setMaxPoolTvlUsd(500_000);
        assertEq(pause.maxPoolTvlUsd(),500_000);
        pause.pauseInflows();
        pause.setMaxPoolTvlUsd(2_000_000);
        vm.stopPrank();
        assertTrue(pause.inflowsPaused());
        assertFalse(pause.withdrawalsPaused());
        assertEq(Registry(components.registry).nextCapacityChangeAt(suite.vault),next);
        vm.warp(next - 1);
        uint64 secondEta = next - 1 days;
        (state,proof) = _state(N.capacityKey(block.chainid,pool,8),keccak256(abi.encode(uint8(1),secondEta)));
        vm.expectRevert(abi.encodeWithSelector(Registry.CapacityCooldown.selector,next));
        coordinator.applyCapacity(pool,8,1,secondEta,state,proof);
        assertEq(coordinator.commitments(N.receiptKey(G.capacityReceiptId(block.chainid,pool,8,1,secondEta),6)),bytes32(0));
        vm.warp(next);
        (FinalizedStateProofVerifier.State memory redundant,bytes[] memory redundantProof) =
            _state(N.capacityKey(block.chainid,pool,9),keccak256(abi.encode(uint8(0),secondEta)));
        vm.expectRevert(bytes("unchanged capacity"));
        coordinator.applyCapacity(pool,9,0,secondEta,redundant,redundantProof);
        assertEq(Registry(components.registry).nextCapacityChangeAt(suite.vault),next);
        coordinator.applyCapacity(pool,8,1,secondEta,state,proof);
        assertEq(pause.maxPoolTvlUsd(),2_000_000);
        assertTrue(pause.inflowsPaused());
    }

    function testProvedRetirementRechecksCurrentFaultPreservesExitAndRejectsReplay()public{
        // Six small real positions fit the measured exit depth of the same market at this block.
        poolConfig.maxDepositUsdE8=150_000_000;
        _prepareCommand(command.model);
        F.Suite memory suite=_installedSuite();_investAmount(suite,1_100_000);
        ObjectivePoolSafety safety=ObjectivePoolSafety(components.safety);address attacker=address(0xBAD);
        // Test fault injection only: a bug has made the received manager grant
        // an unexpected allowance. The actual native safety predicate decides.
        vm.prank(suite.rangeManager);IERC20(WETH).approve(attacker,1);
        assertEq(safety.observe(suite.vault,ObjectivePoolSafety.Kind.UnexpectedAllowance,suite.rangeManager,attacker),bytes32(0),"dust is not a demonstrated drain risk");
        vm.prank(suite.rangeManager);IERC20(WETH).approve(attacker,type(uint256).max);
        bytes32 evidence=safety.observe(suite.vault,ObjectivePoolSafety.Kind.UnexpectedAllowance,suite.rangeManager,attacker);
        assertTrue(evidence!=0);N.Retirement memory r=_retirement(suite,evidence);
        bytes32 digest=keccak256(abi.encode(cfg.sourceGateway,r.envelope));
        (FinalizedStateProofVerifier.State memory state,bytes[]memory proof)=_state(N.retirementKey(digest),keccak256(abi.encode(r)));
        vm.expectRevert();Registry(components.registry).applyAuthenticatedRemoteRetirement(suite.vault,r.envelope.decisionId);
        vm.prank(suite.rangeManager);IERC20(WETH).approve(attacker,0);
        vm.expectRevert();coordinator.applyRetirement(r,state,proof);
        vm.prank(suite.rangeManager);IERC20(WETH).approve(attacker,type(uint256).max);
        vm.expectRevert(Registry.ActivePoolFloor.selector); coordinator.applyRetirement(r,state,proof);
        _startFiveInvestablePeers();
        assertEq(Registry(components.registry).activePoolsOnChain(block.chainid),6);
        _checkRetirementAgainstSafePauses(r,state,proof,digest);
        coordinator.applyRetirement(r,state,proof);
        assertTrue(coordinator.consumedRetirements(digest));assertEq(Registry(components.registry).activeVaultCount(),5);
        vm.expectRevert();coordinator.applyRetirement(r,state,proof);
        _investFiveQuotedMinimums(Registry(components.registry), address(0), keeper);
        vm.expectRevert();vm.prank(user);Vault(payable(suite.vault)).deposit(0,1e6);
        vm.warp(block.timestamp+4 hours+1);vm.roll(block.number+1);
        vm.prank(user);Vault(payable(suite.vault)).withdrawPercentage(100);
        Registry(components.registry).governanceFinalizeRetired(suite.vault);coordinator.publishRetired(digest);
        assertTrue(coordinator.commitments(N.receiptKey(digest,4))!=0);
        PauseController control = PauseController(suite.pause);
        vm.prank(cfg.companySafe); control.closeForSafety(1, evidence);
        assertEq(control.lifecycle(), 2);
        assertTrue(control.inflowsPaused());
        Treasury remoteTreasury = Treasury(payable(components.treasury));
        uint256 reserve = remoteTreasury.sourceBountyReserve(suite.vault);
        uint256 keeperBalance = IERC20(USDC).balanceOf(keeper);
        vm.prank(suite.engine); remoteTreasury.payStrategyCheckpointBounty(keeper, type(uint64).max);
        assertEq(remoteTreasury.sourceBountyReserve(suite.vault), reserve);
        assertEq(IERC20(USDC).balanceOf(keeper), keeperBalance);
        assertEq(RangeManager(suite.rangeManager).getOwnerPositions().length,0);
        assertEq(Treasury(payable(components.treasury)).owner(),cfg.companySafe);
    }
    function _checkRetirementAgainstSafePauses(N.Retirement memory retirement,
        FinalizedStateProofVerifier.State memory state, bytes[] memory proof, bytes32 digest) private {
        Registry registry = Registry(components.registry);
        address otherVault = registry.vaultAt(registry.vaultCount() - 1);
        PauseController control = PauseController(Vault(payable(otherVault)).pauseController());
        vm.prank(cfg.companySafe);
        control.pauseInflows();
        vm.expectRevert(Registry.ActivePoolFloor.selector);
        coordinator.applyRetirement(retirement,state,proof);
        assertFalse(coordinator.consumedRetirements(digest));
        assertFalse(control.withdrawalsPaused());
        vm.prank(cfg.companySafe);
        control.unpauseInflows();
        vm.prank(cfg.companySafe);
        control.pauseInflowsFor(1 hours);
        vm.expectRevert(Registry.ActivePoolFloor.selector);
        coordinator.applyRetirement(retirement,state,proof);
        assertFalse(coordinator.consumedRetirements(digest));
        vm.prank(cfg.companySafe);
        control.unpauseInflows();
    }
    function testReceiverRecoveryRequiresLocalSafeAndAuthenticatedExactArbitrumState()public{
        F.Suite memory suite=_installedSuite();bytes32 pool=keccak256(abi.encode(block.chainid,suite.vault,poolConfig.instanceId));
        bytes32 stateHash=keccak256("exact current Arbitrum gateway recovery state");address receiver=address(0x12345);
        bytes32 pending=keccak256("unexecuted old retirement");
        bytes32 key=keccak256(abi.encode("RECOVERY_COMMAND_V1",uint8(0),pool,stateHash,receiver));
        (FinalizedStateProofVerifier.State memory state,bytes[]memory proof)=_state(key,keccak256(abi.encode(uint8(0),pool,stateHash,receiver,pending)));
        vm.expectRevert();coordinator.authorizeReceiverRecovery(0,pool,stateHash,receiver,pending,state,proof);
        vm.expectRevert();vm.prank(cfg.companySafe);coordinator.authorizeReceiverRecovery(0,pool,bytes32(uint256(1)),receiver,pending,state,proof);
        vm.prank(cfg.companySafe);coordinator.authorizeReceiverRecovery(0,pool,stateHash,receiver,pending,state,proof);
        assertEq(coordinator.commitments(keccak256(abi.encode("POOL_RECOVERY_V1",pool,stateHash,receiver))),stateHash);
        assertTrue(coordinator.consumedRetirements(pending));assertTrue(coordinator.commitments(N.receiptKey(pending,5))!=0);
        assertEq(Vault(payable(suite.vault)).owner(),cfg.companySafe);assertEq(Treasury(payable(components.treasury)).rescueSafe(),cfg.companySafe);
    }
    function testExportOfficialSafeProxyRuntime()public{
        emit log_named_bytes("SAFE_PROXY_RUNTIME",cfg.companySafe.code);
        assertTrue(cfg.companySafe.code.length!=0);
    }
    function testSharedContractsFitEvmSizeLimits()public view{
        // The complete initcode includes the constructor arguments.
        assertLe(type(RemotePoolCoordinator).creationCode.length+abi.encode(cfg).length, 49_152);
        assertLe(address(coordinator).code.length,24_576);assertLe(address(coordinator.installationBook()).code.length,24_576);
        assertLe(address(coordinator.networkValidation()).code.length,24_576);assertLe(address(coordinator.installationValidation()).code.length,24_576);
    }
    function testOnlyCompanySafeApprovesAdditionalExactCodeFamiliesWithoutGovernorReplacement() public {
        G.ModelPublication memory p=command.model;
        bytes32 key=keccak256(abi.encode(p));
        vm.prank(keeper);vm.expectRevert();coordinator.approveCompanyModel(p);
        assertFalse(coordinator.installationBook().companyApprovedModels(key));
        bytes32 runtimeHash = p.factoryCodeHash;
        p.factoryCodeHash = keccak256("different factory runtime");
        vm.prank(cfg.companySafe);vm.expectRevert();coordinator.approveCompanyModel(p);
        p.factoryCodeHash = runtimeHash;
        runtimeHash = p.validatorCodeHash;
        p.validatorCodeHash = keccak256("different validator runtime");
        vm.prank(cfg.companySafe);vm.expectRevert();coordinator.approveCompanyModel(p);
        p.validatorCodeHash = runtimeHash;
        vm.prank(cfg.companySafe);coordinator.approveCompanyModel(p);
        assertTrue(coordinator.installationBook().companyApprovedModels(key));
        G.ModelPublication memory changed=p;changed.templateRoot=keccak256("unapproved template");
        assertFalse(coordinator.installationBook().companyApprovedModels(keccak256(abi.encode(changed))));
        // The approved family no longer depends on the first network's code
        // constructor root. Runtime, bindings, fees, proofs and Registry still do.
        delete factoryCertificate;delete validatorCertificate;delete riskCertificate;
        F.Suite memory suite=_installedSuite();
        assertTrue(Registry(components.registry).isRegistered(suite.vault));
        assertEq(Vault(payable(suite.vault)).commissionRate(),1000);
        assertEq(Treasury(payable(components.treasury)).company(),cfg.companySafe);
    }
}

interface ISourcePoolCapacity {
    function maxPoolTvlUsd() external view returns(uint64);
    function capacityTierUsd(uint8 tier) external view returns(uint64);
}

/// Destination-side integration. The source command proof is built by the fixture;
/// Base Safe, Treasury, factory, market and LP collection use their normal entry points.
contract RemoteMemberRevenueBaseForkTest is RemotePoolCoordinatorBaseFixture {
    address private constant AUTHOR = address(0xA0790);
    function _poolConfiguration() internal view override returns(bytes memory) {
        if (poolConfig.botOperator != address(0)) return abi.encode(poolConfig);
        return bytes.concat(abi.encode(poolConfig),abi.encode(AUTHOR,keeper,uint256(0.1 ether),keccak256("LIQUIDHUB_POOL_AUTHOR_V1")));
    }

    function _trade() private {
        address trader = address(0xBAC7);
        deal(USDC,trader,5e6);
        vm.startPrank(trader);
        IERC20(USDC).approve(ROUTER,5e6);
        uint256 bought = ISwapRouter(ROUTER).exactInputSingle(ISwapRouter.ExactInputSingleParams(
            USDC,WETH,500,trader,block.timestamp,5e6,0,0));
        IERC20(WETH).approve(ROUTER,bought);
        ISwapRouter(ROUTER).exactInputSingle(ISwapRouter.ExactInputSingleParams(
            WETH,USDC,500,trader,block.timestamp,bought,0,0));
        vm.stopPrank();
    }

    function testRemoteMemberActivationExpirySettlementAndResume() external {
        poolConfig.botOperator = address(0);
        _prepareCommand(command.model);
        vm.deal(keeper,1 ether);
        vm.prank(keeper); factory.attestKeeper(command.configuration, "tested RPC capabilities", 2);
        F.Suite memory suite = _installedSuite();
        GovernanceFeeRebate escrow = GovernanceFeeRebate(suite.rebate);
        assertEq(escrow.poolAuthor(),AUTHOR);
        assertEq(escrow.authorKeeper(),keeper);
        _invest(suite);
        _trade(); Vault(payable(suite.vault)).syncFeesForDeposits();
        uint256 earned = escrow.authorCredit0();
        assertGt(earned,0);
        uint256 expiry = uint256(escrow.lastKeeperProof())+72 hours;
        vm.warp(expiry-1); assertTrue(escrow.authorCovered());
        vm.warp(expiry); assertFalse(escrow.authorCovered());
        _trade();
        uint256 beforeTreasury = IERC20(WETH).balanceOf(components.treasury);
        vm.prank(keeper); escrow.confirmKeeper();
        assertEq(escrow.authorCredit0(),earned);
        assertGt(IERC20(WETH).balanceOf(components.treasury),beforeTreasury);
        assertTrue(escrow.authorCovered());
        _trade(); Vault(payable(suite.vault)).syncFeesForDeposits();
        assertGt(escrow.authorCredit0(),earned);
        uint256 claim = escrow.authorCredit0(); uint256 beforeAuthor = IERC20(WETH).balanceOf(AUTHOR);
        escrow.claimAuthor(WETH);
        assertEq(IERC20(WETH).balanceOf(AUTHOR)-beforeAuthor,claim);
    }
}

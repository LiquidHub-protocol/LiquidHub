// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {NativeFactoryFixture, StandardVault, UniswapV3SuiteValidator, ApprovedPoolFactory, F}
    from "./NativeFactoryFixture.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {PoolExternalAddressReview} from "liquidhub-governance/PoolExternalAddressReview.sol";
import {GovernanceAdmissionRegistry} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {CanonicalSuiteDeployer, ICanonicalAdmissionRegistry} from "../src/CanonicalSuiteDeployer.sol";
import {GovernanceExtensionRegistry}from "liquidhub-governance/GovernanceExtensionRegistry.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {NativeMemberInstallationFixture} from "./NativeFeeRebate.t.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {StandardRangeManager} from "./NativeFactoryFixture.sol";
import {ReceivedCodeIdentity} from "liquidhub-governance/ReceivedCodeIdentity.sol";
import {ISecondDexIdentity, SUSHI_WETH_FORK_TRANCHE} from "./NativeSecondDex.t.sol";
import {ISwapRouter} from "v3-periphery/contracts/interfaces/ISwapRouter.sol";
import {GovernanceExecutionLib} from "liquidhub-governance/GovernanceExecutionLib.sol";

contract CandidateRiskImposter {
    address public immutable registry;
    constructor(address r){registry=r;}
    function capacity(address,address,address,uint8,uint8,uint256,uint256) external pure returns(uint256,uint256,uint256){
        return(type(uint128).max,type(uint128).max,0);
    }
}

/// @dev Actual native constructors and ballots on an Arbitrum fork. Only the
/// pre-existing qualification capital is synthetic (NativeFactoryFixture).
/// Time travel refreshes the two oracle timestamps at their frozen real prices.
contract GovernedCatalogueNativeForkTest is NativeMemberInstallationFixture {
    GovernanceAdmissionRegistry private admissions;
    G.InstanceRequest private reviewedInstance;
    uint256 private authorSequence;
    function setUp() public { _setUpNative(G.Profile.EXPOSED); }

    function _protocol() internal pure virtual returns(bytes32){return bytes32("UNISWAP_V3");}
    function _venues() internal view virtual returns(bytes32[] memory venues){
        venues=new bytes32[](1);venues[0]=keccak256(abi.encode(block.chainid,G.Profile.EXPOSED,
            UNI_FACTORY,NPM,ROUTER,address(0),address(0),validator.approvedVenuesHash()));
    }
    function _configureVenueIdentity(GovernanceExtensionRegistry) internal virtual {}
    function _publishAdditionalVenue(GovernanceExtensionRegistry) internal virtual {}
    function _governedFees() internal virtual {_generateRealFees();}

    function _freshOracles() private {
        for(uint256 i;i<2;++i){
            address feed=i==0?ETH_FEED:USDC_FEED;
            (bool ok,bytes memory raw)=feed.staticcall(abi.encodeWithSignature("latestRoundData()"));
            require(ok);
            (uint80 round,int256 price,,,)=abi.decode(raw,(uint80,int256,uint256,uint256,uint80));
            vm.mockCall(feed,abi.encodeWithSignature("latestRoundData()"),
                abi.encode(round,price,block.timestamp,block.timestamp,round));
        }
    }

    function _elapsed(uint256 seconds_) private {
        vm.warp(vm.getBlockTimestamp()+seconds_);vm.roll(vm.getBlockNumber()+1);_freshOracles();
    }

    function _decision(G.Action action,bytes memory data,bool review) private {
        if(review){bytes32 candidate=admissions.publish(action,data);_elapsed(7 days);data=abi.encode(candidate);}
        address author=action == G.Action.AuthorizeInstance ? installationAuthor : address(uint160(0x60000+2+authorSequence++));
        uint256 id;
        if(G.poolPrerequisite(action)){
            G.InstanceRequest memory r=_publishPoolDossier(G.Profile.EXPOSED);
            reviewedInstance = r;
            vm.prank(author);id=gov.proposeFactoryPrerequisite(action,data,keccak256(data),r);
        }else{vm.prank(author);id=gov.propose(action,data,keccak256(data));}
        if(action==G.Action.AuthorizeInstance){
            // Public pool drafts require no second sponsor, remain editable by
            // withdrawal/republication, and cannot jump the discussion clock.
            assertEq(gov.proposal(id).supportCount,1);
            assertEq(gov.openNextTechnical(),0);assertEq(gov.proposal(id).start,0);
            for(uint256 revision;revision<2;++revision){
                _elapsed(12 hours);vm.prank(author);gov.withdrawProposal(id);
                assertEq(uint256(gov.proposal(id).result),6);
                vm.prank(author);id=gov.propose(action,data,keccak256(abi.encode(data,revision)));
            }
            _elapsed(48 hours);
        }
        else if(G.poolPrerequisite(action)){_elapsed(48 hours);}
        else{vm.prank(alice);gov.support(id);}
        members.observe(alice);members.observe(bob);
        for(uint256 i=2;i<99;++i)members.observe(address(uint160(0x60000+i)));
        if (action == G.Action.AuthorizeInstance) _attestPoolKeeper();
        gov.openNextTechnical();
        for(uint256 i;i<4&&gov.proposal(id).start==0;++i)gov.processElectorate(id,32);
        assertTrue(gov.proposal(id).start!=0);
        uint256 recused = gov.proposal(id).recusedSeat;
        for(uint256 i=2;i<99;++i) _castFixtureVote(id, address(uint160(0x60000+i)), recused);
        vm.prank(alice);gov.castVote(id,1);vm.prank(bob);gov.castVote(id,1);
        _elapsed(7 days);gov.finalize(id);_elapsed(48 hours);
        vm.prank(keeper);gov.execute(id);
    }

    function testCompanyApprovedCodeThenGovernancePoolWithPublicInstallationAndFees() public {
        _expireBootstrapReservation();
        _freshOracles();
        admissions=catalogue.admissionRegistry();
        CanonicalSuiteDeployer deployer=new CanonicalSuiteDeployer(ICanonicalAdmissionRegistry(address(admissions)),
            keccak256(type(ApprovedPoolFactory).creationCode),keccak256(type(UniswapV3SuiteValidator).creationCode),address(registry));
        marketRisk=deployer.marketRisk();
        bytes32[] memory roots=new bytes32[](1);roots[0]=templateRoot;
        admissions.configure(roots,new bytes32[](0),address(deployer),_venues(),validator.usdFeedsRoot(),keccak256("received STABLE pairs"));
        GovernanceExtensionRegistry extensions=admissions.extensions();
        _configureVenueIdentity(extensions);
        admissions.registerChainSafe(block.chainid,founder,address(treasury),bytes32("arbitrum canonical"),address(0));
        admissions.seal();
        _publishAdditionalVenue(extensions);
        F.ChainBindings memory b=validator.chainBindings();
        bytes memory arguments=abi.encode(b,validator.usdFeedsRoot(),validator.stablePairsRoot(),
            SEQUENCER,marketRisk,validator.approvedAaveProvider(),validator.approvedAavePool(),new bytes32[](0));
        vm.prank(keeper);
        validator=UniswapV3SuiteValidator(deployer.deployForProtocol(type(UniswapV3SuiteValidator).creationCode,arguments,bytes32("validator"),true,_protocol()));
        vm.prank(keeper);
        factory=ApprovedPoolFactory(deployer.deployForProtocol(type(ApprovedPoolFactory).creationCode,
            abi.encode(address(gov),founder,IPoolCatalogue(address(catalogue))),bytes32("factory"),false,_protocol()));
        vm.prank(keeper);vm.expectRevert();catalogue.publishFactory(address(factory));
        vm.prank(founder);catalogue.publishFactory(address(factory));
        config.instanceId=keccak256("governed new instance");config.modelId=keccak256("governed new model");
        _selectInstallationAuthor(address(0x60050));
        G.ModelPublication memory p=G.ModelPublication(config.modelId,block.chainid,_protocol(),
            address(factory),address(factory).codehash,address(validator),address(validator).codehash,
            templateRoot,validator.economicHash(config),validator.configurationDomain(),0,0,G.Profile.EXPOSED);
        p.technicalFingerprint=catalogue.publicationFingerprint(p);
        vm.prank(keeper);vm.expectRevert();catalogue.publishModel(p);
        vm.prank(keeper);vm.expectRevert();gov.propose(G.Action.AdmitModel,abi.encode(p,bytes32(0)),bytes32("unauthorized DEX"));
        vm.prank(founder);catalogue.publishModel(p);
        bytes memory descriptor=validator.dependencyDescriptor(config,G.Profile.EXPOSED);
        _decision(G.Action.AdmitAssetConfiguration,abi.encode(GovernanceAdmissionRegistry.AssetConfiguration(
            block.chainid,descriptor,config.operationalEvidenceDigest)),true);

        G.ModelPublication memory unproven=abi.decode(abi.encode(p),(G.ModelPublication));
        unproven.modelId=keccak256("unproven model economics");
        unproven.economicHash=keccak256("unreachable economics");
        unproven.technicalFingerprint=catalogue.publicationFingerprint(unproven);
        catalogue.publishModel(unproven);
        vm.prank(alice);vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        gov.propose(G.Action.RetireModel,abi.encode(p.modelId,unproven.modelId),bytes32("unproven replacement"));
        G.ModelPublication memory corelessClone=abi.decode(abi.encode(p),(G.ModelPublication));
        corelessClone.modelId=keccak256("unproven coreless clone");
        catalogue.publishModel(corelessClone);
        vm.prank(alice);vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        gov.propose(G.Action.RetireModel,abi.encode(p.modelId,corelessClone.modelId),bytes32("coreless replacement"));
        vm.prank(alice);vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        gov.propose(G.Action.RetireModel,abi.encode(p.modelId,bytes32(0)),bytes32("implicit coreless replacement"));
        assertEq(journal.sourceCount(),1); // A model ballot has not installed a pool.
        bytes memory raw=_encodedConfig();catalogue.publishConfiguration(raw);
        _attestPoolKeeper();
        PoolExternalAddressReview addressReview = catalogue.externalAddressReview();
        vm.prank(founder);addressReview.approveExternalAddresses(config.instanceId,config.modelId,keccak256(raw));
        address workspace=factory.predictedInstaller(config.instanceId,validator,templateRoot,G.Profile.EXPOSED,raw);
        F.Suite memory predicted=F.Suite(_createAddress(workspace,1),_createAddress(workspace,2),
            _createAddress(workspace,3),address(0),_createAddress(workspace,4),_createAddress(workspace,5),_createAddress(workspace,6));
        // The authorization must carry exactly the dossier committed by the prerequisite,
        // including the member keeper's RPC report. Verify the prediction independently.
        G.InstanceRequest memory request = reviewedInstance;
        assertEq(request.configurationHash, keccak256(raw));
        assertEq(request.economicHash, p.economicHash);
        assertEq(request.installationHash, keccak256(abi.encode(block.chainid,address(factory),config.instanceId,keccak256(raw),predicted)));
        assertEq(request.rpcReportDigest, keccak256("tested RPC capabilities"));
        _decision(G.Action.AuthorizeInstance,abi.encode(request),false);
        _deploySuite();
        assertTrue(gov.installationFinalized(suite.vault));
        assertTrue(registry.isRegistered(suite.vault), "factory finalization registers the Vault without a second vote");
        assertTrue(registry.isDepositorVotingPool(suite.vault,suite.engine,suite.hedge,config.modelId));
        vm.prank(keeper);vm.expectRevert();gov.finalizeApprovedInstallation(config.instanceId,suite.vault,suite.engine,suite.hedge,_protocol(),1);
        (bool read,)=suite.engine.staticcall(abi.encodeWithSignature("executionProgram()"));
        assertFalse(read, "no optional strategy program is deployed");
        assertEq(StandardVault(payable(suite.vault)).commissionRate(),1000);
        assertEq(StandardVault(payable(suite.vault)).owner(),founder);
        assertEq(treasury.installer(),address(0));assertEq(treasury.rescueSafe(),founder);
        assertTrue(treasury.revenueSourceSealed(suite.vault));
        assertFalse(catalogue.governedFactories(address(factory)));

        assertEq(journal.sourceCount(),2);
        assertLe(address(validator).code.length,24_576);
        assertLe(address(deployer).code.length,24_576);
        assertLe(address(marketRisk).code.length,24_576);
        assertLe(address(treasury).code.length,24_576);
        catalogue.setModelQuarantine(config.modelId,true,1,bytes32("published emergency evidence"));
        assertTrue(catalogue.isQuarantined(config.modelId));
        catalogue.setModelQuarantine(config.modelId,false,1,bytes32("company lifts quarantine"));
        assertFalse(catalogue.isQuarantined(config.modelId));
        // Complete the same adopted instance through actual custody and fee
        // flows. A successful catalogue vote alone is not a lifecycle receipt.
        _invest(alice);
        _assertNativeHooks();
        uint256 before0=IERC20(WETH).balanceOf(address(treasury));
        uint256 before1=IERC20(USDC).balanceOf(address(treasury));
        _governedFees();
        assertGt(IERC20(WETH).balanceOf(address(treasury))-before0
            +IERC20(USDC).balanceOf(address(treasury))-before1,0,"real LP fees pay the protected Treasury");
        _elapsed(4 hours+1);
        vm.prank(alice);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length,0);
        assertEq(StandardVault(payable(suite.vault)).totalShares(),1_000_000);
        assertGt(IERC20(WETH).balanceOf(alice)+IERC20(USDC).balanceOf(alice),0);
    }

}

/// @notice A second compatible DEX is described publicly after sealing, then
/// reaches the pool through the actual review, double majorities and keeper.
/// Genesis pins the exact three real V3 code identities; no getter-only trust.
contract GovernedSecondDexNativeForkTest is GovernedCatalogueNativeForkTest {
    address private constant DEX=0x1af415a1EbA07a4986a52B6f2e7dE7003D82231e;
    address private constant MANAGER=0xF0cBce1942A68BEB3d1b73F0dd86C8DCc363eF49;
    address private constant SWAP=0x8A21F6768C1f8075791D08546Dadf6daA0bE820c;
    function _protocol() internal pure override returns(bytes32){return bytes32("SUSHISWAP_V3");}
    function _configuration(G.Profile profile) internal override {
        super._configuration(profile);F.ChainBindings memory b=validator.chainBindings();
        b.uniswapFactory=DEX;b.positionManager=MANAGER;b.swapRouter=SWAP;
        validator=new UniswapV3SuiteValidator(b,validator.usdFeedsRoot(),validator.stablePairsRoot(),SEQUENCER,
            marketRisk,validator.approvedAaveProvider(),validator.approvedAavePool(),new bytes32[](0));
        ISecondDexIdentity(address(validator)).configureProtocol(_protocol());
        ISecondDexIdentity(address(factory)).configureProtocol(_protocol());
        config.dexPool=0xf3Eb87C1F6020982173C908E7eB31aA66c1f0296;
        config.conversionMaxInput[0] = SUSHI_WETH_FORK_TRANCHE;
    }

    function testConversionTrancheIsQualifiedOnTheSecondDex() public {
        marketRisk.validateConversionRoutes(abi.encode(config), DEX, address(treasury), USDC);
        F.PoolConfig memory oversized = config;
        oversized.conversionMaxInput[0] = 1 ether;
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        marketRisk.validateConversionRoutes(abi.encode(oversized), DEX, address(treasury), USDC);
    }
    function _configureVenueIdentity(GovernanceExtensionRegistry extensions) internal override {
        bytes32[] memory ids=new bytes32[](3);ReceivedCodeIdentity.Rule[] memory rules=new ReceivedCodeIdentity.Rule[](3);
        address[3] memory targets=[DEX,MANAGER,SWAP];
        for(uint8 i;i<3;++i){ids[i]=bytes32(uint256(i+1));rules[i]=ReceivedCodeIdentity.Rule(
            targets[i].codehash,uint32(targets[i].code.length),new uint32[](0),new uint8[](0),i+1);}
        extensions.configureCodeIdentity(new ReceivedCodeIdentity(ids,rules));
        extensions.configureResources(address(0),address(0),validator.approvedVenuesHash());
    }
    function _publishAdditionalVenue(GovernanceExtensionRegistry extensions) internal override {
        GovernanceExtensionRegistry.Venue memory venue=GovernanceExtensionRegistry.Venue(block.chainid,0,DEX,MANAGER,SWAP,
            address(0),address(0),validator.approvedVenuesHash(),bytes32(uint256(1)),bytes32(uint256(2)),bytes32(uint256(3)));
        vm.prank(keeper);vm.expectRevert();extensions.publishVenue(venue);
        vm.prank(founder);extensions.publishVenue(venue);
    }
    function _governedFees() internal override {
        address trader=address(0x7ADE);deal(USDC,trader,100e6);
        vm.startPrank(trader);IERC20(USDC).approve(SWAP,100e6);
        uint256 bought=ISwapRouter(SWAP).exactInputSingle(ISwapRouter.ExactInputSingleParams(
            USDC,WETH,500,trader,block.timestamp,100e6,0,0));
        IERC20(WETH).approve(SWAP,bought);ISwapRouter(SWAP).exactInputSingle(ISwapRouter.ExactInputSingleParams(
            WETH,USDC,500,trader,block.timestamp,bought,0,0));vm.stopPrank();
        vm.prank(keeper);StandardVault(payable(suite.vault)).syncFeesForDeposits();
    }
}

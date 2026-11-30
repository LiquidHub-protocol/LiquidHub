// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {NativeMemberInstallationFixture,StandardVault,StandardRangeManager,IERC20} from "./NativeFeeRebate.t.sol";
import {FuturePoolFactory,FutureSuiteValidator,FutureStrategyEngine} from "./FutureContractFamily.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {IAssetAdmissionRegistry} from "../src/UniswapV3SuiteValidator.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {GovernanceAdmissionRegistry as A} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {CanonicalSuiteDeployer,ICanonicalAdmissionRegistry} from "../src/CanonicalSuiteDeployer.sol";
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";
import {UniswapV3SuiteValidator} from "../src/UniswapV3SuiteValidator.sol";

/// @notice A new compiled family after sealing, actual Governor votes, public
/// registry/Treasury/voting installation and real Uniswap deposit/fees/exit.
/// Only the bootstrap electorate and time-travelled price timestamps are fixtures.
contract FutureContractFamilyGovernanceForkTest is NativeMemberInstallationFixture {
    bool private preparingPrerequisite;
    function setUp()public{_setUpNative(G.Profile.EXPOSED);}
    // Respect the real per-author opening interval while testing several
    // successive decisions. No cooldown or quorum is bypassed in production.
    function _proposalAuthor() internal view override returns (address) {
        if (preparingPrerequisite) return address(0x60002);
        return installationAuthor == address(0) ? founderVoter : installationAuthor;
    }
    function _freshOracles()internal{
        for(uint256 i;i<2;++i){address feed=i==0?ETH_FEED:USDC_FEED;
            (bool ok,bytes memory raw)=feed.staticcall(abi.encodeWithSignature("latestRoundData()"));require(ok);
            (uint80 round,int256 price,,,)=abi.decode(raw,(uint80,int256,uint256,uint256,uint80));
            vm.mockCall(feed,abi.encodeWithSignature("latestRoundData()"),abi.encode(round,price,block.timestamp,block.timestamp,round));}
    }
    function _sealInitialAdmissions()internal{
        A a=catalogue.admissionRegistry();
        CanonicalSuiteDeployer original=new CanonicalSuiteDeployer(ICanonicalAdmissionRegistry(address(a)),
            keccak256(type(ApprovedPoolFactory).creationCode),keccak256(type(UniswapV3SuiteValidator).creationCode),address(registry));
        bytes32[]memory roots=new bytes32[](1);roots[0]=templateRoot;bytes32[]memory venues=new bytes32[](1);venues[0]=keccak256("received native venue");
        a.configure(roots,new bytes32[](0),address(original),venues,validator.usdFeedsRoot(),0);
        a.registerChainSafe(block.chainid,founder,address(treasury),keccak256("received Arbitrum network"),address(0));a.seal();
    }
    function _admitAssets()internal{
        A a=catalogue.admissionRegistry();bytes memory descriptor=validator.dependencyDescriptor(config,G.Profile.EXPOSED);
        bytes32 candidate=a.publish(G.Action.AdmitAssetConfiguration,abi.encode(A.AssetConfiguration(block.chainid,descriptor,config.operationalEvidenceDigest)));
        vm.warp(block.timestamp+7 days);vm.roll(block.number+1);_freshOracles();
        preparingPrerequisite = true;
        uint256 id=_proposal(G.Action.AdmitAssetConfiguration,abi.encode(candidate));
        preparingPrerequisite = false;
        vm.warp(block.timestamp+7 days);vm.roll(block.number+1);gov.finalize(id);
        vm.warp(block.timestamp+2 days);vm.roll(block.number+1);_freshOracles();gov.execute(id);
    }
    function _newFamily()internal{
        config.modelId=keccak256("future local approved family");config.instanceId=keccak256("future local instance");
        marketRisk=new UniswapV3MarketRisk(address(registry));
        FutureSuiteValidator v=new FutureSuiteValidator(validator.chainBindings(),validator.usdFeedsRoot(),validator.stablePairsRoot(),
            SEQUENCER,marketRisk,address(0),address(0),new bytes32[](0));
        v.configureDependencyRegistry(IAssetAdmissionRegistry(address(catalogue.admissionRegistry())));validator=v;
        factory=new FuturePoolFactory(address(gov),founder,IPoolCatalogue(address(catalogue)));
        creationCodes[3]=type(FutureStrategyEngine).creationCode;delete componentProofs;
        bytes32[] memory leaves=new bytes32[](8);
        for(uint8 i;i<6;++i)leaves[i]=keccak256(abi.encode(i,keccak256(creationCodes[i]),validator.argumentSchema(G.Profile.EXPOSED,i)));
        for(uint256 i;i<6;++i){bytes32[] memory a=new bytes32[](8);for(uint256 j;j<8;++j)a[j]=leaves[j];
            bytes32[] memory proof=new bytes32[](3);uint256 indexCursor=i;
            for(uint256 depth;depth<3;++depth){proof[depth]=a[indexCursor^1];for(uint256 j;j<(8>>depth);j+=2)a[j/2]=_pair(a[j],a[j+1]);indexCursor/=2;}
            componentProofs.push(proof);}
        for(uint256 n=8;n>1;n/=2)for(uint256 i;i<n;i+=2)leaves[i/2]=_pair(leaves[i],leaves[i+1]);templateRoot=leaves[0];
    }
    function testNewFamilyAfterBootstrapUsesSameGovernorAndRealPoolVotesMintFeesAndExit()public{
        address g=address(gov);bytes32 govCode=g.codehash;bytes32 firstModel=config.modelId;bytes32 firstRoot=templateRoot;
        bytes32 oldFactory=address(factory).codehash;bytes32 oldValidator=address(validator).codehash;bytes32 oldDomain=validator.configurationDomain();
        _expireBootstrapReservation();
        _freshOracles();
        _sealInitialAdmissions();_newFamily();
        _selectInstallationAuthor(address(0x60003));
        _publishModelForPool(G.Profile.EXPOSED);_admitAssets();
        assertNotEq(address(factory).codehash,oldFactory);assertNotEq(address(validator).codehash,oldValidator);
        assertNotEq(templateRoot,firstRoot);assertNotEq(validator.configurationDomain(),oldDomain);
        vm.prank(alice);vm.expectRevert();catalogue.publishFactory(address(factory));
        assertEq(members.seatCount(),100);
        uint256 ballot = _configurationReadyForExecution(G.Profile.EXPOSED,true);
        // Time advanced through discussion, voting and the execution delay on
        // a frozen block. The recorded oracle round now exceeds the 48h limit.
        vm.expectRevert(GovernanceTreasuryInstallationGuard.DossierReadUnavailable.selector);
        gov.execute(ballot);
        _freshOracles();
        gov.execute(ballot);
        assertEq(address(gov),g);assertEq(g.codehash,govCode);(,bool active,)=catalogue.model(firstModel);assertTrue(active);
        // Warp does not invent market prices: retain the fork's actual quotes,
        // refreshing only their timestamps for the simulated ballot duration.
        _freshOracles();
        _deploySuite();assertTrue(gov.installationFinalized(suite.vault));assertTrue(registry.isRegistered(suite.vault));
        _invest(alice);_assertNativeHooks();assertEq(FutureStrategyEngine(suite.engine).initialEdgeFloor(),300);
        _generateRealFees();assertGt(IERC20(WETH).balanceOf(address(treasury))+IERC20(USDC).balanceOf(address(treasury)),0);
        assertEq(StandardVault(payable(suite.vault)).commissionRate(),1000);assertEq(treasury.rescueSafe(),founder);
        vm.warp(block.timestamp+4 hours+1);vm.roll(block.number+1);vm.prank(alice);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length,0);
        assertEq(address(gov),g);assertEq(g.codehash,govCode);assertEq(members.seatCount(),100);
    }
}

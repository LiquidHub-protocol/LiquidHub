// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {RemotePoolCoordinatorBaseForkTest, F, G, N, Engine, Vault, Registry, Treasury, PoolSuiteInstaller, Gateway, UniswapV3SuiteValidator, ApprovedPoolFactory, ISwapRouter, IERC20, RangeManager} from "./RemotePoolCoordinatorFork.t.sol";
import {FuturePoolFactory,FutureSuiteValidator,FutureStrategyEngine} from "./FutureContractFamily.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {IAssetAdmissionRegistry} from "../src/UniswapV3SuiteValidator.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {RemoteInstallationBook} from "../src/remote/RemoteInstallationBook.sol";
import {IRangeStrategyEngine} from "standard/interfaces/IRangeStrategyEngine.sol";

/// @notice Real Base market, original native network package, genuinely new
/// compiled factory/validator/engine. The source CommandJournal/finality delivery
/// is explicitly the same boundary fixture as the native source lifecycle test.
contract FutureContractFamilyBaseForkTest is RemotePoolCoordinatorBaseForkTest {
    function _futureFamily() internal {
        G.ModelPublication memory previous=command.model;
        F.ChainBindings memory b=validator.chainBindings();
        FutureSuiteValidator next=new FutureSuiteValidator(b,validator.usdFeedsRoot(),validator.stablePairsRoot(),SEQUENCER,
            new UniswapV3MarketRisk(components.registry),address(0),address(0),new bytes32[](0));
        next.configureProtocol(bytes32("FUTURE_V3"));next.configureDependencyRegistry(IAssetAdmissionRegistry(address(coordinator)));
        FuturePoolFactory nextFactory=new FuturePoolFactory(address(coordinator),cfg.founder,IPoolCatalogue(address(coordinator)));
        nextFactory.configureProtocol(bytes32("FUTURE_V3"));factory=nextFactory;validator=next;
        poolConfig.refundDelay=2 days;poolConfig.modelId=keccak256("future code family Base model");poolConfig.instanceId=keccak256("future Base instance");
        poolPrefixes[3]=type(FutureStrategyEngine).creationCode;delete poolProofs;
        bytes32[] memory leaves=new bytes32[](8);
        for(uint8 i;i<6;++i)leaves[i]=keccak256(abi.encode(i,keccak256(poolPrefixes[i]),validator.argumentSchema(G.Profile.EXPOSED,i)));
        for(uint256 i;i<6;++i){bytes32[] memory copy=new bytes32[](8);for(uint256 j;j<8;++j)copy[j]=leaves[j];poolProofs.push(_proof(copy,i));}
        G.ModelPublication memory p=abi.decode(abi.encode(previous),(G.ModelPublication));p.modelId=poolConfig.modelId;p.protocolId=bytes32("FUTURE_V3");p.factory=address(factory);p.validator=address(validator);
        p.factoryCodeHash=address(factory).codehash;p.validatorCodeHash=address(validator).codehash;p.templateRoot=_root(leaves);p.configurationDomain=validator.configurationDomain();p.economicHash=validator.economicHash(poolConfig);
        assertNotEq(p.factoryCodeHash,previous.factoryCodeHash);assertNotEq(p.validatorCodeHash,previous.validatorCodeHash);assertNotEq(p.templateRoot,previous.templateRoot);assertNotEq(p.configurationDomain,previous.configurationDomain);
        bytes memory raw=abi.encode(poolConfig);address w=factory.predictedInstaller(poolConfig.instanceId,validator,p.templateRoot,p.profile,raw);
        F.Suite memory predicted=F.Suite(_create(w,1),_create(w,2),_create(w,3),address(0),_create(w,4),_create(w,5),_create(w,6));
        command.model=p;command.configuration=raw;command.dependencyDigest=keccak256(validator.dependencyDescriptor(poolConfig,G.Profile.EXPOSED));
        command.dependencyReviewHash=keccak256(abi.encode(_review(p)));
        command.envelope.instanceId=poolConfig.instanceId;command.envelope.modelId=poolConfig.modelId;command.envelope.configurationHash=keccak256(raw);
        command.authorization.request=G.InstanceRequest(poolConfig.instanceId,poolConfig.modelId,keccak256(raw),p.economicHash,
            keccak256(abi.encode(block.chainid,address(factory),poolConfig.instanceId,keccak256(raw),predicted)),poolConfig.calibrationDigest,block.chainid,500, bytes32(0));
        delete factoryCertificate;delete validatorCertificate;delete riskCertificate;
    }
    function testFutureFamilyRequiresSafeThenInstallsMintsCollectsFeesAndWithdraws() public {
        bytes32 genesis=cfg.creationRoot;address originalCoordinator=address(coordinator);bytes32 originalCode=originalCoordinator.codehash;
        _futureFamily();
        vm.expectRevert(RemoteInstallationBook.InvalidCommand.selector);this.importFutureFamily();
        vm.prank(keeper);vm.expectRevert();coordinator.approveCompanyModel(command.model);
        vm.prank(cfg.companySafe);coordinator.approveCompanyModel(command.model);
        assertEq(coordinator.commitments(N.companyModelKey(keccak256(abi.encode(command.model)))),keccak256(abi.encode(command.model,validator.chainBindings())));
        F.Suite memory s=_installedSuite();
        Engine.InitialConfig memory lower=abi.decode(poolConfig.strategyConfig,(Engine.InitialConfig));lower.minEdgeBps=299;
        // The old constructor accepts this configuration; the future family
        // adds an actual rule, rather than only a name or metadata getter.
        Engine oldAcceptance=new Engine(s.rangeManager,address(0),components.treasury,IRangeStrategyEngine.StrategyProfile.EXPOSED,lower);
        assertGt(address(oldAcceptance).code.length,0);
        vm.expectRevert(bytes("Future family initial edge policy"));
        new FutureStrategyEngine(s.rangeManager,address(0),components.treasury,IRangeStrategyEngine.StrategyProfile.EXPOSED,lower);
        _invest(s);
        assertEq(FutureStrategyEngine(s.engine).initialEdgeFloor(),300);assertTrue(Registry(components.registry).isCanonicalActive(s.vault));
        assertEq(Vault(payable(s.vault)).commissionRate(),1000);assertEq(Vault(payable(s.vault)).owner(),cfg.companySafe);
        address trader=address(0x7ADE);deal(USDC,trader,5e6);vm.startPrank(trader);IERC20(USDC).approve(ROUTER,5e6);
        uint256 bought=ISwapRouter(ROUTER).exactInputSingle(ISwapRouter.ExactInputSingleParams(USDC,WETH,500,trader,block.timestamp,5e6,0,0));
        IERC20(WETH).approve(ROUTER,bought);ISwapRouter(ROUTER).exactInputSingle(ISwapRouter.ExactInputSingleParams(WETH,USDC,500,trader,block.timestamp,bought,0,0));vm.stopPrank();
        vm.prank(keeper);Vault(payable(s.vault)).syncFeesForDeposits();
        assertGt(IERC20(WETH).balanceOf(components.treasury)+IERC20(USDC).balanceOf(components.treasury),0);
        vm.warp(block.timestamp+4 hours+1);vm.roll(block.number+1);vm.prank(user);Vault(payable(s.vault)).withdrawPercentage(100);
        assertEq(RangeManager(s.rangeManager).getOwnerPositions().length,0);assertGt(IERC20(USDC).balanceOf(user)+IERC20(WETH).balanceOf(user),0);
        assertEq(cfg.creationRoot,genesis);assertEq(address(coordinator),originalCoordinator);assertEq(originalCoordinator.codehash,originalCode);
        assertEq(Treasury(payable(components.treasury)).rescueSafe(),cfg.companySafe);
    }
    function importFutureFamily() external {require(msg.sender==address(this));_import();}
    function testFutureFamilyApprovalRejectsWrongRuntimeOrDomainOrChain() public {
        _futureFamily();G.ModelPublication memory p=command.model;p.factoryCodeHash=bytes32(uint256(1));
        vm.prank(cfg.companySafe);vm.expectRevert();coordinator.approveCompanyModel(p);
        p=command.model;p.configurationDomain=bytes32(uint256(1));vm.prank(cfg.companySafe);vm.expectRevert();coordinator.approveCompanyModel(p);
        p=command.model;p.chainId=1;vm.prank(cfg.companySafe);vm.expectRevert();coordinator.approveCompanyModel(p);
        assertFalse(coordinator.installationBook().companyApprovedModels(keccak256(abi.encode(command.model))));
    }
}

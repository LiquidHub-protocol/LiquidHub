// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {PoolDependencyRotation,IRotationPool} from "../src/PoolDependencyRotation.sol";
import {ExternalDependencyLib as RotationKeys} from "liquidhub-governance/ExternalDependencyLib.sol";
import {RemoteInstallationBook} from "../src/remote/RemoteInstallationBook.sol";
import {FinalizedStateProofVerifier} from "liquidhub-governance/FinalizedStateProofVerifier.sol";


import {RemotePoolCoordinatorBaseFixture, F, G, N, DnEngine, DnHedge, Engine, Vault,
    DepositorVoting, UniswapV3SuiteValidator} from "./RemotePoolCoordinatorFork.t.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {IStartupFeed} from "../src/NativeV3StartupValidation.sol";
import {IRiskAaveProvider} from "../src/UniswapV3MarketRisk.sol";

interface IBaseVotingAaveReserve {
    function getReserveData(address asset) external view returns (uint256[15] memory);
}

contract BaseDepositorRefreshForkTest is RemotePoolCoordinatorBaseFixture {
    // At this historical block the real WETH/USDC market has room for multiple $100 deposits.
    function _forkBlock() internal pure override returns (uint256) { return 27_000_000; }

    function _advanceFeedTime(address feed) private {
        (uint80 round, int256 price,, ,uint80 answered) = IStartupFeed(feed).latestRoundData();
        vm.mockCall(feed, abi.encodeCall(IStartupFeed.latestRoundData, ()),
            abi.encode(round, price, block.timestamp, block.timestamp, answered));
    }

    function _voteAndDeposit(F.Suite memory suite, uint8 parameter) private {
        _investAmount(suite, 100e6);
        {
            address original = user;
            for (uint160 i; i < 2; ++i) {
                user = address(0xDE902 + i);
                vm.warp(vm.getBlockTimestamp() + 901);
                vm.roll(vm.getBlockNumber() + 1);
                _advanceFeedTime(ETH_FEED);
                _advanceFeedTime(USDC_FEED);
                _investAmount(suite, 100e6);
            }
            user = original;
        }
        Vault vault = Vault(payable(suite.vault));
        (uint256 beforeShares,,,,,,,,) = vault.userInfo(user);
        assertGt(beforeShares, 0);
        DepositorVoting voting = DepositorVoting(components.voting);
        vm.warp(block.timestamp + 7 days + 1);
        voting.processMaturities(suite.vault, 256);
        (uint32 current, uint32 low,, uint32 step,,) = voting.parameterBounds(suite.vault, parameter);
        uint32 next = current == low ? low + step : current - step;
        vm.prank(user);
        uint256 id = voting.propose(suite.vault, parameter, next, keccak256("Base strategy refresh"));
        DepositorVoting.Proposal memory p = voting.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(user);
        voting.vote(id, DepositorVoting.Choice.For);
        assertEq(p.electorate, 3);
        assertEq(voting.quorum(p.electorate), 3);
        vm.prank(address(0xDE902));
        voting.vote(id, DepositorVoting.Choice.For);
        uint256 beforeThird = vm.snapshotState();
        vm.prank(address(0xDE903));
        voting.vote(id, DepositorVoting.Choice.Abstain);
        vm.warp(p.endsAt);
        assertEq(uint8(voting.finalize(id)), uint8(DepositorVoting.Outcome.NoQuorum));
        assertTrue(vm.revertToStateAndDelete(beforeThird));
        vm.prank(address(0xDE903));
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.warp(p.executableAt);
        vm.roll(vm.getBlockNumber() + 1);
        // Keep the fork's actual prices while simulating the passage of the voting period.
        _advanceFeedTime(ETH_FEED);
        _advanceFeedTime(USDC_FEED);
        voting.execute(id);
        assertEq(uint8(voting.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Executed));
        (uint32 applied,,,,,) = voting.parameterBounds(suite.vault, parameter);
        assertEq(applied, next);
        assertFalse(Engine(suite.engine).checkpointDue());
        if (suite.hedge == address(0)) assertTrue(Engine(suite.engine).previewDecision().dataFresh);
        else assertTrue(DnEngine(suite.engine).previewDecision().dataFresh);
        _assertFloorRangeOnFork(LiquidHubVaultRegistry(components.registry), suite.vault, keeper);
        _investAmount(suite, 100e6);
        (uint256 afterShares,,,,,,,,) = vault.userInfo(user);
        assertGt(afterShares, beforeShares);
        assertEq(vault.getPendingDepositsCount(), 0);
    }

    function _rotationProof(PoolDependencyRotation rotation,bytes32 key,bool bad) private {
        bytes[] memory proof=new bytes[](1);
        proof[0]=bytes.concat(hex"e3a120",keccak256(abi.encode(keccak256(abi.encode(key,uint256(0))))),hex"01");
        address review=address(uint160(uint256(keccak256(abi.encodePacked(hex"d694",cfg.sourceCatalogue,hex"02")))));
        FinalizedStateProofVerifier.State memory state=_accountRoot(bad?address(0xdead):review,keccak256("review runtime"),keccak256(proof[0]));
        if(bad)vm.expectRevert();
        rotation.refreshApproval(key,state,proof,proof);
    }

    function testRotationBaseRequiresCurrentArbitrumProofAndLocalSafe() public {
        poolConfig.minDepositUsdE8=10e8;poolConfig.maxDepositUsdE8=200e8;
        _prepareCommand(command.model);
        F.Suite memory suite=_installedSuite();
        PoolDependencyRotation rotation=validator.dependencyRotation();
        address next=makeAddr("Base router");
        vm.etch(next,ROUTER.code);
        bytes32 key=RotationKeys.dependencyKey(block.chainid,10,next,DEX,0);
        _rotationProof(rotation,key,true);
        vm.prank(cfg.companySafe);vm.expectRevert();rotation.scheduleReplacement(suite.vault,2,next,address(0),bytes32("Base"));
        _rotationProof(rotation,key,false);
        vm.expectRevert(PoolDependencyRotation.Unauthorized.selector);rotation.scheduleReplacement(suite.vault,2,next,address(0),bytes32("Base"));
        vm.prank(cfg.companySafe);bytes32 id=rotation.scheduleReplacement(suite.vault,2,next,address(0),bytes32("Base"));
        vm.prank(cfg.companySafe);vm.expectRevert(PoolDependencyRotation.NotReady.selector);rotation.executeReplacement(suite.vault,id);
        vm.warp(vm.getBlockTimestamp()+48 hours);vm.roll(vm.getBlockNumber()+1);
        _advanceFeedTime(ETH_FEED);_advanceFeedTime(USDC_FEED);
        _rotationProof(rotation,keccak256("other"),false);
        vm.prank(cfg.companySafe);vm.expectRevert();rotation.executeReplacement(suite.vault,id);
        _rotationProof(rotation,key,false);
        RemoteInstallationBook book=coordinator.installationBook();
        vm.prank(cfg.companySafe);book.setDependencySuspended(key,true,bytes32("incident"));
        vm.prank(cfg.companySafe);vm.expectRevert();rotation.executeReplacement(suite.vault,id);
        vm.prank(cfg.companySafe);book.setDependencySuspended(key,false,bytes32("verified"));
        vm.prank(cfg.companySafe);rotation.executeReplacement(suite.vault,id);
        assertEq(IRotationPool(suite.rangeManager).swapRouter(),next);
        (address originalRouter,address currentRouter)=rotation.changes(suite.vault,2);
        assertEq(originalRouter,ROUTER);assertEq(currentRouter,next);
        _investAmount(suite,100e6);
        (uint256 shares,,,,,,,,)=Vault(payable(suite.vault)).userInfo(user);
        assertGt(shares,0);
        assertEq(Vault(payable(suite.vault)).getPendingDepositsCount(),0);
    }

    function testBaseExposedVoteRefreshesBeforeCreditingNextDeposit() public {
        poolConfig.minDepositUsdE8 = 10e8;
        poolConfig.maxDepositUsdE8 = 200e8;
        _prepareCommand(command.model);
        _voteAndDeposit(_installedSuite(), 0);
    }

    function testBaseStableVoteRefreshesBeforeCreditingNextDeposit() public {
        (address token, address market) = _createReceiptMarket();
        vm.warp(block.timestamp + 2 hours);
        _voteAndDeposit(_installReceiptPeer(token, market, 75e8), 0);
    }

    function testBaseDnHfVoteRefreshesBeforeCreditingNextHedgedDeposit() public {
        address provider = 0xe20fCBdBfFC4Dd138cE8b2E6FBb6CB49777ad64D;
        address aave = IRiskAaveProvider(provider).getPool();
        bytes32 protocol = command.model.protocolId;
        bytes memory args = abi.encode(validator.chainBindings(), validator.usdFeedsRoot(), bytes32(0),
            SEQUENCER, components.treasuryMarketRisk, provider, aave, new bytes32[](0));
        uint256 i = _index("V3_VALIDATOR");
        validator = UniswapV3SuiteValidator(coordinator.deploySuiteComponent(prefixes[i], args,
            keccak256("Base native DN validator"), _proof(_codeLeaves(), i), true, protocol));
        validatorCertificate = N.ComponentCertificate("V3_VALIDATOR", address(validator), keccak256(prefixes[i]), args);
        uint256[15] memory collateral = IBaseVotingAaveReserve(aave).getReserveData(USDC);
        uint256[15] memory borrow = IBaseVotingAaveReserve(aave).getReserveData(WETH);
        poolConfig.aavePool = aave;
        poolConfig.aTokenCollateral = address(uint160(collateral[8]));
        poolConfig.variableDebtVolatile = address(uint160(borrow[10]));
        poolConfig.hedgeParameters = [uint16(2000), 100, 15000, uint16(collateral[0] >> 16)];
        poolConfig.hedgeCriticalBps = 2475;
        poolConfig.hedgeAdjustCooldown = 14400;
        poolConfig.minDepositUsdE8 = 10e8;
        poolConfig.maxDepositUsdE8 = 200e8;
        poolConfig.modelId = keccak256("Base native DN");
        poolConfig.instanceId = keccak256("Base DN vote and deposit");
        poolConfig.strategyConfig = abi.encode(DnEngine.InitialConfig(900,900,3600,900,14400,3600,
            600,600,600,800,2000,300,2500,2000,2500,1250,5000,30,12500,300,100));
        _prepareModel(protocol, G.Profile.DN);
        F.Suite memory suite = _installedSuite();
        _voteAndDeposit(suite, 4);
        assertGt(DnHedge(suite.hedge).variableDebtWeth().balanceOf(suite.hedge), 0);
    }
}

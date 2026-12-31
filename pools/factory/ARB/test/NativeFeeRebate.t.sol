// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {NativeFactoryFixture,StandardVault,StandardRangeManager,StandardEngine,StandardPause,Vm} from "./NativeFactoryFixture.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {DepositorVoting} from "depositor/DepositorVoting.sol";
import {GovernanceFeeRebate} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {IStartupFeed} from "../src/NativeV3StartupValidation.sol";
import {TechnicalGovernance} from "liquidhub-governance/TechnicalGovernance.sol";
import {PoolExternalAddressReview} from "liquidhub-governance/PoolExternalAddressReview.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {ISwapRouter} from "v3-periphery/contracts/interfaces/ISwapRouter.sol";

interface IInstalledCompanyRunner { function botAddress() external view returns(address); }

abstract contract NativeFeeRebateBase is NativeFactoryFixture {
    function _freshFeed(address feed) internal {
        (bool ok,bytes memory raw)=feed.staticcall(abi.encodeWithSignature("latestRoundData()"));require(ok);
        (uint80 round,int256 price,,,)=abi.decode(raw,(uint80,int256,uint256,uint256,uint80));
        vm.mockCall(feed,abi.encodeWithSignature("latestRoundData()"),abi.encode(round,price,block.timestamp,block.timestamp,round));
    }
    function _invest(address user) internal {
        StandardVault v=StandardVault(payable(suite.vault));
        deal(USDC,user,50e6);vm.startPrank(user);IERC20(USDC).approve(suite.vault,50e6);v.deposit(0,50e6);vm.stopPrank();
        // A public keeper first publishes the canonical four-layer decision.
        if(StandardEngine(suite.engine).checkpointDue()){vm.prank(keeper);StandardEngine(suite.engine).checkpointMarketState();}
        (bool zero,uint256 amount)=v.getDepositSwapParams();uint256[] memory inputs=new uint256[](amount==0?0:1);uint256[] memory outputs=new uint256[](amount==0?0:1);
        if(amount!=0){
            (uint128 p0,uint128 p1,,,,)=StandardRangeManager(suite.rangeManager).priceCache();
            inputs[0]=amount;outputs[0]=zero?amount*uint256(p0)*1e6/uint256(p1)/1e18*99/100:amount*uint256(p1)*1e18/uint256(p0)/1e6*99/100;
        }
        vm.prank(keeper);v.processDepositPermissionless(inputs,outputs,zero?WETH:USDC,zero?USDC:WETH);
    }
    function _assertOccupiedNativeIdentity(G.InstanceRequest memory request, bytes32 identity) internal {
        PoolExternalAddressReview review = catalogue.externalAddressReview();
        uint256 countBefore = catalogue.instanceCount();
        // A different proposal and instance still claim the same occupied identity.
        config.instanceId = keccak256(abi.encode("second proposal for the occupied Arbitrum market", request.instanceId));
        _prepareBallotMarket();
        G.InstanceRequest memory duplicate = catalogue.authorization(request.instanceId).request;
        duplicate.instanceId = config.instanceId;
        // A second member can propose immediately with its own keeper terms.
        bytes memory second = bytes.concat(abi.encode(config),abi.encode(bob,keeper,uint256(0.1 ether),keccak256("LIQUIDHUB_POOL_AUTHOR_V1")));
        duplicate.configurationHash = catalogue.publishConfiguration(second);
        duplicate.installationHash = factory.previewInstallationHash(config.instanceId,validator,templateRoot,nativeProfile,second);
        assertNotEq(duplicate.configurationHash,request.configurationHash);
        assertEq(review.identityOf(duplicate),identity);
        // The operator funds this local account on the current fork before attesting.
        vm.deal(keeper, 1 ether);
        assertGe(keeper.balance, 0.1 ether);
        assertGe(uint256(0.1 ether), 1_000_000 * block.basefee);
        vm.prank(keeper); factory.attestKeeper(second, "tested RPC capabilities", 2);
        vm.prank(bob); uint256 id = gov.propose(G.Action.AuthorizeInstance,abi.encode(duplicate),keccak256(second));
        vm.warp(vm.getBlockTimestamp()+2 days); vm.roll(vm.getBlockNumber()+1); _stampBallotPrices();
        gov.assertDecisionValidForOpening(id);
        gov.openNextTechnical();
        for (uint256 i; i<6 && gov.proposal(id).result == TechnicalGovernance.Result.Pending; ++i) gov.processElectorate(id,32);
        assertEq(gov.proposal(id).start,0);
        vm.warp(gov.proposal(id).createdAt+7 days); gov.processElectorate(id,32);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Cancelled));
        assertEq(registry.poolForIdentity(identity),suite.vault);
        assertEq(catalogue.authorization(duplicate.instanceId).decisionId, bytes32(0));
        assertEq(catalogue.instanceCount(), countBefore);
        config.instanceId = request.instanceId;
    }

    function _swap() internal {
        address trader=address(0x7ADE);deal(USDC,trader,100000e6);
        vm.startPrank(trader);IERC20(USDC).approve(ROUTER,100000e6);
        ISwapRouter(ROUTER).exactInputSingle(ISwapRouter.ExactInputSingleParams(USDC,WETH,500,trader,block.timestamp,100000e6,0,0));vm.stopPrank();
    }
    function _generateRealFees() internal {
        _swap();
        vm.prank(keeper);StandardVault(payable(suite.vault)).syncFeesForDeposits();
    }
    function _assertNativeHooks() internal view {
        StandardVault v=StandardVault(payable(suite.vault));assertTrue(v.initialPositionEstablished());assertEq(v.getPendingDepositsCount(),0);
        GovernanceFeeRebate r=GovernanceFeeRebate(suite.rebate);
        assertEq(r.totalShares(),v.totalShares());assertGt(r.shares(alice),0);assertEq(r.shares(address(0xdead)),1_000_000);
        (uint256 shares,,,,)=journal.holdings(alice,suite.vault);assertEq(shares,r.shares(alice));
        assertTrue(registry.isCanonicalActive(suite.vault));
    }
    function _assertRealRebate() internal {
        _generateRealFees();GovernanceFeeRebate r=GovernanceFeeRebate(suite.rebate);assertGt(r.lotCount(),0,"real Uniswap fees must fund a native rebate lot");
        vm.roll(block.number+1);
        // Each RPC transaction starts with cold contracts and storage. Do not
        // let earlier fixture calls disguise an insufficient history stipend.
        address snapshots=address(gov.electorateSnapshots());vm.cool(address(gov));vm.cool(address(members));vm.cool(address(journal));vm.cool(address(registry));vm.cool(snapshots);
        (bool known,uint256 rate)=r.effectiveRate(alice,r.lotCount());assertTrue(known,"cold real governance history must fit settlement gas");assertEq(rate,800);
        r.settle(alice,32);uint256 a=r.claimable0(alice);uint256 b=r.claimable1(alice);assertGt(a+b,0);uint256 before0=IERC20(WETH).balanceOf(alice);uint256 before1=IERC20(USDC).balanceOf(alice);
        // Leaving the college never erases already funded rights.
        vm.prank(alice);members.resign();assertFalse(gov.isEligibleMember(alice));
        vm.prank(keeper);r.claimFor(alice);assertEq(IERC20(WETH).balanceOf(alice),before0+a);assertEq(IERC20(USDC).balanceOf(alice),before1+b);
    }
    function _assertNativeDepositorVote() internal {
        _invest(alice);vm.warp(vm.getBlockTimestamp()+901);vm.roll(block.number+1);_invest(bob);
        vm.warp(vm.getBlockTimestamp()+901);vm.roll(vm.getBlockNumber()+1);
        _freshFeed(ETH_FEED);_freshFeed(USDC_FEED);_invest(address(0xDE903));
        vm.warp(vm.getBlockTimestamp()+7 days+1);vm.roll(block.number+1);voting.processMaturities(suite.vault,256);
        vm.prank(alice);uint256 id=voting.propose(suite.vault,0,250,keccak256("public bounded parameter proposal"));
        vm.expectRevert(abi.encodeWithSelector(DepositorVoting.PendingProposal.selector, id));
        vm.prank(bob);
        voting.propose(suite.vault,0,250,keccak256("different depositor and explanation"));
        assertEq(voting.queuedSetting(suite.vault,0),0);
        vm.warp(voting.getProposal(id).startsAt);vm.roll(block.number+1);
        vm.prank(alice);voting.vote(id,DepositorVoting.Choice.For);vm.prank(bob);voting.vote(id,DepositorVoting.Choice.For);
        vm.prank(address(0xDE903));voting.vote(id,DepositorVoting.Choice.Against);
        vm.warp(voting.getProposal(id).endsAt);vm.roll(block.number+1);voting.finalize(id);
        vm.warp(voting.getProposal(id).executableAt);vm.roll(block.number+1);
        _freshFeed(ETH_FEED); _freshFeed(USDC_FEED);
        vm.prank(keeper);voting.execute(id);
        (uint32 current,,,)=StandardEngine(suite.engine).depositorParameter(0);assertEq(current,250);
        assertTrue(StandardVault(payable(suite.vault)).initialPositionEstablished());
    }
    function _assertNativeRetirement() internal {
        _invest(alice);StandardVault v=StandardVault(payable(suite.vault));
        vm.prank(founder);StandardPause(suite.pause).closeForSafety(1,keccak256("received safety finding"));
        assertTrue(v.initialPositionEstablished());
        // Initial deployment has fewer than five pools on this chain. Only the bounded Safe
        // safety route can retire this pool; it must still let the last user exit.
        vm.expectRevert();registry.governanceFinalizeRetired(suite.vault);
        vm.warp(vm.getBlockTimestamp()+4 hours+1);vm.roll(block.number+1);
        vm.prank(alice);v.withdrawPercentage(100);
        assertEq(v.totalShares(),1_000_000);assertEq(v.getPendingDepositsCount(),0);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length,0);
        vm.prank(keeper);registry.governanceFinalizeRetired(suite.vault);
        assertEq(StandardPause(suite.pause).lifecycle(),2);
        assertFalse(registry.isCanonicalActive(suite.vault));
    }
}
contract NativeStandardFeeRebateForkTest is NativeFeeRebateBase {
    function setUp()public{_setUpNative(G.Profile.EXPOSED);_deploySuite();}
    function testRealPublicFirstMintUpdatesAllNativeJournals()public{_invest(alice);_assertNativeHooks();}
    function testRealUniswapFeesFundAndPayHistoricalMemberRebate()public{_invest(alice);_assertNativeHooks();_assertRealRebate();}
    function testRealDepositorsVoteAndPublicKeeperAppliesBoundedParameter()public{_assertNativeDepositorVote();}
    function testLastUserExitAllowsPublicFinalRetirement()public{_assertNativeRetirement();}
}
contract NativeDNFeeRebateForkTest is NativeFeeRebateBase {
    function setUp()public{_setUpNative(G.Profile.DN);_deploySuite();}
    function testRealDnPublicFirstMintUpdatesAllNativeJournals()public{_invest(alice);_assertNativeHooks();}
    function testRealDnUniswapFeesFundAndPayHistoricalMemberRebate()public{_invest(alice);_assertNativeHooks();_assertRealRebate();}
    function testRealDnDepositorsVoteAndPublicKeeperAppliesBoundedParameter()public{_assertNativeDepositorVote();}
    function testLastDnUserExitRepaysDebtAndAllowsPublicFinalRetirement()public{_assertNativeRetirement();}
}

/// Company bootstrap and a subsequent member-authored installation on the same fork.
abstract contract NativeMemberInstallationFixture is NativeFeeRebateBase {
    address internal installationAuthor;

    function _expireBootstrapReservation() internal {
        G.InstanceAuthorization memory initial = catalogue.authorization(config.instanceId);
        assertEq(uint8(initial.state), uint8(G.InstanceState.Available));
        vm.warp(uint256(initial.eta) + catalogue.START_BUDGET());
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(catalogue.materializeExpiry(config.instanceId));
        assertEq(uint8(catalogue.authorization(config.instanceId).state), uint8(G.InstanceState.Expired));
    }

    function _selectInstallationAuthor(address author) internal {
        installationAuthor = author;
        config.botOperator = address(0);
    }

    function _encodedConfig() internal view override returns (bytes memory) {
        if (installationAuthor == address(0)) return super._encodedConfig();
        return bytes.concat(abi.encode(config), abi.encode(
            installationAuthor, keeper, uint256(0.1 ether), keccak256("LIQUIDHUB_POOL_AUTHOR_V1")
        ));
    }

    function _attestPoolKeeper() internal override {
        if (installationAuthor == address(0)) return;
        bytes memory raw = _encodedConfig();
        vm.deal(keeper, 1 ether);
        vm.prank(keeper);
        factory.attestKeeper(raw, "tested RPC capabilities", 2);
    }
}

contract NativeMemberAuthorForkTest is NativeFeeRebateBase {
    uint16 private votedCommission = 1000;

    function _proposalAuthor() internal view override returns(address) { return alice; }
    function _configuration(G.Profile profile) internal override {
        super._configuration(profile);
        config.botOperator = address(0);
        config.commissionBps = votedCommission;
    }
    function _encodedConfig() internal view override returns(bytes memory) {
        return bytes.concat(abi.encode(config), abi.encode(alice, keeper, uint256(0.1 ether), keccak256("LIQUIDHUB_POOL_AUTHOR_V1")));
    }
    function _attestPoolKeeper() internal override {
        bytes memory raw = _encodedConfig();
        vm.deal(keeper, 1 ether); vm.prank(keeper); factory.attestKeeper(raw, "tested RPC capabilities", 2);
    }
    function testMemberFactoryCreditsAuthorOnActualSwap() external { _checkAuthorSwap(G.Profile.EXPOSED); }

    function testMemberVotesAddressesAndInstallsExistingArbitrumMarketOnce() external {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC",string(""));
        if (bytes(rpc).length == 0) { require(!vm.envOr("LIQUIDHUB_FULL_TESTS",false),"Arbitrum fork RPC required"); vm.skip(true); return; }
        vm.createSelectFork(rpc, _nativeForkBlock());
        assertEq(block.chainid, 42161);
        uint256 archiveTime = vm.getBlockTimestamp();
        // Qualification (14 days), address approval (9), then installation approval (11).
        _prepareOnSelectedNativeFork(G.Profile.EXPOSED, 34 days);
        _publishModelForPool(G.Profile.EXPOSED);
        _prepareBallotMarket();
        assertGt(config.dexPool.code.length, 0);
        bytes32 hash = catalogue.publishConfiguration(_encodedConfig());
        PoolExternalAddressReview review = catalogue.externalAddressReview();
        vm.expectRevert(PoolExternalAddressReview.DependencyApprovalPending.selector);
        review.assertApproved(config.instanceId,config.modelId,hash);
        catalogue.setDependencyVoting(true);
        uint256 addresses = _proposal(G.Action.ApproveDossierDependencies,
            abi.encode(config.modelId, hash, catalogue.dependencyVotingEpoch(), review.dossierDependencyDigest(config.modelId,hash)));
        vm.warp(gov.proposal(addresses).end); vm.roll(vm.getBlockNumber()+1); _stampBallotPrices(); gov.finalize(addresses);
        vm.warp(gov.proposal(addresses).eta); vm.roll(vm.getBlockNumber()+1); _stampBallotPrices(); gov.execute(addresses);
        assertEq(gov.proposalAuthor(addresses),alice);
        assertEq(gov.proposal(addresses).recusedSeat, gov.memberSeat(alice));
        assertEq(gov.voteOfSeat(addresses, gov.memberSeat(alice)), 0);
        review.assertApproved(config.instanceId,config.modelId,hash);
        assertEq(catalogue.instanceCount(),0);
        vm.clearMockedCalls();
        assertEq(vm.getBlockTimestamp(),archiveTime - 11 days);
        uint256 ordinary = gov.nextTechnicalOpening(gov.memberSeat(alice));
        assertLt(vm.getBlockTimestamp(),ordinary);
        uint256 poolVote = _configurationReadyForExecution(G.Profile.EXPOSED,false);
        assertEq(gov.proposal(poolVote).start,gov.proposal(addresses).start + 11 days);
        assertLt(gov.proposal(poolVote).start,ordinary);
        assertEq(gov.nextTechnicalOpening(gov.memberSeat(alice)),gov.proposal(poolVote).start + 30 days);
        assertEq(gov.proposalAuthor(poolVote),alice);
        assertEq(gov.proposal(poolVote).recusedSeat,gov.memberSeat(alice));
        gov.execute(poolVote);
        assertEq(vm.getBlockTimestamp(),archiveTime);
        _deploySuite();
        G.InstanceRequest memory request = catalogue.authorization(config.instanceId).request;
        bytes32 identity = review.identityOf(request);
        assertEq(request.configurationHash,hash);
        assertEq(registry.poolForIdentity(identity),suite.vault);
        assertTrue(gov.installationFinalized(suite.vault));
        assertEq(GovernanceFeeRebate(suite.rebate).poolAuthor(),alice);
        _invest(alice);
        _assertNativeHooks();

        _assertOccupiedNativeIdentity(request, identity);
        assertEq(catalogue.instanceCount(),1);
    }
    function testDnMemberFactoryCreditsAuthorOnActualSwap() external { _checkAuthorSwap(G.Profile.DN); }

    function testMemberVotesFifteenPercentExposed() external {
        votedCommission = 1500;
        _checkAuthorSwap(G.Profile.EXPOSED);
    }
    function testMemberVotesTwentyPercentDn() external {
        votedCommission = 2000;
        _checkAuthorSwap(G.Profile.DN);
    }

    function _checkAuthorSwap(G.Profile profile) internal {
        _setUpNative(profile);
        uint256 runnerKey = uint256(keccak256("disposable fork runner signer"));
        address runner = vm.addr(runnerKey);
        vm.prank(keeper); vm.expectRevert(); validator.nominateCompanyRunner(keeper);
        vm.prank(founder); validator.nominateCompanyRunner(runner);
        vm.prank(keeper); vm.expectRevert(); validator.acceptCompanyRunner();
        vm.prank(runner); validator.acceptCompanyRunner();
        uint16 approved = config.commissionBps;
        config.commissionBps = approved == 1000 ? 1500 : 1000;
        vm.expectRevert();
        factory.start(config.instanceId, _encodedConfig(), creationCodes[0], componentProofs[0]);
        config.commissionBps = approved;
        _deploySuite();
        assertEq(IInstalledCompanyRunner(suite.module).botAddress(),runner);
        vm.prank(founder); validator.nominateCompanyRunner(address(0));
        assertEq(validator.companyRunner(),address(0));
        assertEq(IInstalledCompanyRunner(suite.module).botAddress(),runner);
        GovernanceFeeRebate rebate = GovernanceFeeRebate(suite.rebate);
        assertEq(rebate.poolAuthor(), alice);
        assertEq(rebate.authorKeeper(), keeper);
        _invest(alice);
        _checkRunnerFallback(profile,runner,rebate);
        _swap();
        _assertAuthorCollection(false);
        uint256 credit = rebate.authorCredit1();
        assertGt(credit, 0);
        uint256 expiry=uint256(rebate.lastKeeperProof()) + 72 hours;
        vm.warp(expiry - 1); assertTrue(rebate.authorCovered());
        _swap();
        vm.warp(expiry); assertFalse(rebate.authorCovered());
        uint256 treasuryBalance=IERC20(USDC).balanceOf(address(treasury));
        _assertAuthorCollection(true);
        assertTrue(rebate.authorCovered());
        assertEq(rebate.authorCredit1(), credit, "fees collected during recovery belong to Treasury");
        assertGt(IERC20(USDC).balanceOf(address(treasury)),treasuryBalance);
        _swap();
        _assertAuthorCollection(false);
        assertGt(rebate.authorCredit1(), credit);
        uint256 earnedBeforeExit = rebate.authorCredit1();
        vm.roll(vm.getBlockNumber() + 1);
        // A single archived block provides no new oracle rounds during the 72-hour jump.
        // Check the actual fail-closed withdrawal first, then replay the two recorded prices.
        vm.expectRevert(profile == G.Profile.DN ? bytes4(keccak256("E73()")) : bytes4(keccak256("NavUnavailable()")));
        vm.prank(alice); StandardVault(payable(suite.vault)).withdrawPercentage(100);
        address[2] memory feeds = [ETH_FEED, USDC_FEED];
        uint256 nowAtFork = vm.getBlockTimestamp();
        for (uint256 i; i < feeds.length; ++i) {
            (uint80 round, int256 price,,, uint80 answered) = IStartupFeed(feeds[i]).latestRoundData();
            vm.mockCall(feeds[i], abi.encodeCall(IStartupFeed.latestRoundData, ()),
                abi.encode(round, price, nowAtFork, nowAtFork, answered));
        }
        StandardRangeManager(suite.rangeManager).refreshPriceCache();
        vm.prank(alice); StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(rebate.shares(alice), 0);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length, 0);
        // A last collection during exit can increase the credit. Withdrawing LP capital cannot spend it.
        credit = rebate.authorCredit1();
        assertGe(credit, earnedBeforeExit);
        uint256 beforeBalance = IERC20(USDC).balanceOf(alice);
        rebate.claimAuthor(USDC);
        assertEq(IERC20(USDC).balanceOf(alice) - beforeBalance, credit);
    }

    function _checkRunnerFallback(G.Profile profile,address runner,GovernanceFeeRebate rebate) private {
        uint32 epoch=abi.decode(config.strategyConfig,(uint32));
        uint256 nextEpoch=(vm.getBlockTimestamp()/epoch+1)*epoch;
        uint64 last=rebate.lastKeeperProof();
        vm.warp(nextEpoch+59);
        vm.startPrank(runner);vm.expectRevert(StandardEngine.KeeperWindowActive.selector);
        StandardEngine(suite.engine).checkpointMarketState();vm.stopPrank();
        vm.warp(nextEpoch+60);
        string memory dir=vm.envOr("AUTHOR_RUNNER_RECEIPTS",string(""));
        if(bytes(dir).length!=0){
            // Capture only this action's actual accounts and pre-state for a separately signed Anvil transaction.
            uint256 snapshot=vm.snapshotState();
            vm.startStateDiffRecording();
            vm.prank(runner);StandardEngine(suite.engine).checkpointMarketState();
            Vm.AccountAccess[] memory accesses=vm.stopAndReturnStateDiff();
            require(vm.revertToStateAndDelete(snapshot));
            _exportRunnerState(accesses,dir,profile);
        }
        vm.prank(runner);StandardEngine(suite.engine).checkpointMarketState();
        assertFalse(StandardEngine(suite.engine).checkpointDue());
        assertEq(rebate.lastKeeperProof(),last);
        assertTrue(rebate.authorCovered());
    }

    function _exportRunnerState(Vm.AccountAccess[] memory accesses,string memory dir,G.Profile profile) private {
        address[] memory addresses=new address[](accesses.length);
        bytes[] memory codes=new bytes[](accesses.length);
        uint256 n;
        for(uint256 i;i<accesses.length;++i)n+=accesses[i].storageAccesses.length;
        address[] memory accounts=new address[](n);
        bytes32[] memory slots=new bytes32[](n);
        bytes32[] memory values=new bytes32[](n);
        n=0;
        for(uint256 i;i<accesses.length;++i){
            address account=accesses[i].account;
            addresses[i]=account;
            codes[i]=account.code;
            for(uint256 j;j<accesses[i].storageAccesses.length;++j){
                Vm.StorageAccess memory access=accesses[i].storageAccesses[j];
                accounts[n]=access.account;slots[n]=access.slot;values[n]=vm.load(access.account,access.slot);++n;
            }
        }
        string memory file=string.concat(dir,profile==G.Profile.DN?"/DN.hex":"/EXPOSED.hex");
        vm.writeFile(file,vm.toString(abi.encode(block.timestamp,suite.engine,keeper,addresses,codes,accounts,slots,values)));
    }
}

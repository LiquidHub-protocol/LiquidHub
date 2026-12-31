// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {NativeFeeRebateBase} from "./NativeFeeRebate.t.sol";
import {NativeStableFactoryFixture} from "./NativeStableFactory.t.sol";
import {StandardVault,StandardRangeManager,StandardEngine,DNEngine} from "./NativeFactoryFixture.sol";
import {DepositorVoting} from "depositor/DepositorVoting.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {AaveHedgeManager} from "dn/AaveHedgeManager.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// @dev Reuse the real installed engine/hedge grids. All choices traverse the
/// actual local voting contract, including its J19/J30 application calendar.
abstract contract NativeDepositorAssertions is Test {
    address internal constant FIRST = address(0xDE901);
    address internal constant THIRD = address(0xDE903);
    address internal constant SECOND = address(0xDE902);

    function _matrix(DepositorVoting votes,address vault,address engine,address hedge,address executor) internal {
        uint256 maturity=vm.getBlockTimestamp()+7 days+1;
        vm.prank(FIRST);vm.expectRevert(DepositorVoting.NotEligible.selector);
        votes.propose(vault,0,250,keccak256("immature"));
        vm.warp(maturity);vm.roll(vm.getBlockNumber()+1);votes.processMaturities(vault,256);
        vm.prank(address(0xBAD));vm.expectRevert(DepositorVoting.NotEligible.selector);
        votes.propose(vault,0,250,keccak256("not invested"));
        uint8 count=hedge==address(0)?4:5;
        vm.prank(FIRST);vm.expectRevert(DepositorVoting.InvalidParameter.selector);
        votes.propose(vault,count,250,keccak256("outside five targets"));
        for(uint8 parameter;parameter<count;++parameter){
            (uint32 current,uint32 minimum,uint32 maximum,uint32 step,,)=votes.parameterBounds(vault,parameter);
            uint32 value=current==minimum?minimum+step:minimum;
            vm.prank(FIRST);vm.expectRevert(DepositorVoting.InvalidValue.selector);
            votes.propose(vault,parameter,maximum+step,keccak256("outside upper bound"));
            if(step>1){vm.prank(FIRST);vm.expectRevert(DepositorVoting.InvalidValue.selector);
                votes.propose(vault,parameter,minimum+1,keccak256("off grid"));}
            uint256 id=_accept(votes,vault,parameter,value,executor);
            assertEq(uint256(votes.getProposal(id).outcome),uint256(DepositorVoting.Outcome.Executed));
            (uint32 applied,,,,,)=votes.parameterBounds(vault,parameter);assertEq(applied,value);
            (uint64 appliedAt,uint64 proposeAt,uint64 executeAt)=votes.parameterCooldown(vault,parameter);
            assertEq(proposeAt,appliedAt+19 days);assertEq(executeAt,appliedAt+30 days);
            vm.prank(FIRST);vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector,proposeAt));
            votes.propose(vault,parameter,current,keccak256("cannot immediately reverse"));
            if(parameter==0){
                vm.warp(proposeAt);vm.roll(vm.getBlockNumber()+1);
                uint256 again=_accept(votes,vault,parameter,current,executor);
                assertEq(votes.getProposal(again).executableAt,executeAt,"J19 vote applies on J30 exactly");
            }
        }
        assertGt(StandardEngine(engine).depositorConfigurationRevision(),1);
        if(hedge!=address(0)){
            assertEq(AaveHedgeManager(hedge).hfRepairTriggerBps(),14000);
            assertGe(AaveHedgeManager(hedge).operationalHfTargetBps(),18000);
            assertLe(AaveHedgeManager(hedge).operationalHfTargetBps(),24000);
        }
    }

    function _refreshVoteFeeds() internal virtual;

    function _accept(DepositorVoting votes,address vault,uint8 parameter,uint32 value,address executor)
        private returns(uint256 id)
    {
        vm.prank(FIRST);id=votes.propose(vault,parameter,value,keccak256(abi.encode(parameter,value)));
        DepositorVoting.Proposal memory p=votes.getProposal(id);
        assertEq(p.electorate,3);
        assertEq(votes.quorum(p.electorate),3);
        vm.prank(FIRST);vm.expectRevert(DepositorVoting.NotVoting.selector);
        votes.vote(id,DepositorVoting.Choice.For);
        vm.warp(p.startsAt);vm.roll(vm.getBlockNumber()+1);
        vm.prank(FIRST);votes.vote(id,DepositorVoting.Choice.For);
        vm.prank(FIRST);vm.expectRevert(DepositorVoting.AlreadyVoted.selector);
        votes.vote(id,DepositorVoting.Choice.For);
        vm.prank(SECOND);votes.vote(id,DepositorVoting.Choice.For);
        uint256 beforeThird = vm.snapshotState();
        vm.prank(THIRD);votes.vote(id,DepositorVoting.Choice.Abstain);
        vm.warp(p.endsAt);
        assertEq(uint8(votes.finalize(id)),uint8(DepositorVoting.Outcome.NoQuorum));
        assertTrue(vm.revertToStateAndDelete(beforeThird));
        vm.prank(THIRD);votes.vote(id,DepositorVoting.Choice.Against);
        vm.warp(p.endsAt);vm.roll(vm.getBlockNumber()+1);votes.finalize(id);
        vm.prank(executor);vm.expectRevert(abi.encodeWithSelector(DepositorVoting.TooEarly.selector,p.executableAt));
        votes.execute(id);
        vm.warp(p.executableAt);vm.roll(vm.getBlockNumber()+1);
        _refreshVoteFeeds();
        vm.prank(executor);votes.execute(id);
        (address engine,address hedge,,,,,,) = votes.pools(vault);
        assertFalse(StandardEngine(engine).checkpointDue());
        if (hedge == address(0)) assertTrue(StandardEngine(engine).previewDecision().dataFresh);
        else assertTrue(DNEngine(engine).previewDecision().dataFresh);
        vm.prank(executor);vm.expectRevert(DepositorVoting.InvalidState.selector);votes.execute(id);
    }
}

abstract contract NativeVolatileDepositorMatrix is NativeFeeRebateBase,NativeDepositorAssertions {
    function _exercise() internal {
        _invest(FIRST);vm.warp(vm.getBlockTimestamp()+901);vm.roll(vm.getBlockNumber()+1);_invest(SECOND);
        vm.warp(vm.getBlockTimestamp()+901);vm.roll(vm.getBlockNumber()+1);
        _refreshVoteFeeds();_invest(THIRD);
        assertFalse(gov.isEligibleMember(FIRST));assertFalse(gov.isEligibleMember(SECOND));
        _matrix(voting,suite.vault,suite.engine,suite.hedge,keeper);
        _freshFeed(ETH_FEED);_freshFeed(USDC_FEED);
        _invest(FIRST);_generateRealFees();
        assertGt(IERC20(WETH).balanceOf(address(treasury))+IERC20(USDC).balanceOf(address(treasury)),0);
        vm.warp(vm.getBlockTimestamp()+4 hours+1);vm.roll(vm.getBlockNumber()+1);
        _freshFeed(ETH_FEED);_freshFeed(USDC_FEED);
        vm.prank(THIRD);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        vm.prank(FIRST);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        vm.prank(SECOND);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length,0);
        assertEq(StandardVault(payable(suite.vault)).totalShares(),1_000_000);
        if(suite.hedge!=address(0)){(,uint256 debt,,,,)=AaveHedgeManager(suite.hedge).pool().getUserAccountData(suite.hedge);assertEq(debt,0);}
    }
    function _refreshVoteFeeds() internal override {
        _freshFeed(ETH_FEED); _freshFeed(USDC_FEED);
    }
}
contract NativeExposedDepositorMatrixForkTest is NativeVolatileDepositorMatrix {
    function setUp()public{_setUpNative(G.Profile.EXPOSED);_deploySuite();}
    function testAllFourVotedSettingsKeepRealDepositsFeesAndWithdrawalsFunctional()public{_exercise();}
}
contract NativeDnDepositorMatrixForkTest is NativeVolatileDepositorMatrix {
    function setUp()public{_setUpNative(G.Profile.DN);_deploySuite();}
    function testAllFiveVotedSettingsKeepRealDebtFeesAndWithdrawalsFunctional()public{_exercise();}
}
contract NativeStableDepositorMatrixForkTest is NativeStableFactoryFixture,NativeDepositorAssertions {
    function _refreshVoteFeeds() internal override { _freshStableFeeds(); }
    function setUp()public{_setUpNative(G.Profile.STABLE);_deploySuite();}

    function _investThirdStable() private {
        vm.warp(vm.getBlockTimestamp() + 901);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        _investStable(THIRD, 50e6, 0);
    }

    function testStableQueueAndFinalWithdrawalThroughInstalledVault() public {
        address vault = suite.vault;
        _investStable(FIRST, 50e6, 0);
        vm.warp(vm.getBlockTimestamp() + 901);
        vm.roll(vm.getBlockNumber() + 1);
        _investStable(SECOND, 0, 50e6);
        _investThirdStable();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        voting.processMaturities(vault, 256);

        uint256 first = _proposeDifferentValue(FIRST, 0);
        uint256 waiting = _proposeDifferentValue(SECOND, 1);
        assertEq(uint8(voting.getProposal(waiting).outcome), uint8(DepositorVoting.Outcome.Queued));
        vm.warp(voting.getProposal(first).endsAt);
        assertTrue(voting.release(vault));
        assertEq(uint8(voting.getProposal(first).outcome), uint8(DepositorVoting.Outcome.NoQuorum));
        assertEq(voting.pendingProposal(vault), waiting);

        DepositorVoting.Proposal memory p = voting.getProposal(waiting);
        assertEq(p.electorate, 3);
        vm.warp(p.startsAt);
        vm.prank(FIRST);
        voting.vote(waiting, DepositorVoting.Choice.For);
        vm.prank(SECOND);
        voting.vote(waiting, DepositorVoting.Choice.For);
        vm.prank(THIRD);
        voting.vote(waiting, DepositorVoting.Choice.Against);
        vm.warp(p.endsAt);
        assertEq(uint8(voting.finalize(waiting)), uint8(DepositorVoting.Outcome.Accepted));
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        vm.prank(FIRST);
        StandardVault(payable(vault)).withdrawPercentage(100);
        assertEq(voting.pendingProposal(vault), waiting);
        vm.prank(THIRD);
        StandardVault(payable(vault)).withdrawPercentage(100);
        vm.prank(SECOND);
        StandardVault(payable(vault)).withdrawPercentage(100);
        assertEq(voting.pendingProposal(vault), 0);
        assertEq(uint8(voting.getProposal(waiting).outcome), uint8(DepositorVoting.Outcome.Invalidated));
        assertEq(StandardVault(payable(vault)).totalShares(), 1_000_000);
        vm.warp(p.executableAt);
        vm.expectRevert(DepositorVoting.InvalidState.selector);
        voting.execute(waiting);
    }

    function _proposeDifferentValue(address voter, uint8 parameter) private returns (uint256) {
        (uint32 current, uint32 minimum,, uint32 step,,) = voting.parameterBounds(suite.vault, parameter);
        uint32 nextValue = current == minimum ? minimum + step : minimum;
        vm.prank(voter);
        return voting.propose(suite.vault, parameter, nextValue, keccak256(abi.encode(parameter, nextValue)));
    }

    function testAllFourStableVotedSettingsKeepRealDepositsFeesAndWithdrawalsFunctional()public{
        _investStable(FIRST,50e6,0);vm.warp(vm.getBlockTimestamp()+901);vm.roll(vm.getBlockNumber()+1);
        _investStable(SECOND,0,50e6);assertFalse(gov.isEligibleMember(FIRST));assertFalse(gov.isEligibleMember(SECOND));
        _investThirdStable();
        _matrix(voting,suite.vault,suite.engine,address(0),keeper);_freshStableFeeds();
        _investStable(FIRST,50e6,0);_tradeStable(true,1_000_000e6);
        vm.prank(keeper);StandardVault(payable(suite.vault)).syncFeesForDeposits();
        assertGt(IERC20(t0).balanceOf(address(treasury))+IERC20(t1).balanceOf(address(treasury)),0);
        vm.warp(vm.getBlockTimestamp()+4 hours+1);vm.roll(vm.getBlockNumber()+1);_freshStableFeeds();
        vm.prank(THIRD);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        vm.prank(FIRST);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        vm.prank(SECOND);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length,0);
        assertEq(StandardVault(payable(suite.vault)).totalShares(),1_000_000);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";

import {PauseController as StandardPause} from "standard/PauseController.sol";
import {NativeStableFactoryFixture} from "./NativeStableFactory.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {MultiUserVault as StandardVault} from "standard/MultiUserVault.sol";
import {GovernanceFeeRebate} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// @notice The same real Arbitrum STABLE market and production source contracts
/// are installed through the founder-only factory ballot with three seats.
contract NativeFounderFactoryForkTest is NativeStableFactoryFixture {
    function _externalSeatCount() internal pure override returns (uint256) {
        return 2;
    }

    function setUp() public {
        _setUpNative(G.Profile.STABLE);
    }

    function testFounderFactoryThreeSeatRealInstallDepositFeesBountyAndExit() public {
        _deploySuite();
        assertEq(members.seatCount(), 3);
        assertTrue(gov.founderFactoryPhaseActive());
        assertTrue(catalogue.isActivatedVault(suite.vault));
        assertTrue(registry.isRegistered(suite.vault));
        assertEq(treasury.sourceOf(suite.rebate), suite.vault);

        _investStable(alice, 50e6, 0);
        assertGt(_shares(alice), 0, "founder factory depositor shares");
        _tradeStable(true, 1000000e6);
        _tradeStable(false, 1000000e6);
        vm.prank(keeper);
        StandardVault(payable(suite.vault)).syncFeesForDeposits();
        GovernanceFeeRebate rebate = GovernanceFeeRebate(suite.rebate);
        assertEq(StandardVault(payable(suite.vault)).commissionRate(), 1000);
        assertEq(rebate.NORMAL_BPS(), 1000);
        assertEq(rebate.MEMBER_BPS(), 800);
        assertGt(rebate.lotCount(), 0, "real collected fee lot");
        assertGt(rebate.reserved0() + rebate.reserved1(), 0, "funded member rebate from LP fees");
        assertGt(
            treasury.pendingRevenue(suite.vault, t0) + treasury.pendingRevenue(suite.vault, t1),
            0,
            "protocol commission reaches local Treasury"
        );

        uint256 treasuryUsdt = IERC20(t1).balanceOf(address(treasury));
        // The public conversion reward requires at least 100 times its
        // 0.50-USDC bounty in real USDC output. This separate Treasury-only
        // fixture funds useful conversion work, never depositor principal.
        deal(t1, address(treasury), treasuryUsdt + 60e6);
        uint256 keeperBefore = IERC20(t0).balanceOf(keeper);
        vm.prank(keeper);
        assertGt(treasury.convertFeesToUSDC(t1), 0, "Treasury conversion output");
        assertGt(IERC20(t0).balanceOf(keeper), keeperBefore, "keeper conversion bounty");

        vm.warp(block.timestamp + 4 hours + 1);
        vm.roll(block.number + 1);
        _freshStableFeeds();
        vm.prank(alice);
        StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(_shares(alice), 0);
    }

    function testFounderFactoryRejectsAlteredConfiguration() public {
        config.maxDepositUsdE8 += 1;
        vm.expectRevert();
        factory.start(config.instanceId, abi.encode(config), creationCodes[0], componentProofs[0]);
    }

    function testKnownDependenciesPermitAnotherRealPoolWithoutSafeSignature() public {
        _deploySuite();
        address firstVault=suite.vault;
        G.InstanceRequest memory first = _publishPoolDossier(G.Profile.STABLE);
        bytes32 identity = catalogue.externalAddressReview().identityOf(first);
        assertEq(registry.poolForIdentity(identity), firstVault);
        // A replacement can reuse reviewed dependencies once the old pool is empty and retired.
        StandardPause(suite.pause).closeForSafety(1, keccak256("retire empty fixture pool"));
        vm.prank(keeper);
        registry.governanceFinalizeRetired(firstVault);
        assertEq(registry.poolForIdentity(identity), address(0));
        assertFalse(registry.isCanonicalActive(firstVault));
        config.instanceId=keccak256("second pool, same approved dependencies");
        config.botOperator=address(0xB071); // An operational caller is not a trusted third-party service.
        uint256 secondPoolVote = _configurationReadyForExecution(G.Profile.STABLE,false);
        // The local clock crossed discussion, voting and the timelock while archive rounds stood still.
        vm.expectRevert(GovernanceTreasuryInstallationGuard.DossierReadUnavailable.selector);
        gov.execute(secondPoolVote);
        _freshStableFeeds();
        gov.execute(secondPoolVote);
        _deploySuite();
        assertTrue(firstVault!=suite.vault);
        assertTrue(registry.isRegistered(firstVault));
        assertTrue(registry.isRegistered(suite.vault));
        assertEq(registry.poolForIdentity(identity), suite.vault);
        assertEq(treasury.sourceOf(suite.rebate),suite.vault);
        assertEq(StandardVault(payable(suite.vault)).commissionRate(),1000);
        _investStable(alice,50e6,0);
        assertGt(_shares(alice),0);
        _tradeStable(true,1000000e6);_tradeStable(false,1000000e6);
        vm.prank(keeper);StandardVault(payable(suite.vault)).syncFeesForDeposits();
        assertGt(treasury.pendingRevenue(suite.vault,t0)+treasury.pendingRevenue(suite.vault,t1),0);
        vm.warp(block.timestamp+4 hours+1);vm.roll(block.number+1);_freshStableFeeds();
        vm.prank(alice);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(_shares(alice),0);
    }

    function testFounderFactorySafeRetainsIndefiniteDepositStop() public {
        _assertPersistentDepositProtection();
    }
}

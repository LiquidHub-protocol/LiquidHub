// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {NativeFeeRebateBase,StandardVault} from "./NativeFeeRebate.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {PoolExternalAddressReview} from "liquidhub-governance/PoolExternalAddressReview.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

contract NativePreapprovedDependenciesForkTest is NativeFeeRebateBase {
    function setUp()public{_setUpNative(G.Profile.EXPOSED);}

    function _preapproveDependencies()internal override returns(bool){
        assertEq(catalogue.configuration(keccak256(abi.encode(config))).length,0);
        PoolExternalAddressReview review=catalogue.externalAddressReview();
        vm.startPrank(founder);
        review.approveToken(block.chainid,config.token0);
        review.approveToken(block.chainid,config.token1);
        review.approveUsdOracle(block.chainid,config.token0,config.feed0,config.maxAge0,config.decimals0);
        review.approveUsdOracle(block.chainid,config.token1,config.feed1,config.maxAge1,config.decimals1);
        vm.stopPrank();
        return true;
    }

    function testPreapprovedRegistryThenCollectiveFactoryMintCommissionAndExit()public{
        assertFalse(gov.founderFactoryPhaseActive()); // Ordinary collective route, 100 seats.
        _deploySuite();_invest(alice);_assertNativeHooks();
        uint256 beforeUsdc=IERC20(USDC).balanceOf(address(treasury));_generateRealFees();
        assertEq(StandardVault(payable(suite.vault)).commissionRate(),1000);
        // These swaps pay their fees in settlement USDC: the commission is
        // already settled and does not enter the pending-conversion counter.
        assertGt(IERC20(USDC).balanceOf(address(treasury)),beforeUsdc);
        vm.warp(vm.getBlockTimestamp()+4 hours+1);vm.roll(block.number+1);
        vm.prank(alice);StandardVault(payable(suite.vault)).withdrawPercentage(100);
        (uint256 shares,,,,)=journal.holdings(alice,suite.vault);assertEq(shares,0);
    }
}

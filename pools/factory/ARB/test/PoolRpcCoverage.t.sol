// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";

contract PoolRpcCoverageTest is Test {
    ApprovedPoolFactory private factory;
    address private keeper = address(101);
    bytes private configuration;
    bytes32 private constant REPORT = keccak256("simulated public capabilities report");

    function setUp() public {
        factory = new ApprovedPoolFactory(address(this), address(this), IPoolCatalogue(address(this)));
        configuration = abi.encode(address(100), keeper, uint256(1 ether), keccak256("LIQUIDHUB_POOL_AUTHOR_V1"));
        vm.deal(keeper, 2 ether);
        vm.warp(1000);
    }

    function testOnlyDesignatedKeeperCanRecordQualifiedReport() public {
        vm.expectRevert(ApprovedPoolFactory.InvalidAuthorization.selector);
        factory.attestKeeper(configuration, "simulated public capabilities report", 3);
        vm.startPrank(keeper);
        vm.expectRevert(ApprovedPoolFactory.InvalidAuthorization.selector);
        factory.attestKeeper(configuration, "", 3);
        vm.expectRevert(ApprovedPoolFactory.InvalidAuthorization.selector);
        factory.attestKeeper(configuration, "simulated public capabilities report", 1);
        vm.expectRevert(ApprovedPoolFactory.InvalidAuthorization.selector);
        factory.attestKeeper(configuration, "simulated public capabilities report", 4);
        assertEq(factory.keeperObservation(keccak256(configuration), keeper, REPORT), 0);
        for (uint8 n = 2; n <= 3; ++n) {
            if (n == 2) {
                vm.expectEmit(true, false, false, true, address(factory));
                emit ApprovedPoolFactory.PublicRpcReport(REPORT, "simulated public capabilities report");
            }
            vm.expectEmit(true, true, false, true, address(factory));
            emit ApprovedPoolFactory.PoolRpcCoverageAttested(keccak256(configuration), REPORT, n);
            factory.attestKeeper(configuration, "simulated public capabilities report", n);
            assertEq(factory.rpcReportBlock(REPORT), block.number);
            assertEq(factory.keeperObservation(keccak256(configuration), keeper, REPORT), block.timestamp);
        }
        assertEq(factory.keeperObservation(keccak256("another dossier"), keeper, REPORT), 0);
        bytes32 other = keccak256("a different report for the same configuration");
        vm.warp(block.timestamp + 1 days);
        factory.attestKeeper(configuration, "a different report for the same configuration", 2);
        assertEq(factory.keeperObservation(keccak256(configuration), keeper, other), block.timestamp);
        assertEq(factory.keeperObservation(keccak256(configuration), keeper, REPORT), block.timestamp - 1 days);
        vm.stopPrank();
    }
}

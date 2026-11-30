// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DeployTechnicalGovernance} from "../script/DeployTechnicalGovernance.s.sol";

contract DeploymentRolePreflightTest is Test {
    function testGovernorScriptRejectsSplitRolesBeforeBroadcast() public {
        vm.setEnv("CHAINID", vm.toString(block.chainid));
        vm.setEnv("FOUNDER_SAFE_ADDRESS", vm.toString(address(0xF001)));
        vm.setEnv("SAFE_ADDRESS", vm.toString(address(0xF002)));
        vm.setEnv("FOUNDER_GOVERNANCE_WALLET", vm.toString(address(0xF003)));
        DeployTechnicalGovernance deployment = new DeployTechnicalGovernance();
        vm.expectRevert(bytes("Governance Safe must match pool SAFE_ADDRESS"));
        deployment.run();
        vm.setEnv("SAFE_ADDRESS", vm.toString(address(0xF001)));
        vm.setEnv("FOUNDER_GOVERNANCE_WALLET", vm.toString(address(0xF001)));
        vm.expectRevert(bytes("Separate founder voting wallet required"));
        deployment.run();
    }
}

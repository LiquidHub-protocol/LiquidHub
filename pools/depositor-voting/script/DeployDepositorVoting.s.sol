// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {DeploymentScript} from "./DeploymentScript.sol";
import "forge-std/console2.sol";
import "../src/DepositorVoting.sol";

/// @notice Deploy once per chain, after its canonical registry and before its first pool.
/// This script is not run by tests or by the CLI. Broadcasting is an explicit operator action.
contract DeployDepositorVoting is DeploymentScript {
    function run() external returns (DepositorVoting voting) {
        uint256 expectedChain = vm.envUint("CHAINID");
        address registry = vm.envAddress("REGISTRY_ADDRESS");
        require(block.chainid == expectedChain, "CHAINID mismatch");
        require(registry.code.length != 0, "Registry has no code");
        require(vm.envOr("DEPOSITOR_VOTING_ADDRESS", address(0)) == address(0), "Voting already configured");
        _startDeploymentBroadcast();
        voting = new DepositorVoting(registry);
        vm.stopBroadcast();
        require(address(voting.registry()) == registry && voting.interfaceVersion() == 1, "Voting identity mismatch");
        console2.log("DepositorVoting:", address(voting));
        console2.log("Registry:", registry);
        console2.log("Chain ID:", expectedChain);
    }
}

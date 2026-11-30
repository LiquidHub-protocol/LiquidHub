// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {DeploymentScript} from "./DeploymentScript.sol";
import "forge-std/console2.sol";
import "../src/LiquidHubVaultRegistry.sol";

contract DeployRegistry is DeploymentScript {
    function run() external returns (LiquidHubVaultRegistry registry) {
        uint256 expectedChainId = vm.envUint("CHAINID");
        address registryOwner = vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS");
        address configuredOwner = vm.envOr("REGISTRY_OWNER", registryOwner);
        string memory existingRegistryValue = vm.envOr("REGISTRY_ADDRESS", string(""));
        address existingRegistry =
            bytes(existingRegistryValue).length == 0 ? address(0) : vm.parseAddress(existingRegistryValue);

        require(block.chainid == expectedChainId, "CHAINID mismatch");
        require(registryOwner != address(0), "Governor is zero");
        require(configuredOwner == registryOwner, "Registry owner must be Governor");
        require(existingRegistry == address(0), "REGISTRY_ADDRESS already set");
        require(registryOwner.code.length > 0, "Deploy Governor before Registry");

        _startDeploymentBroadcast();
        registry = new LiquidHubVaultRegistry(registryOwner);
        vm.stopBroadcast();

        require(registry.owner() == registryOwner, "Registry owner mismatch");
        require(registry.deploymentChainId() == expectedChainId, "Registry chain mismatch");
        require(registry.pendingOwner() == address(0), "Unexpected pending owner");

        console2.log("LiquidHubVaultRegistry deployed at:", address(registry));
        console2.log("Registry owner:", registryOwner);
        console2.log("Chain ID:", expectedChainId);
        console2.log("Set REGISTRY_ADDRESS=%s", address(registry));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";

/// @dev Script-only signer adapter; never deployed or linked into protocol contracts.
/// wallet-deploy.js sets DEPLOYMENT_WALLET_ADDRESS and removes local signing secrets.
/// The legacy private-key branch preserves the existing admin deployment tooling.
abstract contract DeploymentScript is Script {
    function _deploymentSender() internal view returns (address) {
        address wallet = vm.envOr("DEPLOYMENT_WALLET_ADDRESS", address(0));
        if (wallet != address(0)) return wallet;
        return vm.addr(vm.envUint("PRIVATE_KEY"));
    }

    function _startDeploymentBroadcast() internal {
        address wallet = vm.envOr("DEPLOYMENT_WALLET_ADDRESS", address(0));
        if (wallet != address(0)) vm.startBroadcast(wallet);
        else vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
    }
}

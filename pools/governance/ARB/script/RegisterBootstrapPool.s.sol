// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";

contract RegisterBootstrapPool is Script {
    function run() external {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        uint256 profile = vm.envUint("FACTORY_PROFILE");
        require(profile <= 2, "Profile");
        vm.startBroadcast();
        TechnicalGovernance(vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS"))
            .registerBootstrapVault(
                vm.envAddress("VAULT_ADDRESS"),
                vm.envAddress("RANGE_STRATEGY_ENGINE_ADDRESS"),
                vm.envOr("AAVE_HEDGE_MANAGER_ADDRESS", vm.envOr("HEDGE_MANAGER_ADDRESS", address(0))),
                vm.envBytes32("BOOTSTRAP_MODEL_ID"),
                uint8(profile),
                bytes32("UNISWAP_V3"),
                1
            );
        vm.stopBroadcast();
    }
}

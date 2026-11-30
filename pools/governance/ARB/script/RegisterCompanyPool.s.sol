// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";

/// @notice Prepare/execute only with the founding company's wallet or Safe.
/// CLI contract_commands.js company/register exports calldata for a Safe batch.
contract RegisterCompanyPool is Script {
    function run() external {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        uint256 profile = vm.envUint("FACTORY_PROFILE");
        require(profile <= 2, "Profile");
        bytes memory protocol = bytes(vm.envOr("POOL_PROTOCOL_ID", string("UNISWAP_V3")));
        require(protocol.length > 0 && protocol.length <= 32, "Protocol identifier");
        vm.startBroadcast();
        TechnicalGovernance(vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS"))
            .registerCompanyPool(
                vm.envAddress("VAULT_ADDRESS"),
                vm.envAddress("RANGE_STRATEGY_ENGINE_ADDRESS"),
                vm.envOr("AAVE_HEDGE_MANAGER_ADDRESS", vm.envOr("HEDGE_MANAGER_ADDRESS", address(0))),
                vm.envBytes32("BOOTSTRAP_MODEL_ID"),
                uint8(profile),
                bytes32(protocol),
                uint32(vm.envOr("POOL_INTERFACE_VERSION", uint256(1)))
            );
        vm.stopBroadcast();
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceChainGateway} from "../src/GovernanceChainGateway.sol";

contract DeployGovernanceChainGateway is Script {
    event GatewayDeployed(address gateway);

    function run() external returns (GovernanceChainGateway gateway) {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        TechnicalGovernance g = TechnicalGovernance(vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS"));
        require(
            !g.installationSealed() && address(g.registry()) == vm.envAddress("VAULT_REGISTRY_ADDRESS"),
            "Configure governance registry first"
        );
        vm.startBroadcast();
        gateway = new GovernanceChainGateway(address(g), address(g.catalogue()), address(g.registry()));
        g.configureChainGateway(address(gateway));
        vm.stopBroadcast();
        emit GatewayDeployed(address(gateway));
    }
}

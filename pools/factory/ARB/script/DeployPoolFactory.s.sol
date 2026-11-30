// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";

contract DeployPoolFactory is Script {
    event FactoryDeployed(address factory);

    function run() external returns (ApprovedPoolFactory factory) {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        vm.startBroadcast();
        factory = new ApprovedPoolFactory(
            vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS"),
            vm.envAddress("FOUNDER_SAFE_ADDRESS"),
            IPoolCatalogue(vm.envAddress("POOL_CATALOGUE_ADDRESS"))
        );
        vm.stopBroadcast();
        emit FactoryDeployed(address(factory));
    }
}

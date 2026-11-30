// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {GovernanceRemoteIncidentEmitter} from "../src/GovernanceRemoteIncidentEmitter.sol";
import {IGovernanceCCIPRouter} from "../src/GovernanceChainReceiver.sol";

/// @notice Future Base incident relay. It is intentionally absent from the
/// three-pool Arbitrum bootstrap; deploying it does not enable Base pools.
contract DeployGovernanceRemoteIncidentEmitter is Script {
    event EmitterDeployed(address indexed emitter, address indexed objectiveSafety);

    function run() external returns (GovernanceRemoteIncidentEmitter emitter) {
        require(block.chainid == 8453 && vm.envUint("CHAINID") == 8453, "Base only");
        address safe = vm.envAddress("FOUNDER_SAFE_ADDRESS");
        address safety = vm.envAddress("BASE_OBJECTIVE_SAFETY_ADDRESS");
        require(safe.code.length != 0 && safety.code.length != 0, "Missing source bindings");
        require(IGovernanceCCIPRouter(0x881e3A65B4d4a04dD529061dd0071cf975F58bCD)
            .isChainSupported(4949039107694359620), "Unsupported Base-Arbitrum lane");
        vm.startBroadcast();
        emitter = new GovernanceRemoteIncidentEmitter(safe, safety);
        vm.stopBroadcast();
        emit EmitterDeployed(address(emitter), safety);
    }
}

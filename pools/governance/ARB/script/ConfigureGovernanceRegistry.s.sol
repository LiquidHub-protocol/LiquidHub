// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {IGovernanceLifecycleRegistry, IGovernanceBountyRecipient} from "../src/interfaces/IGovernanceIntegration.sol";

contract ConfigureGovernanceRegistry is Script {
    function run() external {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        TechnicalGovernance g = TechnicalGovernance(vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS"));
        address registry = vm.envAddress("VAULT_REGISTRY_ADDRESS");
        (bool ok, bytes memory owner) = registry.staticcall(abi.encodeWithSignature("owner()"));
        require(
            ok && owner.length == 32 && abi.decode(owner, (address)) == address(g),
            "Registry must be owned by governance"
        );
        vm.startBroadcast();
        g.configureProtocol(
            IGovernanceLifecycleRegistry(registry),
            vm.envAddress("DEPOSITOR_VOTING_ADDRESS"),
            IGovernanceBountyRecipient(vm.envAddress("TREASURY_ADDRESS"))
        );
        vm.stopBroadcast();
    }
}

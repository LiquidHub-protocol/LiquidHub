// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {GovernanceChainGateway} from "../src/GovernanceChainGateway.sol";
import {GovernanceChainReceiver, IGovernanceCCIPRouter} from "../src/GovernanceChainReceiver.sol";

/// @notice Deploys an immutable Arbitrum receiver after the remote command
/// endpoint and incident emitter are received. Deployment alone grants it no
/// authority over any pool.
contract DeployGovernanceChainReceiver is Script {
    event ReceiverDeployed(address indexed receiver, uint256 indexed remoteChainId, uint64 remoteSelector);

    function run() external returns (GovernanceChainReceiver receiver) {
        require(block.chainid == 42161 && vm.envUint("CHAINID") == 42161, "Arbitrum only");
        address gateway = vm.envAddress("GOVERNANCE_GATEWAY_ADDRESS");
        address router = vm.envAddress("CCIP_ARBITRUM_ROUTER");
        address endpoint = vm.envAddress("REMOTE_GOVERNANCE_ENDPOINT");
        address incidentEmitter = vm.envAddress("REMOTE_INCIDENT_EMITTER");
        uint256 chain = vm.envUint("REMOTE_CHAIN_ID");
        uint256 selectorValue = vm.envUint("REMOTE_CCIP_SELECTOR");
        require(selectorValue <= type(uint64).max, "Selector out of range");
        uint64 selector = uint64(selectorValue);
        require(gateway.code.length != 0 && GovernanceChainGateway(gateway).governance().code.length != 0,
            "Gateway missing");
        require(router == 0x141fa059441E0ca23ce184B6A78bafD2A517DdE8 && router.code.length != 0
            && IGovernanceCCIPRouter(router).isChainSupported(selector),
            "Unsupported CCIP lane");
        require(endpoint != address(0) && incidentEmitter != address(0) && selector != 0 && chain != 42161,
            "Remote binding missing");
        if (chain == 8453) require(selector == 15971525489660198786, "Base selector mismatch");
        vm.startBroadcast();
        receiver = new GovernanceChainReceiver(gateway, router, chain, selector, endpoint, incidentEmitter);
        vm.stopBroadcast();
        emit ReceiverDeployed(address(receiver), chain, selector);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script}from "forge-std/Script.sol";
import {GovernanceCommandJournal,ICommandCatalogue}from "../src/multichain/GovernanceCommandJournal.sol";
import {GovernanceChainGateway}from "../src/GovernanceChainGateway.sol";
contract DeployGovernanceCommandJournal is Script{
    event CommandJournalPrepared(address journal);
    function run()external returns(GovernanceCommandJournal journal){
        require(block.chainid==42161&&block.chainid==vm.envUint("CHAINID"));
        vm.startBroadcast();journal=new GovernanceCommandJournal(GovernanceChainGateway(vm.envAddress("GOVERNANCE_CHAIN_GATEWAY_ADDRESS")),
            ICommandCatalogue(vm.envAddress("POOL_CATALOGUE_ADDRESS")));vm.stopBroadcast();emit CommandJournalPrepared(address(journal));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {GovernanceAdmissionRegistry} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
/// @notice Final bootstrap transaction, after the native Treasury Safe batch
/// and permanent extension ports. No new contract is created by this script.
contract SealPublicAdmissions is Script {
    function run()external{
        require(block.chainid==vm.envUint("CHAINID"),"CHAINID mismatch");
        GovernanceAdmissionRegistry a=GovernanceAdmissionRegistry(vm.envAddress("GOVERNANCE_ADMISSION_REGISTRY"));
        require(a.constitution()!=0&&!a.installationSealed(),"Unconfigured or already sealed constitution");
        require(address(a.extensions()).code.length!=0&&address(a.networkAdmissions()).code.length!=0,"Permanent ports missing");
        (address companySafe,address treasury,,,)=a.chains(block.chainid);
        require(companySafe==vm.envAddress("FOUNDER_SAFE_ADDRESS")&&treasury==vm.envAddress("TREASURY_ADDRESS"),"Receive the native company Safe first");
        vm.startBroadcast();a.seal();vm.stopBroadcast();
    }
}

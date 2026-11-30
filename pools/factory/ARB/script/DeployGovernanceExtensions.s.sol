// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script}from "forge-std/Script.sol";
import {GovernanceAdmissionRegistry}from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {GovernanceExtensionRegistry}from "liquidhub-governance/GovernanceExtensionRegistry.sol";
import {ReceivedCodeIdentity}from "liquidhub-governance/ReceivedCodeIdentity.sol";
import {UniswapV3SuiteValidator}from "../src/UniswapV3SuiteValidator.sol";
/// @notice Initial fixed execution/code-identity ports; no pool is installed.
contract DeployGovernanceExtensions is Script {
    event ExecutionExtensionsPrepared(address extensions,address codeIdentity,address treasuryInstallationGuard);
    function run()external returns(GovernanceExtensionRegistry extensions){
        require(block.chainid==vm.envUint("CHAINID"));
        GovernanceAdmissionRegistry a=GovernanceAdmissionRegistry(vm.envAddress("GOVERNANCE_ADMISSION_REGISTRY"));
        ReceivedCodeIdentity identity=ReceivedCodeIdentity(vm.envAddress("GOVERNANCE_CODE_IDENTITY_ADDRESS"));
        UniswapV3SuiteValidator v=UniswapV3SuiteValidator(vm.envAddress("POOL_VALIDATOR_ADDRESS"));
        require(!a.installationSealed()&&identity.constitution()!=0);
        vm.startBroadcast();
        extensions=new GovernanceExtensionRegistry(address(a));
        extensions.configureCodeIdentity(identity);extensions.configureResources(v.approvedAaveProvider(),v.approvedAavePool(),v.approvedVenuesHash());
        a.configureExtensions(extensions);vm.stopBroadcast();
        emit ExecutionExtensionsPrepared(address(extensions),address(identity),address(a.treasuryInstallationGuard()));
    }
}

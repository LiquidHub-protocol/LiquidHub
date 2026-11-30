// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script}from "forge-std/Script.sol";
import {GovernanceAdmissionRegistry,IRemoteNetworkAdmissions}from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {CanonicalComponentDeployer}from "liquidhub-governance/multichain/CanonicalComponentDeployer.sol";
import {GovernanceMultichainFactory}from "liquidhub-governance/multichain/GovernanceMultichainFactory.sol";
import {ReceivedCodeIdentity}from "liquidhub-governance/ReceivedCodeIdentity.sol";
import {GovernanceNetworkAdmissions,RemoteMirrorDeployer}from "../src/remote/GovernanceNetworkAdmissions.sol";
import {CompanyRemoteFamilyPolicy}from "../src/remote/CompanyRemoteFamilyPolicy.sol";
contract DeployNetworkAdmissions is Script {
    event NetworkAdmissionPorts(address networkAdmissions,address canonicalComponents,address componentProof,address mirrorDeployer);
    function run()external returns(GovernanceNetworkAdmissions module){
        require(block.chainid==vm.envUint("CHAINID"));
        GovernanceAdmissionRegistry a=GovernanceAdmissionRegistry(vm.envAddress("GOVERNANCE_ADMISSION_REGISTRY"));
        require(!a.installationSealed()&&address(a.networkAdmissions())==address(0));
        string memory genesis=vm.envString("GOVERNANCE_EXTENSION_GENESIS_FILE");
        bytes32 root=vm.parseJsonBytes32(vm.readFile(genesis),".creationRoot");require(root!=0);
        vm.startBroadcast();CanonicalComponentDeployer components=new CanonicalComponentDeployer(root);
        GovernanceMultichainFactory factory=GovernanceMultichainFactory(vm.envAddress("GOVERNANCE_MULTICHAIN_FACTORY_ADDRESS"));
        bytes32 home=vm.envBytes32("GOVERNANCE_NETWORK_ID");
        CompanyRemoteFamilyPolicy policy=new CompanyRemoteFamilyPolicy(address(a),root,factory.finality(),home);
        RemoteMirrorDeployer mirrors=new RemoteMirrorDeployer(a.bootstrap(),address(a),policy);
        module=new GovernanceNetworkAdmissions(a,factory,components,
            ReceivedCodeIdentity(vm.envAddress("GOVERNANCE_CODE_IDENTITY_ADDRESS")),vm.envAddress("GOVERNANCE_MULTICHAIN_HUB_ADDRESS"),
            vm.envAddress("GOVERNANCE_COMMAND_JOURNAL_ADDRESS"),vm.envAddress("GOVERNANCE_CHECKPOINT_JOURNAL_ADDRESS"),home,mirrors);
        mirrors.configureOwner(address(module));
        a.configureNetworkAdmissions(IRemoteNetworkAdmissions(address(module)));vm.stopBroadcast();
        require(module.policyBook().parent()==address(module)
            &&address(module.policyBook().poolConfigurationVerifier())==address(mirrors.companyPolicy()),"Network policy bindings");
        emit NetworkAdmissionPorts(address(module),address(components),address(module.componentProof()),address(module.mirrorDeployer()));
    }
}

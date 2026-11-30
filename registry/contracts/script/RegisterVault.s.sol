// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {DeploymentScript} from "./DeploymentScript.sol";
import "../src/LiquidHubVaultRegistry.sol";
interface IGovernorBootstrapRegistration {
    function bootstrap() external view returns(address);
    function registry() external view returns(address);
    function registerBootstrapVault(address,address,address,bytes32,uint8,bytes32,uint32) external;
}
/// @notice Initial installation only. All registration goes through Governor, never a direct Registry owner bypass.
contract RegisterVault is DeploymentScript {
    function run() external {
        address deploymentSender = _deploymentSender();
        require(block.chainid==vm.envUint("CHAINID"),"CHAINID mismatch");
        address registryAddress=vm.envAddress("REGISTRY_ADDRESS");
        address vault=vm.envAddress("VAULT_ADDRESS");
        address governorAddress=vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS");
        IGovernorBootstrapRegistration governor=IGovernorBootstrapRegistration(governorAddress);
        LiquidHubVaultRegistry registry=LiquidHubVaultRegistry(registryAddress);
        require(registry.owner()==governorAddress&&governor.registry()==registryAddress,"Registry/Governor binding mismatch");
        require(governor.bootstrap()==deploymentSender,"Use the Governor bootstrap installer");
        require(!registry.isRegistered(vault),"Already registered");
        bytes32 model=vm.envBytes32("BOOTSTRAP_MODEL_ID");require(model!=bytes32(0),"Model required");
        string memory profileName=vm.envString("STRATEGY_PROFILE");bytes32 p=keccak256(bytes(profileName));uint8 profile;
        if(p==keccak256("DELTA_NEUTRAL"))profile=1;
        else if(p==keccak256("STABLE"))profile=2;
        else require(p==keccak256("EXPOSED"),"Unknown strategy profile");
        address hedge=profile==1?vm.envAddress("AAVE_HEDGE_MANAGER_ADDRESS"):address(0);
        _startDeploymentBroadcast();
        governor.registerBootstrapVault(vault,vm.envAddress("RANGE_STRATEGY_ENGINE_ADDRESS"),hedge,model,profile,bytes32("UNISWAP_V3"),1);
        vm.stopBroadcast();
        require(registry.isRegistered(vault),"Registration failed");
    }
}

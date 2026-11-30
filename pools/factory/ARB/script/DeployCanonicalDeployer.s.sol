// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {CanonicalSuiteDeployer, ICanonicalAdmissionRegistry} from "../src/CanonicalSuiteDeployer.sol";
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";
import {UniswapV3SuiteValidator} from "../src/UniswapV3SuiteValidator.sol";
import {PoolCatalogue} from "liquidhub-governance/PoolCatalogue.sol";
interface IConfiguredLocalRegistry { function registry() external view returns(address); }

/// @dev This deployer pins the two actual compiled constructor prefixes. A
/// governance dossier cannot replace them with two mutually agreeing fakes.
contract DeployCanonicalDeployer is Script {
    event CanonicalDeployerPrepared(address deployer,address admissions,bytes32 factoryPrefix,bytes32 validatorPrefix);
    function run() external returns(CanonicalSuiteDeployer deployer){
        require(block.chainid==vm.envUint("CHAINID"),"CHAINID mismatch");
        PoolCatalogue catalogue=PoolCatalogue(vm.envAddress("POOL_CATALOGUE_ADDRESS"));
        address admissions=address(catalogue.admissionRegistry());
        bytes32 factory=keccak256(type(ApprovedPoolFactory).creationCode);
        bytes32 validator=keccak256(type(UniswapV3SuiteValidator).creationCode);
        vm.startBroadcast();
        deployer=new CanonicalSuiteDeployer(ICanonicalAdmissionRegistry(admissions),factory,validator,
            IConfiguredLocalRegistry(catalogue.governance()).registry());
        vm.stopBroadcast();
        emit CanonicalDeployerPrepared(address(deployer),admissions,factory,validator);
    }
}

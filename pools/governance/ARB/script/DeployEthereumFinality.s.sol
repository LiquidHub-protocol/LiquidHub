// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {EthereumFinalityOracle} from "../src/multichain/EthereumFinalityOracle.sol";
import {RollupStateOracle} from "../src/multichain/RollupStateOracle.sol";

/// @notice Deploy on Ethereum when preparing the first remote chain. This does
/// not deploy a remote pool or receiver and is never run by a simulation test.
contract DeployEthereumFinality is Script {
    address private constant RECEIVED_CREATE2_FACTORY=0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes private constant CREATE2_RUNTIME=hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";
    event EthereumFinalityContracts(address ethereumFinality, address rollupObserver, address stateVerifier);

    function run() external returns (RollupStateOracle observer) {
        require(block.chainid == 1, "Ethereum mainnet only");
        address router = vm.envAddress("GOVERNANCE_ETHEREUM_CCIP_ROUTER");
        require(router.code.length != 0, "router code required");
        require(RECEIVED_CREATE2_FACTORY.codehash==keccak256(CREATE2_RUNTIME),"Unreceived deterministic deployer");
        bytes memory finalityInit=type(EthereumFinalityOracle).creationCode;
        bytes32 finalitySalt=keccak256("LIQUIDHUB_ETHEREUM_FINALITY_V1");
        address expectedFinality=_predict(finalityInit,finalitySalt);
        bytes memory observerInit=bytes.concat(type(RollupStateOracle).creationCode,abi.encode(expectedFinality,router));
        bytes32 observerSalt=keccak256("LIQUIDHUB_ROLLUP_OBSERVER_V1");
        require(_predict(observerInit,observerSalt)==vm.envAddress("GOVERNANCE_ETHEREUM_STATE_ORACLE"),"Observer differs from the first Arbitrum constitution");
        vm.startBroadcast();
        EthereumFinalityOracle finality=EthereumFinalityOracle(_deploy(finalityInit,finalitySalt));
        observer=RollupStateOracle(_deploy(observerInit,observerSalt));
        vm.stopBroadcast();
        emit EthereumFinalityContracts(address(finality), address(observer), address(observer.verifier()));
    }
    function _deploy(bytes memory init,bytes32 salt)private returns(address target){
        target=_predict(init,salt);
        if(target.code.length!=0)return target;
        (bool ok,)=RECEIVED_CREATE2_FACTORY.call(bytes.concat(salt,init));require(ok&&target.code.length!=0,"Deterministic construction failed");
    }
    function _predict(bytes memory init,bytes32 salt)private pure returns(address){return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff",RECEIVED_CREATE2_FACTORY,salt,keccak256(init))))));}
}

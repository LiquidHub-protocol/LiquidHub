// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {MerkleProof}from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";
/// @notice Public deterministic construction with genesis-pinned constructor
/// prefixes. The immutable root is identical across the received EVM family.
/// There is no installer/owner, arbitrary call, root setter or upgrade port.
contract CanonicalComponentDeployer {
    mapping(bytes32=>bytes32)public commitments; // Proof ABI: slot zero.
    bytes32 public immutable creationRoot;
    error InvalidCode();
    event ComponentCreated(bytes32 indexed role,address indexed component,bytes32 prefixHash,bytes32 argumentsHash,bytes32 salt);
    constructor(bytes32 root){require(root!=0);creationRoot=root;}
    function commitmentKey(address component)public pure returns(bytes32){return bytes32(uint256(uint160(component)));}
    function commitment(bytes32 role,address component,bytes32 prefixHash,bytes32 argumentsHash)public pure returns(bytes32){
        return keccak256(abi.encode(role,component,prefixHash,argumentsHash));
    }
    function deploy(bytes32 role,bytes calldata creationCode,bytes calldata arguments,bytes32 salt,bytes32[]calldata proof)external returns(address component){
        return _deploy(role,creationCode,arguments,salt,proof);
    }
    function _deploy(bytes32 role,bytes calldata creationCode,bytes calldata arguments,bytes32 salt,bytes32[]calldata proof)private returns(address component){
        bytes32 prefixHash=keccak256(creationCode);bytes32 argsHash=keccak256(arguments);
        if(role==0||creationCode.length==0||creationCode.length+arguments.length>49152
            ||!MerkleProof.verifyCalldata(proof,creationRoot,keccak256(abi.encode(role,prefixHash))))revert InvalidCode();
        bytes memory initCode=bytes.concat(creationCode,arguments);bytes32 id=keccak256(abi.encode(role,argsHash,salt));
        component=address(uint160(uint256(keccak256(abi.encodePacked(hex"ff",address(this),id,keccak256(initCode))))));
        bytes32 key=commitmentKey(component);bytes32 value=commitment(role,component,prefixHash,argsHash);
        if(commitments[key]!=0){if(commitments[key]!=value||component.code.length==0)revert InvalidCode();return component;}
        address made;assembly("memory-safe"){made:=create2(0,add(initCode,32),mload(initCode),id)}
        if(made!=component||made.code.length==0)revert InvalidCode();
        commitments[key]=value;emit ComponentCreated(role,component,prefixHash,argsHash,salt);
    }
    function handoffKey(address component)public pure returns(bytes32){return keccak256(abi.encode("HANDOFF_V1",component));}
    /// @notice Only the current caller receives initial ownership, and the
    /// namespace commits that caller and the economic Safe. A front runner can
    /// prepare the deployment, never redirect its later typed handoff.
    function deployTreasury(bytes calldata prefix,bytes calldata arguments,bytes32 salt,bytes32[]calldata proof,address companySafe)
        external returns(address component){
        if(companySafe==address(0))revert InvalidCode();
        component=_deploy(bytes32("TREASURY"),prefix,arguments,keccak256(abi.encode("TREASURY",msg.sender,companySafe,salt)),proof);
        bytes32 key=handoffKey(component);bytes32 value=keccak256(abi.encode("TREASURY",msg.sender,companySafe));
        if(commitments[key]!=0){if(commitments[key]!=value)revert InvalidCode();return component;}
        commitments[key]=value;
        _call(component,abi.encodeWithSignature("setCompany(address)",companySafe));
        _call(component,abi.encodeWithSignature("setRescueSafe(address)",companySafe));
        _call(component,abi.encodeWithSignature("transferOwnership(address)",msg.sender));
    }
    function deploySuiteComponent(bytes calldata prefix,bytes calldata arguments,bytes32 salt,bytes32[]calldata proof,
        bool validator,bytes32 protocol,address dependencyRegistry)external returns(address component){
        if(protocol==0||(validator&&dependencyRegistry.code.length==0))revert InvalidCode();
        bytes32 role=validator?bytes32("V3_VALIDATOR"):bytes32("V3_FACTORY");
        component=_deploy(role,prefix,arguments,keccak256(abi.encode(role,msg.sender,protocol,dependencyRegistry,salt)),proof);
        bytes32 key=handoffKey(component);bytes32 value=keccak256(abi.encode(role,msg.sender,protocol,dependencyRegistry));
        if(commitments[key]!=0){if(commitments[key]!=value)revert InvalidCode();return component;}
        commitments[key]=value;
        _call(component,abi.encodeWithSignature("configureProtocol(bytes32)",protocol));
        if(validator)_call(component,abi.encodeWithSignature("configureDependencyRegistry(address)",dependencyRegistry));
    }
    function _call(address component,bytes memory data)private{
        (bool ok,bytes memory reason)=component.call(data);
        if(!ok){assembly("memory-safe"){revert(add(reason,32),mload(reason))}}
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {UniswapV3MarketRisk} from "./UniswapV3MarketRisk.sol";

interface ICanonicalAdmissionRegistry {
    function recordCanonicalDeployment(address deployed, bool validator) external;
}

/// @notice Public CREATE2 with immutable constructor-code roots. In particular,
/// a candidate cannot pass a fake factory and a matching fake validator as an
/// independent security check. Constructor data remains visible in the dossier.
contract CanonicalSuiteDeployer {
    ICanonicalAdmissionRegistry public immutable registry;
    bytes32 public immutable factoryCreationHash;
    bytes32 public immutable validatorCreationHash;
    UniswapV3MarketRisk public immutable marketRisk;
    mapping(bytes32 => address) public deployments;
    error InvalidCode();
    event CanonicalDeployment(bytes32 indexed id, address indexed deployed, bool validator, bytes32 argumentsHash);

    constructor(ICanonicalAdmissionRegistry registry_, bytes32 factoryHash, bytes32 validatorHash, address vaultRegistry) {
        require(address(registry_).code.length != 0 && factoryHash != 0 && validatorHash != 0);
        registry = registry_;
        factoryCreationHash = factoryHash;
        validatorCreationHash = validatorHash;
        marketRisk = new UniswapV3MarketRisk(vaultRegistry);
    }

    function deploy(bytes calldata creationCode, bytes calldata arguments, bytes32 salt, bool validator)
        external returns (address deployed)
    {
        return _deploy(creationCode,arguments,salt,validator,bytes32("UNISWAP_V3"));
    }
    function deployForProtocol(bytes calldata creationCode,bytes calldata arguments,bytes32 salt,bool validator,bytes32 protocol)
        external returns(address deployed){
        if(protocol==0)revert InvalidCode();
        return _deploy(creationCode,arguments,salt,validator,protocol);
    }
    function _deploy(bytes calldata creationCode,bytes calldata arguments,bytes32 salt,bool validator,bytes32 protocol)
        private returns(address deployed){
        if (keccak256(creationCode) != (validator ? validatorCreationHash : factoryCreationHash)
            || creationCode.length + arguments.length > 49152) revert InvalidCode();
        bytes32 id = protocol==bytes32("UNISWAP_V3")?keccak256(abi.encode(validator,salt,keccak256(arguments)))
            :keccak256(abi.encode(validator,salt,keccak256(arguments),protocol));
        deployed = deployments[id];
        if (deployed != address(0)) return deployed;
        bytes memory initCode = bytes.concat(creationCode, arguments);
        assembly ("memory-safe") { deployed := create2(0, add(initCode, 32), mload(initCode), id) }
        if (deployed.code.length == 0) revert InvalidCode();
        deployments[id] = deployed;
        (bool configured,)=deployed.call(abi.encodeWithSignature("configureProtocol(bytes32)",protocol));
        if(!configured)revert InvalidCode();
        if (validator) {
            (bool ok,) = deployed.call(abi.encodeWithSignature("configureDependencyRegistry(address)", address(registry)));
            if (!ok) revert InvalidCode();
        }
        registry.recordCanonicalDeployment(deployed, validator);
        emit CanonicalDeployment(id, deployed, validator, keccak256(arguments));
    }
}

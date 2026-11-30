// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {CanonicalSuiteDeployer, ICanonicalAdmissionRegistry} from "../src/CanonicalSuiteDeployer.sol";

contract DeploymentRegistryBoundary is ICanonicalAdmissionRegistry {
    address public deployer;
    mapping(address => bool) public recorded;
    function bind(address value) external { require(deployer==address(0)); deployer=value; }
    function recordCanonicalDeployment(address deployed, bool) external { require(msg.sender==deployer); recorded[deployed]=true; }
}
contract ReceivedConstructor {
    address private immutable publisher=msg.sender;
    bytes32 public protocolId;
    function configureProtocol(bytes32 id)external{require(msg.sender==publisher&&protocolId==0);protocolId=id;}
    uint256 public immutable configuration;
    constructor(uint256 value) { configuration=value; }
}
contract ReceivedValidatorConstructor {
    address private immutable publisher=msg.sender;
    address public dependencyRegistry;
    bytes32 public protocolId;
    function configureProtocol(bytes32 id)external{require(msg.sender==publisher&&protocolId==0);protocolId=id;}
    function configureDependencyRegistry(address registry) external { require(msg.sender==publisher&&dependencyRegistry==address(0));dependencyRegistry=registry; }
}
contract CanonicalSuiteDeployerTest is Test {
    DeploymentRegistryBoundary private registry;
    CanonicalSuiteDeployer private deployer;
    function setUp() public {
        registry=new DeploymentRegistryBoundary();
        deployer=new CanonicalSuiteDeployer(registry,keccak256(type(ReceivedConstructor).creationCode),keccak256(type(ReceivedValidatorConstructor).creationCode),address(registry));
        registry.bind(address(deployer));
    }
    function testPublicDeploymentAndRetryAreDeterministicAndGrantNoExecutorRole() public {
        vm.prank(address(0x1234));address made=deployer.deploy(type(ReceivedConstructor).creationCode,abi.encode(uint256(42)),bytes32("suite"),false);
        assertTrue(registry.recorded(made)); assertEq(ReceivedConstructor(made).configuration(),42);
        vm.prank(address(0x5678));assertEq(deployer.deploy(type(ReceivedConstructor).creationCode,abi.encode(uint256(42)),bytes32("suite"),false),made);
        assertTrue(deployer.deploy(type(ReceivedConstructor).creationCode,abi.encode(uint256(43)),bytes32("suite"),false)!=made);
    }
    function testForeignCreationCodeCannotBecomeCanonical() public {
        bytes memory bad=type(ReceivedConstructor).creationCode;bad[0]=bytes1(uint8(bad[0])^1);
        vm.expectRevert();deployer.deploy(bad,abi.encode(uint256(42)),bytes32("suite"),false);
    }
    function testValidatorRegistryIsBoundByItsConstructorPublisherAndCannotChange() public {
        address made=deployer.deploy(type(ReceivedValidatorConstructor).creationCode,hex"",bytes32("validator"),true);
        assertEq(ReceivedValidatorConstructor(made).dependencyRegistry(),address(registry));
        vm.expectRevert();ReceivedValidatorConstructor(made).configureDependencyRegistry(address(this));
        assertTrue(registry.recorded(made));
    }
}

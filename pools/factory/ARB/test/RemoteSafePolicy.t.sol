// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {RemoteNetworkValidation} from "../src/remote/RemoteNetworkValidation.sol";
import {RemoteTreasuryInstallationGuard} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";

/// @dev Composition fixture only. Canonical proxy/singleton identity is tested
/// by the MPT admission suite; the Base fork uses the real Safe factory.
contract RemoteSafeCompositionFixture {
    address[] private owners;
    uint256 private threshold;
    address[] private modules;
    address private next = address(1);
    bytes private guard = abi.encode(address(0));

    constructor() {
        owners.push(address(11)); owners.push(address(12)); owners.push(address(13)); threshold = 2;
    }
    function configure(address[] memory o,uint256 t,address[] memory m,address n,bytes memory g) external {
        owners=o; threshold=t; modules=m; next=n; guard=g;
    }
    function getOwners() external view returns(address[] memory) {return owners;}
    function getThreshold() external view returns(uint256) {return threshold;}
    function getModulesPaginated(address,uint256) external view returns(address[] memory,address) {return(modules,next);}
    function getStorageAt(uint256,uint256) external view returns(bytes memory) {return guard;}
}

contract RemoteSafePolicyTest is Test {
    RemoteNetworkValidation private validation;
    RemoteSafeCompositionFixture private safe;
    function setUp() public {validation=new RemoteNetworkValidation();safe=new RemoteSafeCompositionFixture();}
    function _owners() private pure returns(address[] memory o) {
        o=new address[](3);o[0]=address(11);o[1]=address(12);o[2]=address(13);
    }
    function _configure(address[] memory o,uint256 t,address[] memory m,address n,bytes memory g) private {
        safe.configure(o,t,m,n,g);
    }
    function _reject() private {vm.expectRevert(RemoteNetworkValidation.InvalidComponent.selector);validation.assertSafe(address(safe));}
    function testRemoteSafeAcceptsExactlyThreeOwnersWithTwoOrThreeSignatures() public {
        validation.assertSafe(address(safe));
        _configure(_owners(),3,new address[](0),address(1),abi.encode(address(0)));
        validation.assertSafe(address(safe));
    }
    function testRemoteSafeRejectsEOAAndWrongOwnerCount() public {
        vm.expectRevert(RemoteNetworkValidation.InvalidComponent.selector);validation.assertSafe(address(999));
        _configure(new address[](2),2,new address[](0),address(1),abi.encode(address(0)));_reject();
        _configure(new address[](4),2,new address[](0),address(1),abi.encode(address(0)));_reject();
    }
    function testRemoteSafeRejectsZeroAndDuplicateOwners() public {
        address[] memory o=_owners();o[1]=address(0);_configure(o,2,new address[](0),address(1),abi.encode(address(0)));_reject();
        o=_owners();o[2]=o[0];_configure(o,2,new address[](0),address(1),abi.encode(address(0)));_reject();
    }
    function testRemoteSafeRejectsThresholdOutsideTwoToThree() public {
        _configure(_owners(),1,new address[](0),address(1),abi.encode(address(0)));_reject();
        _configure(_owners(),4,new address[](0),address(1),abi.encode(address(0)));_reject();
    }
    function testRemoteSafeRejectsModuleAndIncompleteModuleEnumeration() public {
        address[] memory m=new address[](1);m[0]=address(99);
        _configure(_owners(),2,m,address(1),abi.encode(address(0)));_reject();
        _configure(_owners(),2,new address[](0),address(99),abi.encode(address(0)));_reject();
    }
    function testRemoteSafeRejectsGuardAndMalformedGuardRead() public {
        _configure(_owners(),2,new address[](0),address(1),abi.encode(address(99)));_reject();
        _configure(_owners(),2,new address[](0),address(1),new bytes(31));_reject();
    }
    function testNetworkValidatorSuppliesOnlyTheCanonicalGuardCreationCode() public view {
        assertEq(validation.treasuryInstallationGuardCreationCode(), type(RemoteTreasuryInstallationGuard).creationCode);
    }
}

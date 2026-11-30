// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {DeploymentScript} from "../script/DeploymentScript.sol";

contract WalletSignerHarness is DeploymentScript {
    function sender() external view returns (address) { return _deploymentSender(); }
    function broadcastSender() external returns (address result) {
        _startDeploymentBroadcast();
        (, result,) = vm.readCallers();
        vm.stopBroadcast();
    }
}

contract DeploymentWalletSignerTest is Test {
    WalletSignerHarness private harness;
    address private constant WALLET = address(0xBEEF);

    function setUp() public { harness = new WalletSignerHarness(); }

    // vm.setEnv changes process state: keep the cases in one sequential test.
    function testWalletAndLegacySignerModes() public {
        vm.setEnv("DEPLOYMENT_WALLET_ADDRESS", vm.toString(WALLET));
        vm.setEnv("PRIVATE_KEY", "not-a-private-key");
        assertEq(harness.sender(), WALLET);
        assertEq(harness.broadcastSender(), WALLET);
        vm.setEnv("DEPLOYMENT_WALLET_ADDRESS", vm.toString(WALLET));
        vm.setEnv("PRIVATE_KEY", "1234");
        assertEq(harness.sender(), WALLET);
        assertEq(harness.broadcastSender(), WALLET);
        vm.setEnv("DEPLOYMENT_WALLET_ADDRESS", vm.toString(address(0)));
        vm.setEnv("PRIVATE_KEY", "1234");
        assertEq(harness.sender(), vm.addr(1234));
        assertEq(harness.broadcastSender(), vm.addr(1234));
    }
}

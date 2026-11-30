// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {ReceivedCodeIdentity} from "liquidhub-governance/ReceivedCodeIdentity.sol";

/// @notice Freeze independently received compiler/runtime families before the
/// first constitution seal. Candidate pool files cannot supply their own masks.
contract DeployReceivedCodeIdentity is Script {
    event ReceivedCodeIdentityDeployment(address identity, bytes32 constitution);
    function run() external returns (ReceivedCodeIdentity identity) {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        string memory input = vm.readFile(vm.envString("GOVERNANCE_EXTENSION_GENESIS_FILE"));
        bytes32[] memory ids = vm.parseJsonBytes32Array(input, ".codeIdentity.ids");
        require(ids.length > 0 && ids.length <= 32, "Received family count");
        ReceivedCodeIdentity.Rule[] memory rules = new ReceivedCodeIdentity.Rule[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            string memory key = string.concat(".codeIdentity.rules[", vm.toString(i), "]");
            uint256 size = vm.parseJsonUint(input, string.concat(key, ".size"));
            uint256 role = vm.parseJsonUint(input, string.concat(key, ".role"));
            uint256[] memory offsets = vm.parseJsonUintArray(input, string.concat(key, ".offsets"));
            uint256[] memory lengths = vm.parseJsonUintArray(input, string.concat(key, ".lengths"));
            require(size > 0 && size <= 24576 && role > 0 && role <= 5 && offsets.length == lengths.length, "Invalid received family");
            uint32[] memory starts = new uint32[](offsets.length);
            uint8[] memory widths = new uint8[](lengths.length);
            for (uint256 j; j < offsets.length; ++j) {
                require(offsets[j] <= type(uint32).max && lengths[j] > 0 && lengths[j] <= 32, "Invalid compiler references");
                starts[j] = uint32(offsets[j]); widths[j] = uint8(lengths[j]);
            }
            rules[i] = ReceivedCodeIdentity.Rule(vm.parseJsonBytes32(input, string.concat(key, ".normalizedHash")), uint32(size), starts, widths, uint8(role));
            require(ids[i] == keccak256(abi.encode(uint8(role), rules[i].normalizedHash, uint32(size), starts, widths)), "Received family digest mismatch");
        }
        vm.startBroadcast(); identity = new ReceivedCodeIdentity(ids, rules); vm.stopBroadcast();
        emit ReceivedCodeIdentityDeployment(address(identity), identity.constitution());
    }
}

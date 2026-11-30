// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test}from "forge-std/Test.sol";
import {EthereumFinalityOracle as O}from "../../src/multichain/EthereumFinalityOracle.sol";
contract EthereumFinalityOracleForkTest is Test {
    function _header(string memory json,string memory prefix)private pure returns(O.BeaconHeader memory){
        return O.BeaconHeader(uint64(vm.parseJsonUint(json,string.concat(prefix,".slot"))),uint64(vm.parseJsonUint(json,string.concat(prefix,".proposerIndex"))),
            vm.parseJsonBytes32(json,string.concat(prefix,".parentRoot")),vm.parseJsonBytes32(json,string.concat(prefix,".stateRoot")),vm.parseJsonBytes32(json,string.concat(prefix,".bodyRoot")));
    }
    function _proof()private view returns(O.Proof memory p){
        string memory j=vm.readFile("test/fixtures/ethereum-finality-live.json");
        p.beaconTimestamp=uint64(vm.parseJsonUint(j,".proof.beaconTimestamp"));p.attested=_header(j,".proof.attested");p.finalized=_header(j,".proof.finalized");
        p.forkVersion=vm.parseJsonBytes32(j,".proof.forkVersion");p.forkBranch=vm.parseJsonBytes32Array(j,".proof.forkBranch");
        p.finalityBranch=vm.parseJsonBytes32Array(j,".proof.finalityBranch");p.executionBranch=vm.parseJsonBytes32Array(j,".proof.executionBranch");
        p.executionHashBranch=vm.parseJsonBytes32Array(j,".proof.executionHashBranch");p.executionHeader=vm.parseJsonBytes(j,".proof.executionHeader");
    }
    function testRealBeaconFinalityUpdateAgainstCanonicalEip4788OnEthereumFork()public{
        string memory rpc=vm.envOr("ETHEREUM_FORK_RPC_URL",string(""));vm.skip(bytes(rpc).length==0);
        string memory fixture=vm.readFile("test/fixtures/ethereum-finality-live.json");
        vm.createSelectFork(rpc,vm.parseJsonUint(fixture,".forkBlockNumber"));vm.setEvmVersion("prague");assertEq(block.chainid,1);
        O oracle=new O();O.Proof memory p=_proof();
        bytes32 actual=oracle.prove(p);assertEq(actual,keccak256(p.executionHeader));
        (bytes32 root,uint64 timestamp)=oracle.finalizedStateRoot(1,oracle.NETWORK(),actual);assertTrue(root!=0);assertGt(timestamp,0);
        assertEq(oracle.prove(p),actual); // Public retry does not rewrite a root.
        p.finalityBranch[0]=bytes32(uint256(p.finalityBranch[0])^1);vm.expectRevert();oracle.prove(p);
        p=_proof();p.executionHashBranch[0]=bytes32(uint256(p.executionHashBranch[0])^1);vm.expectRevert();oracle.prove(p);
        p=_proof();p.forkVersion=bytes32(bytes4(0x07000000));vm.expectRevert();oracle.prove(p);
        (bytes32 other,)=oracle.finalizedStateRoot(8453,oracle.NETWORK(),actual);assertEq(other,0);
    }
}

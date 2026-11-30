// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {EthereumFinalityOracle} from "../../src/multichain/EthereumFinalityOracle.sol";
import {RollupStateOracle, IOPFinalizedAnchor} from "../../src/multichain/RollupStateOracle.sol";
import {RouterFinalityBoundary} from "./FinalityTransport.t.sol";

interface IBaseOptimismPortal {
    function anchorStateRegistry() external view returns (address);
}

/// @notice Real Ethereum anchor and real historical Base execution header.
/// The router is unused in this test; delivery/observation inclusion is tested
/// separately. No pools or receiver are deployed on any live chain.
contract RollupFinalityForkTest is Test {
    function testRealNitroConfirmedAssertionAndHeaderOnEthereumFork() public {
        string memory rpc = vm.envOr("ETHEREUM_FORK_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        string memory fixture = vm.readFile("test/fixtures/nitro-anchor-live.json");
        vm.createSelectFork(rpc, vm.parseJsonUint(fixture, ".l1Block"));
        vm.setEvmVersion("prague");
        address anchor = vm.parseJsonAddress(fixture, ".anchor");
        RollupStateOracle.Source memory source = RollupStateOracle.Source(
            42161, vm.parseJsonBytes32(fixture, ".network"), 2, anchor, vm.parseJsonBytes32(fixture, ".anchorCodeHash")
        );
        assertEq(anchor.codehash, source.codeHash);
        RollupStateOracle.NitroState memory state;
        for (uint256 i; i < 2; ++i) {
            state.hashes[i] = vm.parseJsonBytes32(fixture, string.concat(".afterState.hashes[", vm.toString(i), "]"));
            state.positions[i] =
                uint64(vm.parseUint(vm.parseJsonString(fixture, string.concat(".afterState.positions[", vm.toString(i), "]"))));
        }
        state.machineStatus = uint8(vm.parseJsonUint(fixture, ".afterState.machineStatus"));
        state.historyRoot = vm.parseJsonBytes32(fixture, ".afterState.historyRoot");
        bytes memory header = vm.parseJsonBytes(fixture, ".executionHeader");
        bytes32 parent = vm.parseJsonBytes32(fixture, ".parent");
        bytes32 accumulator = vm.parseJsonBytes32(fixture, ".inboxAccumulator");
        RollupStateOracle observer =
            new RollupStateOracle(new EthereumFinalityOracle(), address(new RouterFinalityBoundary()));
        RollupStateOracle.Root memory r = observer.observeNitro(source, header, parent, state, accumulator);
        assertEq(r.blockHash, vm.parseJsonBytes32(fixture, ".blockHash"));
        assertEq(r.number, vm.parseJsonUint(fixture, ".l2Block"));
        assertTrue(r.stateRoot != 0);
        assertEq(observer.commitments(observer.rootKey(r)), keccak256(abi.encode(r)));
        vm.expectRevert();
        observer.observeNitro(source, header, bytes32(uint256(parent) ^ 1), state, accumulator);
        state.machineStatus = 0;
        vm.expectRevert();
        observer.observeNitro(source, header, parent, state, accumulator);
    }

    function testRealBaseFinalizedAnchorAndHeaderOnEthereumFork() public {
        string memory rpc = vm.envOr("ETHEREUM_FORK_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        string memory fixture = vm.readFile("test/fixtures/base-anchor-live.json");
        uint256 forkBlock = vm.parseJsonUint(fixture, ".l1Block");
        vm.createSelectFork(rpc, forkBlock);
        vm.setEvmVersion("prague");
        address anchor = vm.parseJsonAddress(fixture, ".anchor");
        assertEq(IBaseOptimismPortal(0x49048044D57e1C92A77f79988d21Fa8fAF74E97e).anchorStateRegistry(), anchor);
        address game = IOPFinalizedAnchor(anchor).anchorGame();
        assertTrue(IOPFinalizedAnchor(anchor).isGameClaimValid(game));
        RollupStateOracle.Source memory source =
            RollupStateOracle.Source(8453, vm.parseJsonBytes32(fixture, ".network"), 1, anchor, anchor.codehash);
        bytes memory header = vm.parseJsonBytes(fixture, ".executionHeader");
        bytes32 messagePasserRoot = vm.parseJsonBytes32(fixture, ".messagePasserRoot");
        RollupStateOracle observer =
            new RollupStateOracle(new EthereumFinalityOracle(), address(new RouterFinalityBoundary()));
        RollupStateOracle.Root memory r = observer.observeOpStack(source, header, messagePasserRoot);
        assertEq(r.blockHash, vm.parseJsonBytes32(fixture, ".blockHash"));
        assertEq(r.number, vm.parseJsonUint(fixture, ".l2Block"));
        assertEq(r.game, game);
        assertTrue(r.stateRoot != 0);
        assertEq(observer.commitments(observer.rootKey(r)), keccak256(abi.encode(r)));
        vm.warp(block.timestamp + 900);
        RollupStateOracle.Root memory replay = observer.observeOpStack(source, header, messagePasserRoot);
        assertEq(replay.observedAt, r.observedAt);
        vm.expectRevert();
        observer.observeOpStack(source, header, bytes32(uint256(messagePasserRoot) ^ 1));
        source.codeHash = bytes32("wrong anchor identity");
        vm.expectRevert();
        observer.observeOpStack(source, header, messagePasserRoot);
    }
}

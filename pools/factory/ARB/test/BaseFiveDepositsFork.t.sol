// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IRangeStrategyEngine} from "standard/interfaces/IRangeStrategyEngine.sol";
import {IStartupFeed} from "../src/NativeV3StartupValidation.sol";
import {DepositorVoting} from "depositor/DepositorVoting.sol";
import {RemotePoolCoordinatorBaseFixture, F, G, Vault, Registry, PauseController, RangeManager}
    from "./RemotePoolCoordinatorFork.t.sol";

contract BaseFiveDepositsForkTest is RemotePoolCoordinatorBaseFixture {
    uint256 private constant TICKET_USD8 = 100e8;

    function _forkBlock() internal pure override returns (uint256) {
        return 27_000_000;
    }

    function testFiveDepositsOf100UsdOnDistinctBaseMarketsCreditShares() public {
        assertEq(block.chainid, 8453);
        assertEq(vm.getBlockNumber(), _forkBlock());
        poolConfig.minDepositUsdE8 = TICKET_USD8;
        poolConfig.maxDepositUsdE8 = 200e8;
        assertEq(poolConfig.liquidityRoutes.length, 0);
        (uint256 originalRoom,,) = validator.validateAdditionalCapital(abi.encode(poolConfig), 6 * 150e8 + 5 * TICKET_USD8);
        emit log_named_uint("Initial shared market headroom (USD8)", originalRoom);

        G.ModelPublication memory model = command.model;
        _prepareCommand(model);
        F.Suite memory retiring = _installedSuite();
        _investAmount(retiring, 150e6);
        Registry registry = Registry(components.registry);
        _seedFivePeers(TICKET_USD8,150e6);
        assertEq(registry.activePoolsOnChain(block.chainid), 6);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.roll(vm.getBlockNumber() + 1);
        // A fresh price cache on the fifth peer cannot replace its own market checkpoint.
        address peer = registry.vaultAt(1);
        for (uint256 i; i < registry.vaultCount(); ++i) {
            address candidate = registry.vaultAt(i);
            RangeManager manager = RangeManager(address(Vault(payable(candidate)).rangeManager()));
            manager.refreshPriceCache();
            if (candidate == peer) continue;
            IRangeStrategyEngine peerEngine = manager.strategyEngine();
            vm.prank(keeper);
            peerEngine.checkpointMarketState();
        }
        assertFalse(PauseController(peer).acceptsMinimumDeposit());
        vm.expectRevert(Registry.ActivePoolFloor.selector);
        registry.requireDepositFloor(retiring.vault);
        _refreshFloorPeers(registry, keeper);
        assertTrue(PauseController(peer).acceptsMinimumDeposit());
        registry.requireDepositFloor(retiring.vault);
        // Isolate the strategy signal on one of the five real installed peers.
        // Price, liquidity, floor, queue and mint paths continue to use their native implementations.
        IRangeStrategyEngine engine = IRangeStrategyEngine(address(RangeManager(address(Vault(payable(peer)).rangeManager())).strategyEngine()));
        IRangeStrategyEngine.Decision memory decision = engine.previewDecision();
        decision.action = IRangeStrategyEngine.Action.RANGE_REBALANCE;
        decision.dataFresh = true;
        vm.mockCall(address(engine), abi.encodeCall(engine.previewDecision, ()), abi.encode(decision));
        assertFalse(PauseController(peer).acceptsMinimumDeposit());
        vm.expectRevert(Registry.ActivePoolFloor.selector);
        registry.requireDepositFloor(retiring.vault);
        vm.clearMockedCalls();
        assertTrue(PauseController(peer).acceptsMinimumDeposit());
        registry.requireDepositFloor(retiring.vault);
        // Start at the authenticated destination coordinator. The companion
        // retirement suite separately exercises delivery and authentication.
        vm.prank(address(coordinator));
        registry.applyAuthenticatedRemoteRetirement(retiring.vault, keccak256("Base five-pool floor"));
        assertFalse(registry.isCanonicalActive(retiring.vault));
        assertEq(registry.activePoolsOnChain(block.chainid), 5);
        DepositorVoting votes = DepositorVoting(components.voting);
        uint256 id = _acceptFloorTestVote(votes, peer, user, keeper);
        address[2] memory feeds = [ETH_FEED, USDC_FEED];
        for (uint256 i; i < feeds.length; ++i) {
            (uint80 round, int256 price,,, uint80 answered) = IStartupFeed(feeds[i]).latestRoundData();
            uint256 now_ = vm.getBlockTimestamp();
            vm.mockCall(feeds[i], abi.encodeCall(IStartupFeed.latestRoundData, ()), abi.encode(round, price, now_, now_, answered));
        }
        _assertFivePoolVoteAndSafePause(votes, peer, cfg.companySafe, id);
        _refreshFloorPeers(registry, keeper);
        for (uint256 i; i < registry.vaultCount(); ++i) {
            address vault = registry.vaultAt(i);
            if (!registry.isCanonicalActive(vault)) continue;
            RangeManager(address(Vault(payable(vault)).rangeManager())).refreshPriceCache();
            (uint256 units, uint256 index, uint256 p0, uint256 p1, uint256 room) = PauseController(vault).minimumDepositQuote();
            uint256 ticketValue = units * (index == 0 ? p0 : p1);
            assertGe(ticketValue, TICKET_USD8 * 1e18);
            assertLt(ticketValue, (TICKET_USD8 + 1e6) * 1e18);
            assertGe(room, 5 * TICKET_USD8);
        }
        _investFiveQuotedMinimums(registry, address(0), keeper);
    }
}

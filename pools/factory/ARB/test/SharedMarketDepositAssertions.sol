// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {MultiUserVault as Vault} from "standard/MultiUserVault.sol";
import {PauseController} from "standard/PauseController.sol";
import {RangeManager} from "standard/RangeManager.sol";
import {RangeStrategyEngine} from "standard/RangeStrategyEngine.sol";
import {DepositorVoting} from "depositor/DepositorVoting.sol";

import {IUniswapV3Pool} from "v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {RangeOperations} from "standard/RangeOperations.sol";
import {SafeERC20, IERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";

contract FloorRangeTestTrader {
    IUniswapV3Pool private immutable market;

    constructor(IUniswapV3Pool market_) { market = market_; }

    function moveToUpperBound(int24 upper, uint256 budget) external {
        market.swap(address(this), false, int256(budget), RangeOperations.getSqrtRatioAtTick(upper), "");
    }

    function uniswapV3SwapCallback(int256, int256 amount1, bytes calldata) external {
        require(msg.sender == address(market) && amount1 > 0);
        SafeERC20.safeTransfer(IERC20(market.token1()), msg.sender, uint256(amount1));
    }
}

/// @dev The three native vault profiles expose the same deposit and V3 position selectors.
abstract contract SharedMarketDepositAssertions is Test {
    struct QuotedDeposit {
        Vault vault;
        address depositor;
        uint256 amount0;
        uint256 amount1;
    }

    function _refreshFloorPeers(LiquidHubVaultRegistry registry_, address processor) internal {
        for (uint256 i; i < registry_.vaultCount(); ++i) {
            address vault = registry_.vaultAt(i);
            if (!registry_.isCanonicalActive(vault)) continue;
            RangeManager manager = RangeManager(address(Vault(payable(vault)).rangeManager()));
            manager.refreshPriceCache();
            RangeStrategyEngine engine = RangeStrategyEngine(address(manager.strategyEngine()));
            if (engine.checkpointDue()) {
                vm.prank(processor);
                engine.checkpointMarketState();
            }
        }
    }

    function _assertFloorRangeOnFork(LiquidHubVaultRegistry registry_, address vault, address processor) internal {
        RangeManager manager = RangeManager(address(Vault(payable(vault)).rangeManager()));
        RangeStrategyEngine engine = RangeStrategyEngine(address(manager.strategyEngine()));
        PauseController controller = PauseController(vault);
        assertTrue(controller.acceptsMinimumDeposit(), "baseline minimum must fit");
        registry_.requireHfDepositFloor(vault);

        uint256 snapshot = vm.snapshotState();
        IUniswapV3Pool market = IUniswapV3Pool(address(manager.pool()));
        uint256 tokenId = manager.getOwnerPositions()[0];
        (,,,,,, int24 upper,,,,,) = manager.positionManager().positions(tokenId);
        FloorRangeTestTrader trader = new FloorRangeTestTrader(market);
        uint256 budget = 1e32;
        deal(market.token1(), address(trader), budget);
        trader.moveToUpperBound(upper, budget);
        (, int24 spot,,,,,) = market.slot0();
        assertGe(spot, upper, "the native NFT is outside its usable range");
        manager.refreshPriceCache();
        assertFalse(controller.acceptsMinimumDeposit());
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry_.requireHfDepositFloor(vault);
        assertTrue(vm.revertToStateAndDelete(snapshot));

        snapshot = vm.snapshotState();
        vm.warp(uint256(engine.previewDecision().validUntil) + 1);
        vm.roll(vm.getBlockNumber() + 1);
        manager.refreshPriceCache();
        assertFalse(engine.previewDecision().dataFresh);
        assertFalse(controller.acceptsMinimumDeposit(), "a price refresh alone is insufficient");
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry_.requireHfDepositFloor(vault);
        vm.prank(processor);
        engine.checkpointMarketState();
        assertTrue(controller.acceptsMinimumDeposit(), "fresh in-range decision restores the witness");
        registry_.requireHfDepositFloor(vault);
        assertTrue(vm.revertToStateAndDelete(snapshot));
    }

    function _acceptFloorTestVote(DepositorVoting votes, address vault, address voter, address processor) internal returns (uint256 id) {
        Vault source = Vault(payable(vault));
        for (uint160 i = 0; i < 2; ++i) {
            (uint256 units, uint256 index,,,) = PauseController(vault).minimumDepositQuote();
            assertGt(units, 0, "voting peer needs a live minimum deposit quote");
            assertLe(index, 1);
            IERC20Metadata token = IERC20Metadata(index == 0 ? address(source.token0()) : address(source.token1()));
            uint256 amount = units / (10 ** (18 - token.decimals()));
            address peer = address(0xDE902 + i);
            deal(address(token), peer, amount);
            vm.startPrank(peer);
            token.approve(vault, amount);
            source.deposit(index == 0 ? amount : 0, index == 1 ? amount : 0);
            vm.stopPrank();
            _processMinimum(QuotedDeposit(source,peer,index == 0 ? amount : 0,index == 1 ? amount : 0),processor);
        }
        vm.warp(vm.getBlockTimestamp() + 7 days + 1);
        votes.processMaturities(vault, 256);
        (uint32 current, uint32 low,, uint32 step,,) = votes.parameterBounds(vault, 0);
        vm.prank(voter);
        id = votes.propose(vault, 0, current == low ? current + step : current - step, keccak256("Five local pools"));
        DepositorVoting.Proposal memory p = votes.getProposal(id);
        vm.warp(p.startsAt);
        vm.prank(voter);
        votes.vote(id, DepositorVoting.Choice.For);
        vm.prank(address(0xDE902));
        votes.vote(id, DepositorVoting.Choice.For);
        vm.prank(address(0xDE903));
        votes.vote(id, DepositorVoting.Choice.Against);
        vm.warp(p.executableAt);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(uint8(votes.finalize(id)), uint8(DepositorVoting.Outcome.Accepted));
    }

    function _assertFivePoolVoteAndSafePause(DepositorVoting votes, address vault, address safe, uint256 id) internal {
        PauseController controller = PauseController(Vault(payable(vault)).pauseController());
        (address engine,,,,,,,) = votes.pools(vault);
        uint256 beforeRevision = RangeStrategyEngine(engine).depositorConfigurationRevision();
        vm.prank(safe);
        controller.pauseInflows();
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        votes.execute(id);
        assertTrue(controller.inflowsPaused());
        assertEq(uint8(votes.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Accepted));
        assertEq(RangeStrategyEngine(engine).depositorConfigurationRevision(), beforeRevision);
        vm.prank(safe);
        controller.unpauseInflows();
        votes.execute(id);
        assertEq(uint8(votes.getProposal(id).outcome), uint8(DepositorVoting.Outcome.Executed));
        assertFalse(RangeStrategyEngine(engine).checkpointDue());
        assertTrue(RangeStrategyEngine(engine).previewDecision().dataFresh);
    }

    function _investFiveQuotedMinimums(LiquidHubVaultRegistry sourceRegistry, address market, address processor) internal {
        _investQuotedMinimums(sourceRegistry,market,processor,5);
    }

    function _investQuotedMinimums(LiquidHubVaultRegistry sourceRegistry,address market,address processor,uint256 expected) internal {
        QuotedDeposit[] memory tickets=new QuotedDeposit[](expected);
        uint256 count;
        for (uint256 i; i < sourceRegistry.vaultCount(); ++i) {
            address vault = sourceRegistry.vaultAt(i);
            if (!sourceRegistry.isCanonicalActive(vault)) continue;
            Vault source = Vault(payable(vault));
            address venue=address(RangeManager(address(source.rangeManager())).pool());
            assertTrue(venue.code.length>0);
            if(market!=address(0)&&venue!=market)continue;
            (uint256 units, uint256 index,,,) = PauseController(vault).minimumDepositQuote();
            assertGt(units, 0);
            assertLe(index, 1);
            IERC20Metadata asset = IERC20Metadata(index == 0 ? address(source.token0()) : address(source.token1()));
            uint256 scale = 10 ** (18 - asset.decimals());
            assertEq(units % scale, 0);
            uint256 amount = units / scale;
            address depositor = makeAddr(string.concat("shared market depositor ", vm.toString(i)));
            tickets[count++] = QuotedDeposit(source, depositor, index == 0 ? amount : 0, index == 1 ? amount : 0);
        }
        assertEq(count, tickets.length);

        for (uint256 i; i < tickets.length; ++i) {
            QuotedDeposit memory t = tickets[i];
            IERC20Metadata asset = IERC20Metadata(t.amount0 != 0 ? address(t.vault.token0()) : address(t.vault.token1()));
            uint256 amount = t.amount0 + t.amount1;
            deal(address(asset), t.depositor, amount);
            vm.startPrank(t.depositor);
            asset.approve(address(t.vault), amount);
            t.vault.deposit(t.amount0, t.amount1);
            vm.stopPrank();
        }
        // All independently quoted tickets coexist before the first keeper transaction.
        for (uint256 i; i < tickets.length; ++i) {
            QuotedDeposit memory t = tickets[i];
            (address head, uint256 amount0, uint256 amount1,, bool exists) = t.vault.getNextPendingDeposit();
            assertTrue(exists && t.vault.hasPendingDeposit(t.depositor));
            assertEq(head, t.depositor);
            assertEq(amount0, t.amount0);
            assertEq(amount1, t.amount1);
            assertEq(t.vault.getPendingDepositsCount(), 1);
            (uint256 shares,,,,,,,,) = t.vault.userInfo(t.depositor);
            assertEq(shares, 0);
        }
        for (uint256 i; i < tickets.length; ++i) _processMinimum(tickets[i], processor);
    }

    function _processMinimum(QuotedDeposit memory t, address processor) private {
        RangeManager manager = RangeManager(address(t.vault.rangeManager()));
        uint256[] memory positions = manager.getOwnerPositions();
        assertEq(positions.length, 1);
        uint256 tokenId = positions[0];
        assertEq(manager.positionManager().ownerOf(tokenId), address(manager));
        (,,,,,,,uint128 liquidityBefore,,,,) = manager.positionManager().positions(tokenId);
        uint256 supplyBefore = t.vault.totalShares();

        RangeStrategyEngine engine = RangeStrategyEngine(address(manager.strategyEngine()));
        manager.refreshPriceCache();
        if (engine.checkpointDue()) {
            vm.prank(processor);
            engine.checkpointMarketState();
        }
        vm.prank(processor);
        t.vault.syncFeesForDeposits();
        (bool zeroForOne, uint256 amount) = t.vault.getDepositSwapParams();
        address tokenIn = zeroForOne ? address(t.vault.token0()) : address(t.vault.token1());
        address tokenOut = zeroForOne ? address(t.vault.token1()) : address(t.vault.token0());
        uint256[] memory inputs = new uint256[](amount == 0 ? 0 : 1);
        uint256[] memory minimums = new uint256[](inputs.length);
        if (amount != 0) {
            (uint128 p0, uint128 p1,,,,) = manager.priceCache();
            (uint256 priceIn, uint256 priceOut) = zeroForOne ? (p0, p1) : (p1, p0);
            inputs[0] = amount;
            minimums[0] = amount * priceIn * 10 ** uint256(IERC20Metadata(tokenOut).decimals())
                / priceOut / 10 ** uint256(IERC20Metadata(tokenIn).decimals()) * 99 / 100;
        }
        vm.prank(processor);
        t.vault.processDepositPermissionless(inputs, minimums, tokenIn, tokenOut);

        (uint256 credited,,,,,,,,) = t.vault.userInfo(t.depositor);
        assertGt(credited, 0);
        assertEq(t.vault.totalShares() - supplyBefore, credited);
        assertFalse(t.vault.hasPendingDeposit(t.depositor));
        assertEq(t.vault.getPendingDepositsCount(), 0);
        (uint256 pending0, uint256 pending1) = t.vault.pendingDepositTotals();
        assertEq(pending0, 0);
        assertEq(pending1, 0);
        (,,,,,,,uint128 liquidityAfter,,,,) = manager.positionManager().positions(tokenId);
        assertGt(liquidityAfter, liquidityBefore);
        emit log_named_address("Vault", address(t.vault));
        emit log_named_address("Depositor", t.depositor);
        emit log_named_uint("Vault shares credited", credited);
        emit log_named_uint("V3 position NFT", tokenId);
        emit log_named_uint("V3 liquidity added", liquidityAfter - liquidityBefore);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {MultiUserVault as Vault} from "standard/MultiUserVault.sol";
import {PauseController} from "standard/PauseController.sol";
import {RangeManager} from "standard/RangeManager.sol";
import {RangeStrategyEngine} from "standard/RangeStrategyEngine.sol";

/// @dev The three native vault profiles expose the same deposit and V3 position selectors.
abstract contract SharedMarketDepositAssertions is Test {
    struct QuotedDeposit {
        Vault vault;
        address depositor;
        uint256 amount0;
        uint256 amount1;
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

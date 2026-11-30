// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {RemotePoolCoordinatorBaseFixture, F, G, Vault, Registry, PauseController}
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
        // Start at the authenticated destination coordinator. The companion
        // retirement suite separately exercises delivery and authentication.
        vm.prank(address(coordinator));
        registry.applyAuthenticatedRemoteRetirement(retiring.vault, keccak256("Base five-pool floor"));
        assertFalse(registry.isCanonicalActive(retiring.vault));
        assertEq(registry.activePoolsOnChain(block.chainid), 5);
        for (uint256 i; i < registry.vaultCount(); ++i) {
            address vault = registry.vaultAt(i);
            if (!registry.isCanonicalActive(vault)) continue;
            (uint256 units, uint256 index, uint256 p0, uint256 p1, uint256 room) = PauseController(vault).minimumDepositQuote();
            uint256 ticketValue = units * (index == 0 ? p0 : p1);
            assertGe(ticketValue, TICKET_USD8 * 1e18);
            assertLt(ticketValue, (TICKET_USD8 + 1e6) * 1e18);
            assertGe(room, 5 * TICKET_USD8);
        }
        _investFiveQuotedMinimums(registry, address(0), keeper);
    }
}

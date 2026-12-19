// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import "forge-std/Test.sol";
import "../contracts/src/PauseController.sol";
contract AutonomousPauseTest is Test {
    PauseController pc;
    function setUp() public { vm.warp(1 days); pc = new PauseController(address(this), 4 hours); }
    function testCapacityTiersAreModelBoundAndRespectTheSafeLimit() public {
        address governor = makeAddr("governance");
        address vault = makeAddr("vault");
        vm.etch(governor, hex"00"); vm.etch(vault, hex"00");
        vm.mockCall(vault, abi.encodeWithSignature("pauseController()"), abi.encode(address(pc)));
        vm.mockCall(vault, abi.encodeWithSignature("installationSealed()"), abi.encode(false));
        pc.bindVault(vault);
        pc.installGovernance(governor,address(this),address(this),address(this),address(this));
        vm.mockCall(vault, abi.encodeWithSignature("installationSealed()"), abi.encode(true));
        assertEq(pc.capacityTierUsd(0), 1_000_000);
        assertEq(pc.capacityTierUsd(1), 2_000_000);
        assertEq(pc.capacityTierUsd(2), 5_000_000);
        vm.expectRevert(); pc.applyCapacityTier(0,1);
        vm.startPrank(governor);
        vm.expectRevert(); pc.applyCapacityTier(2,1);
        bytes memory floor = abi.encodeWithSignature("requireDepositFloor(address)", vault);
        vm.mockCallRevert(address(this), floor, "insufficient peers");
        assertEq(pc.capacityChangeMask(), 0x5b);
        assertEq(pc.capacityWitness(bytes32(uint256(uint160(vault))), 0, 0, 0), keccak256(abi.encode(uint64(1),uint64(0),uint8(0x5b))));
        vm.mockCall(address(this), floor, "");
        assertEq(pc.capacityChangeMask(), 0x43);
        pc.applyCapacityTier(0,1);
        vm.mockCallRevert(address(this), floor, "insufficient peers");
        assertEq(pc.capacityChangeMask(), 0x46); // a missing floor cannot obstruct an increase
        assertEq(pc.capacityWitness(bytes32(uint256(uint160(vault))), 1, 0, 0), keccak256(abi.encode(uint64(2),uint64(1),uint8(0x46))));
        vm.expectRevert(); pc.applyCapacityTier(0,2);
        assertEq(pc.lastCapacityOrder(), 1);
        assertEq(pc.maxPoolTvlUsd(), 1_000_000);
        vm.expectRevert(); pc.applyCapacityTier(2,1);
        vm.expectRevert(); pc.applyCapacityTier(3,2);
        pc.applyCapacityTier(2,2);
        vm.stopPrank();
        pc.setMaxPoolTvlUsd(500_000);
        assertEq(pc.modelCapacityUsd(), 5_000_000);
        assertEq(pc.capacityChangeMask(), 0x40);
        vm.expectRevert(); vm.prank(governor); pc.applyCapacityTier(1,3);
        assertEq(pc.maxPoolTvlUsd(), 500_000);
    }

    function testMinimumDepositFloorChecksHeadroomMarketPriceAndDnHedge() public {
        address vault = makeAddr("vault");
        address range = makeAddr("range");
        address engine = makeAddr("engine");
        address gate = makeAddr("market guard");
        address hedge = makeAddr("hedge");
        vm.etch(vault, hex"00"); vm.etch(range, hex"00"); vm.etch(engine, hex"00");
        vm.etch(gate, hex"00"); vm.etch(hedge, hex"00");
        vm.mockCall(vault, abi.encodeWithSignature("pauseController()"), abi.encode(address(pc)));
        vm.mockCall(vault, abi.encodeWithSignature("installationSealed()"), abi.encode(false));
        pc.bindVault(vault);
        pc.installGovernance(address(this),address(this),address(this),address(this),address(this));
        vm.mockCall(vault, abi.encodeWithSignature("rangeManager()"), abi.encode(range));
        vm.mockCall(range, abi.encodeWithSignature("strategyEngine()"), abi.encode(engine));
        vm.mockCall(engine, abi.encodeWithSignature("hedgeManager()"), abi.encode(address(0)));
        vm.mockCall(engine, abi.encodeWithSignature("profile()"), abi.encode(IRangeStrategyEngine.StrategyProfile.EXPOSED));
        vm.mockCall(vault, abi.encodeWithSignature("minDepositUSD()"), abi.encode(5e8));
        vm.mockCall(vault, abi.encodeWithSignature("maxDepositUsd()"), abi.encode(5e8));
        vm.mockCall(vault, abi.encodeWithSignature("depositMaxCacheAge()"), abi.encode(300));
        bytes memory quote = abi.encode(uint128(1e8),uint128(1e8),uint160(0),int24(0),uint64(vm.getBlockTimestamp()),true);
        vm.mockCall(range, abi.encodeWithSignature("priceCache()"), quote);
        address pricing = makeAddr("accounting library");
        vm.etch(pricing, hex"00");
        vm.mockCall(range, abi.encodeWithSignature("config()"), abi.encode(uint24(500),uint8(18),uint8(6),uint16(0),uint24(0),uint64(0),true,uint32(1)));
        vm.mockCall(range, abi.encodeWithSignature("protectionConfig()"), abi.encode(true,true,uint16(100),uint16(100),uint32(3600),uint32(3600)));
        vm.mockCall(range, abi.encodeWithSignature("effectiveProtections()"), abi.encode(true,true,uint16(100)));
        vm.mockCall(range, abi.encodeWithSignature("depositPriceLibrary()"), abi.encode(pricing));
        vm.mockCall(range, abi.encodeWithSignature("oracleFeeds()"), abi.encode(address(1),address(2)));
        vm.mockCall(range, abi.encodeWithSignature("pool()"), abi.encode(address(3)));
        vm.mockCall(range, abi.encodeWithSignature("token0()"), abi.encode(address(4)));
        vm.mockCall(range, abi.encodeWithSignature("token1()"), abi.encode(address(5)));
        vm.mockCall(range, abi.encodeWithSignature("liquidityRoutes()"), new bytes(512));
        bytes32 binding = keccak256(abi.encode(address(this),address(3),address(4),address(5),uint24(500),
            uint8(18),uint8(6),address(1),address(2),uint32(3600),uint32(3600),keccak256(new bytes(512))));
        vm.mockCall(gate, abi.encodeWithSignature("marketRisk()"), abi.encode(gate));
        bytes memory bindingCall = abi.encodeWithSignature("marketBinding(bytes)",hex"01");
        vm.expectRevert(PauseController.MarketBindingMismatch.selector);
        pc.verifyMarketInstallation();
        vm.mockCall(gate, bindingCall, abi.encode(bytes32(0)));
        vm.expectRevert(PauseController.MarketBindingMismatch.selector);
        pc.installMarketRiskGate(gate, hex"01");
        vm.mockCall(gate, bindingCall, abi.encode(binding));
        pc.installMarketRiskGate(gate, hex"01");
        pc.verifyMarketInstallation();
        vm.mockCall(range, abi.encodeWithSignature("pool()"), abi.encode(address(77)));
        vm.expectRevert(PauseController.MarketBindingMismatch.selector);
        pc.verifyMarketInstallation();
        vm.mockCall(range, abi.encodeWithSignature("pool()"), abi.encode(address(3)));
        vm.prank(vault); pc.applyLifecycleFromVault(0,bytes32(0));
        bytes memory quoteSelector = abi.encodePacked(ProtocolAccountingLib.updatePriceCache.selector);
        vm.mockCall(pricing, quoteSelector, quote);
        bytes memory marketCheck = abi.encodeWithSignature("validateAdditionalCapital(bytes,uint256)",hex"01",5e8);
        vm.mockCall(gate, marketCheck, abi.encode(uint256(25e8),uint256(1e8),uint256(1e8)));
        bytes memory headroom = abi.encodeWithSignature("getAvailableDepositCapacityUsd8()");
        bytes memory maintenance = abi.encodeCall(IPauseGovernanceVault.depositMaintenanceReady, ());
        vm.mockCall(vault, maintenance, abi.encode(true));
        IRangeStrategyEngine.Decision memory decision;
        decision.currentTickLower = -10;
        decision.currentTickUpper = 10;
        decision.dataFresh = true;
        bytes memory preview = abi.encodeCall(IRangeStrategyEngine.previewDecision, ());
        vm.mockCall(engine, preview, abi.encode(decision));
        vm.mockCall(vault, headroom, abi.encode(5e8 - 1));
        assertFalse(pc.acceptsMinimumDeposit());
        vm.mockCall(vault, headroom, abi.encode(5e8));
        vm.mockCall(vault, maintenance, abi.encode(false));
        assertFalse(pc.acceptsMinimumDeposit(), "a pending strategy intervention excludes this peer");
        vm.mockCall(vault, maintenance, abi.encode(true));
        assertTrue(pc.acceptsMinimumDeposit());
        vm.mockCall(pricing, quoteSelector, abi.encode(uint128(1e8), uint128(1e8), uint160(5), int24(1), uint64(vm.getBlockTimestamp()), true));
        assertFalse(pc.acceptsMinimumDeposit(), "maintenance must see the tick used by the next refresh");
        vm.mockCall(pricing, quoteSelector, quote);
        decision.dataFresh = false;
        vm.mockCall(engine, preview, abi.encode(decision));
        assertFalse(pc.acceptsMinimumDeposit(), "current prices cannot replace a fresh decision");
        decision.dataFresh = true;
        decision.inRange = true; // Saved at the checkpoint. The live tick is zero.
        decision.currentTickLower = 0;
        vm.mockCall(engine, preview, abi.encode(decision));
        assertFalse(pc.acceptsMinimumDeposit(), "lower boundary");
        decision.currentTickLower = -10;
        decision.currentTickUpper = 0;
        vm.mockCall(engine, preview, abi.encode(decision));
        assertFalse(pc.acceptsMinimumDeposit(), "upper boundary");
        decision.currentTickUpper = -1;
        vm.mockCall(engine, preview, abi.encode(decision));
        assertFalse(pc.acceptsMinimumDeposit(), "outside the NFT range");
        decision.currentTickLower = 0;
        decision.currentTickUpper = 0;
        decision.targetTickLower = -10;
        decision.targetTickUpper = 10;
        vm.mockCall(engine, preview, abi.encode(decision));
        assertFalse(pc.acceptsMinimumDeposit(), "missing initial mint decision");
        decision.reason = IRangeStrategyEngine.ReasonCode.INITIAL_MINT_REQUIRED;
        vm.mockCall(engine, preview, abi.encode(decision));
        vm.mockCall(range, abi.encodeCall(IPauseRange.getOwnerPositions, ()), abi.encode(new uint256[](0)));
        assertTrue(pc.acceptsMinimumDeposit(), "fresh initial mint is possible");
        vm.mockCall(range, abi.encodeCall(IPauseRange.getOwnerPositions, ()), abi.encode(new uint256[](1)));
        assertFalse(pc.acceptsMinimumDeposit(), "an existing NFT cannot use an initial mint quote");
        decision.currentTickLower = -10;
        decision.currentTickUpper = 10;
        decision.reason = IRangeStrategyEngine.ReasonCode.NONE;
        vm.mockCall(engine, preview, abi.encode(decision));
        // Both live and cached feeds agree. Only STABLE must reject an actual depeg.
        bytes memory depeg = abi.encode(uint128(1e8),uint128(97e6),uint160(0),int24(0),uint64(vm.getBlockTimestamp()),true);
        vm.mockCall(range, abi.encodeWithSignature("priceCache()"), depeg);
        vm.mockCall(pricing, quoteSelector, depeg);
        vm.mockCall(gate, abi.encodeWithSelector(IPoolMarketRisk.validateAdditionalCapital.selector), abi.encode(uint256(25e8),uint256(1e8),uint256(97e6)));
        assertTrue(pc.acceptsMinimumDeposit());
        vm.mockCall(engine, abi.encodeWithSignature("profile()"), abi.encode(IRangeStrategyEngine.StrategyProfile.STABLE));
        assertFalse(pc.acceptsMinimumDeposit());
        bytes memory boundary = abi.encode(uint128(98e6),uint128(1e8),uint160(0),int24(0),uint64(vm.getBlockTimestamp()),true);
        vm.mockCall(range, abi.encodeWithSignature("priceCache()"), boundary);
        vm.mockCall(pricing, quoteSelector, boundary);
        assertTrue(pc.acceptsMinimumDeposit());
        vm.mockCall(range, abi.encodeWithSignature("priceCache()"), quote);
        vm.mockCall(pricing, quoteSelector, quote);
        assertTrue(pc.acceptsMinimumDeposit());
        vm.mockCallRevert(gate, marketCheck, "market full");
        vm.expectRevert(bytes("market full")); pc.acceptsMinimumDeposit();
        vm.mockCall(gate, marketCheck, abi.encode(uint256(25e8),uint256(1e8),uint256(1e8)));
        vm.mockCall(engine, abi.encodeWithSignature("hedgeManager()"), abi.encode(hedge));
        vm.mockCall(vault, abi.encodeWithSignature("dnMaxDepositUsd()"), abi.encode(5e8));
        vm.mockCall(hedge, abi.encodeWithSignature("paused()"), abi.encode(true));
        assertFalse(pc.acceptsMinimumDeposit());
        vm.mockCall(hedge, abi.encodeWithSignature("paused()"), abi.encode(false));
        // The registry skips a DN peer if its installed hedge/reserves cannot be read.
        vm.expectRevert(); pc.acceptsMinimumDeposit();
        bytes memory changedQuote = abi.encode(uint128(1e8),uint128(1e8+1),uint160(0),int24(0),uint64(vm.getBlockTimestamp()),true);
        vm.mockCall(pricing, quoteSelector, changedQuote);
        assertFalse(pc.acceptsMinimumDeposit());
        vm.mockCall(range, abi.encodeWithSignature("priceCache()"), changedQuote);
        // At a non-unit USD price the smallest legal USDC amount can exceed the USD minimum.
        assertFalse(pc.acceptsMinimumDeposit());
        vm.mockCall(pricing, quoteSelector, quote);
        vm.mockCall(range, abi.encodeWithSignature("priceCache()"), quote);
        vm.warp(vm.getBlockTimestamp() + 301);
        assertFalse(pc.acceptsMinimumDeposit());
    }

    function testLateSafeClosurePreservesTerminalRetirement() public {
        address vault = makeAddr("vault");
        address manager = makeAddr("manager");
        address engine = makeAddr("engine");
        vm.etch(vault, hex"00"); vm.etch(manager, hex"00"); vm.etch(engine, hex"00");
        vm.mockCall(vault, abi.encodeWithSignature("pauseController()"), abi.encode(address(pc)));
        vm.mockCall(vault, abi.encodeWithSignature("installationSealed()"), abi.encode(false));
        pc.bindVault(vault);
        pc.installGovernance(address(this),address(this),address(this),address(this),address(this));
        vm.mockCall(vault, abi.encodeWithSignature("totalShares()"), abi.encode(uint256(0)));
        vm.mockCall(vault, abi.encodeWithSignature("getPendingDepositsCount()"), abi.encode(uint256(0)));
        vm.mockCall(vault, abi.encodeWithSignature("rangeManager()"), abi.encode(manager));
        vm.mockCall(manager, abi.encodeWithSignature("getOwnerPositions()"), abi.encode(new uint256[](0)));
        vm.mockCall(manager, abi.encodeWithSignature("strategyEngine()"), abi.encode(engine));
        vm.mockCall(engine, abi.encodeWithSignature("hedgeManager()"), abi.encode(address(0)));
        vm.startPrank(vault);
        pc.applyLifecycleFromVault(0, bytes32(0));
        pc.applyLifecycleFromVault(1, bytes32("retire"));
        pc.applyLifecycleFromVault(2, bytes32(0));
        vm.stopPrank();
        pc.closeForSafety(1, bytes32("late notice"));
        assertEq(pc.lifecycle(), 2);
        assertTrue(pc.inflowsPaused());
        assertFalse(pc.withdrawalsPaused());
        assertFalse(pc.exitOnly());
    }

    function testWithdrawalPauseBoundsAndRecoveryWindow() public {
        vm.expectRevert(); pc.pauseWithdrawalsFor(1 hours - 1);
        vm.expectRevert(); pc.pauseWithdrawalsFor(48 hours + 1);
        pc.pauseWithdrawalsFor(1 hours); vm.expectRevert(); pc.pauseWithdrawalsFor(1 hours);
        vm.warp(vm.getBlockTimestamp() + 1 hours); assertFalse(pc.withdrawalsPaused());
        vm.expectRevert(); pc.pauseWithdrawalsFor(1 hours);
        vm.warp(vm.getBlockTimestamp() + 24 hours); pc.pauseWithdrawalsFor(1 hours);
    }
    function testEarlyResumeDoesNotAllowImmediateNewPause() public {
        pc.pauseWithdrawals(); pc.unpauseWithdrawals(); assertFalse(pc.withdrawalsPaused());
        vm.expectRevert(); pc.pauseWithdrawals();
        vm.warp(vm.getBlockTimestamp() + 24 hours); pc.pauseWithdrawals();
    }
    function testExitOnlyIsIrreversibleAndLeavesWithdrawalRecoveryOpen() public {
        pc.activateExitOnly(); assertTrue(pc.inflowsPaused()); assertFalse(pc.withdrawalsPaused());
        vm.expectRevert(PauseController.E_PAUSED.selector); pc.requireInflowsActive();
        pc.requireWithdrawalsActiveAfter(vm.getBlockTimestamp());
        vm.expectRevert(); pc.unpauseInflows(); vm.expectRevert(); pc.activateExitOnly();
    }
    function testOnlySafeCanUseCircuitBreakers() public {
        vm.prank(address(0x123)); vm.expectRevert(); pc.activateExitOnly();
        vm.prank(address(0x123)); vm.expectRevert(); pc.pauseWithdrawals();
    }
    function testInflowsPauseExpiresAndCooldownRemainsImmutable() public {
        vm.expectRevert();pc.pauseInflowsFor(1 hours-1);
        vm.expectRevert();pc.pauseInflowsFor(7 days+1);
        pc.pauseInflowsFor(1 hours);assertTrue(pc.inflowsPaused());
        vm.expectRevert();pc.pauseInflowsFor(1 hours);
        vm.warp(vm.getBlockTimestamp()+1 hours);assertFalse(pc.inflowsPaused());
        pc.pauseInflowsFor(7 days);pc.unpauseInflows();assertFalse(pc.inflowsPaused());
        assertEq(pc.depositCooldown(),4 hours);
        vm.expectRevert(PauseController.E_COOLDOWN.selector);pc.requireWithdrawalsActiveAfter(vm.getBlockTimestamp());
        pc.requireWithdrawalsActiveAfter(vm.getBlockTimestamp()-4 hours);
    }
    function testEmergencyDepositsRemainBlockedUntilSafeResumes() public {
        pc.pauseInflowsFor(1 hours);
        pc.pauseInflows();
        pc.pauseInflows(); // Repeated emergency batches are harmless.
        assertTrue(pc.emergencyDepositsBlocked());
        vm.warp(vm.getBlockTimestamp() + 3650 days);
        assertTrue(pc.inflowsPaused());
        assertFalse(pc.withdrawalsPaused());
        assertFalse(pc.exitOnly());
        assertEq(pc.lifecycle(), 0);
        pc.requireWithdrawalsActiveAfter(0);
        vm.expectRevert(PauseController.E_PAUSED.selector); pc.requireInflowsActive();
        vm.expectRevert(PauseController.E_ACTIVE.selector); pc.pauseInflowsFor(1 hours);
        vm.prank(address(0x123)); vm.expectRevert(); pc.unpauseInflows();
        pc.unpauseInflows();
        assertFalse(pc.emergencyDepositsBlocked());
        pc.requireInflowsActive();
    }
    function testWithdrawalExpiryAndResumeNeverClearDepositProtection() public {
        pc.pauseInflows();
        pc.pauseWithdrawals();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        assertFalse(pc.withdrawalsPaused());
        assertTrue(pc.emergencyDepositsBlocked());
        pc.requireWithdrawalsActiveAfter(0);
        vm.expectRevert(); pc.pauseWithdrawals();
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        pc.pauseWithdrawals(); pc.unpauseWithdrawals();
        assertTrue(pc.inflowsPaused());
        assertTrue(pc.emergencyDepositsBlocked());
        pc.requireWithdrawalsActiveAfter(0);
    }
    function testOnlySafeMayBlockAndNoOtherStateCanPreventProtection() public {
        vm.prank(address(0x123)); vm.expectRevert(); pc.pauseInflows();
        pc.activateExitOnly();
        pc.pauseInflows();
        assertTrue(pc.emergencyDepositsBlocked());
        vm.expectRevert(); pc.unpauseInflows();
        assertTrue(pc.exitOnly());
    }
}

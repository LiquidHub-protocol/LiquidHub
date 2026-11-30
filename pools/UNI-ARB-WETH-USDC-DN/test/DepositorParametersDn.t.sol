// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./RangeStrategyEngineDn.t.sol";
import "../contracts/src/AaveHedgeManager.sol";
import "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

contract DepositorHedgeToken is ERC20 {
    constructor() ERC20("Test", "T") {}
}

contract DepositorAaveConfigurationMock {
    uint256 public configuration = 8000 | (8500 << 16) | (uint256(1) << 56);

    function setConfiguration(uint256 value) external {
        configuration = value;
    }

    function getConfiguration(address) external view returns (uint256) {
        return configuration;
    }

    function getUserAccountData(address) external pure returns (uint256, uint256, uint256, uint256, uint256, uint256) {
        return (0, 0, 0, 0, 0, type(uint256).max);
    }
}

contract DepositorParametersDnTest is Test {
    RangeStrategyEngine internal engine;
    AaveHedgeManager internal hedge;
    DnStrategyRangeManagerMock internal rangeManager;
    DnStrategyPoolMock internal market;
    DepositorAaveConfigurationMock internal aave;
    address internal voter = address(0x7711);
    bool public installationSealed;

    function owner() external view returns (address) {
        return address(this);
    }

    function depositorVoting() external view returns (address) {
        return voter;
    }

    function setUp() public {
        vm.warp(1_000_000);
        vm.etch(voter, hex"00");
        market = new DnStrategyPoolMock();
        DnStrategyPositionManagerMock positionManager = new DnStrategyPositionManagerMock();
        rangeManager = new DnStrategyRangeManagerMock(address(this), market, new DnStrategyTokenMock(), positionManager);
        aave = new DepositorAaveConfigurationMock();
        DepositorHedgeToken stable = new DepositorHedgeToken();
        DepositorHedgeToken volatile = new DepositorHedgeToken();
        DnStrategyTreasuryMock treasury = new DnStrategyTreasuryMock();
        hedge = new AaveHedgeManager(
            address(this),
            address(this),
            address(aave),
            address(stable),
            address(volatile),
            address(stable),
            address(new DepositorHedgeToken()),
            address(0x555),
            500
        );
        hedge.setAdjustHedgeConfig(
            [address(rangeManager), address(treasury), address(positionManager), address(market)],
            [uint16(300), 100, 15000, 8500]
        );
        engine = new RangeStrategyEngine(
            address(rangeManager),
            address(hedge),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL,
            _config()
        );
        vm.mockCall(address(rangeManager), abi.encodeWithSignature("strategyEngine()"), abi.encode(address(engine)));
        engine.installDepositorVoting(voter);
        hedge.installDepositorVoting(voter);
        hedge.sealInstallation();
        installationSealed = true;
    }

    function _config() internal pure returns (RangeStrategyEngine.InitialConfig memory cfg) {
        cfg = RangeStrategyEngine.InitialConfig({
            epochSeconds: 3600,
            tacticalHorizonSeconds: 900,
            strategicHorizonSeconds: 3600,
            decisionValiditySeconds: 3600,
            rebalanceCooldownSeconds: 28800,
            maxOutOfRangeSeconds: 7200,
            fallbackRangeUpTicks: 600,
            fallbackRangeDownTicks: 600,
            minHalfRangeTicks: 300,
            maxHalfRangeTicks: 2400,
            maxSkewBps: 2500,
            minEdgeBps: 300,
            tailRiskBps: 2500,
            learningInfluenceBps: 2000,
            maxLearningInfluenceBps: 2500,
            maxCenterMoveBps: 5000,
            maxWidthChangeBps: 5000,
            transitionCostBps: 20,
            dnMinStressHfBps: 12500,
            dnHedgeOnlyMinEdgeBps: 1000,
            dnMinHedgeDeltaBps: 100
        });
    }

    function _apply(uint8 parameter, uint32 value) internal {
        if (parameter == 4) {
            uint256 hedgeRevision = hedge.depositorConfigurationRevision();
            uint256 engineRevision = engine.depositorConfigurationRevision();
            vm.prank(voter);
            hedge.applyDepositorParameter(4, value, hedgeRevision);
            vm.prank(voter);
            engine.invalidateDepositorDecision(engineRevision);
        } else {
            uint256 revision = engine.depositorConfigurationRevision();
            vm.prank(voter);
            engine.applyDepositorParameter(parameter, value, revision);
        }
    }

    function _setIfDifferent(uint8 parameter, uint32 value) internal {
        uint32 current;
        if (parameter == 4) current = hedge.operationalHfBufferBps();
        else (current,,,) = engine.depositorParameter(parameter);
        if (current != value) _apply(parameter, value);
    }

    function testEveryDnConfigurationGridIsAcceptedUnderReceivedStressAndAaveLimits() public {
        uint256 configurations;
        for (uint32 edge = 200; edge <= 500; edge += 50) {
            for (uint32 delay = 14400; delay <= 43200; delay += 7200) {
                for (uint32 learning = 1000; learning <= 2500; learning += 500) {
                    for (uint32 skew = 1500; skew <= 2500; skew += 500) {
                        for (uint32 buffer = 3000; buffer <= 9000; buffer += 1000) {
                            _setIfDifferent(0, edge);
                            _setIfDifferent(1, delay);
                            _setIfDifferent(2, learning);
                            _setIfDifferent(3, skew);
                            _setIfDifferent(4, buffer);
                            assertEq(hedge.operationalHfTargetBps(), 15000 + buffer);
                            assertEq(hedge.hfRepairTriggerBps(), 14000);
                            ++configurations;
                        }
                    }
                }
            }
        }
        assertEq(configurations, 2940);
    }

    function testEveryDnVoteInvalidatesTheOldDecisionAndRefreshesTheSameEpoch() public {
        uint32[5] memory values = [uint32(350), 14400, 1500, 2000, 3000];
        IRangeStrategyEngine.Decision memory previous = engine.checkpointMarketState();
        for (uint8 parameter; parameter < 5; ++parameter) {
            _apply(parameter, values[parameter]);
            assertTrue(engine.checkpointDue());
            IRangeStrategyEngine.Decision memory stale = engine.previewDecision();
            assertFalse(stale.dataFresh);
            assertEq(stale.decisionHash, bytes32(0));
            vm.expectRevert(RangeStrategyEngine.DecisionMismatch.selector);
            engine.validateDecision(previous.decisionHash);
            IRangeStrategyEngine.Decision memory updated = engine.checkpointMarketState();
            assertFalse(engine.checkpointDue());
            assertTrue(updated.decisionHash != previous.decisionHash);
            assertEq(updated.epoch, previous.epoch);
            assertEq(hedge.hfRepairTriggerBps(), 14000);
            if (parameter == 4) assertEq(hedge.operationalHfTargetBps(), 18000);
            previous = updated;
        }
    }

    function testHfCanMoveBothDirectionsButSafeCannotReplaceVote() public {
        _apply(4, 3000);
        assertEq(hedge.operationalHfTargetBps(), 18000);
        _apply(4, 5000);
        assertEq(hedge.operationalHfTargetBps(), 20000);
        _apply(4, 9000);
        assertEq(hedge.operationalHfTargetBps(), 24000);
        _apply(4, 3000);
        assertEq(hedge.operationalHfTargetBps(), 18000);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.setOperationalHfBufferBps(9000);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.setAdjustHedgeConfig(
            [address(rangeManager), address(0x1), address(0x2), address(market)], [uint16(300), 100, 16000, 8500]
        );
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.setHfRepairConfig(14500, 25e8);
        assertEq(hedge.reserveHfTargetBps(), 15000);
    }

    function testHfGridRejectsOutsideBoundsAndOffStepAndWrongParameter() public {
        uint32[5] memory bad = [uint32(2999), 9001, 3500, 8500, type(uint32).max];
        for (uint256 i; i < bad.length; ++i) {
            uint256 revision = hedge.depositorConfigurationRevision();
            vm.prank(voter);
            vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
            hedge.applyDepositorParameter(4, bad[i], revision);
        }
        vm.prank(voter);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.applyDepositorParameter(3, 3000, 1);
    }

    function testHfAuthorityAndRevisionAndImmutableInstallation() public {
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.applyDepositorParameter(4, 3000, 1);
        _apply(4, 3000);
        vm.prank(voter);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.applyDepositorParameter(4, 4000, 1);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.installDepositorVoting(voter);
    }

    function testLiveAaveConfigurationCanObjectivelyRejectAnUnsafeLowerTarget() public {
        assertTrue(hedge.depositorHfTargetCompatible(3000));
        aave.setConfiguration(4000 | (8500 << 16) | (uint256(1) << 56));
        assertFalse(hedge.depositorHfTargetCompatible(3000));
        assertTrue(hedge.depositorHfTargetCompatible(9000));
        vm.prank(voter);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.applyDepositorParameter(4, 3000, 1);
        _apply(4, 9000);
        assertEq(hedge.operationalHfTargetBps(), 24000);
        aave.setConfiguration(0);
        assertFalse(hedge.depositorHfTargetCompatible(8000));
        vm.prank(voter);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.applyDepositorParameter(4, 8000, 2);
    }

    function testHfCompatibilityDistinguishesMissingDataFromAConfirmedRiskLimit() public {
        address usdc = address(hedge.usdc());
        bytes memory query = abi.encodeCall(aave.getConfiguration, (usdc));
        vm.mockCallRevert(address(aave), query, bytes("unavailable"));
        vm.expectRevert();
        hedge.depositorHfTargetCompatible(3000);
        vm.prank(voter);
        vm.expectRevert();
        hedge.applyDepositorParameter(4, 3000, 1);
        assertEq(hedge.operationalHfTargetBps(), 20000);
        assertEq(hedge.hfRepairTriggerBps(), 14000);
        assertEq(hedge.depositorConfigurationRevision(), 1);
        vm.clearMockedCalls();
        // Restore the normal strategy binding installed by the fixture.
        vm.mockCall(address(rangeManager), abi.encodeWithSignature("strategyEngine()"), abi.encode(address(engine)));
        assertTrue(hedge.depositorHfTargetCompatible(3000));
        _apply(4, 3000);
        assertEq(hedge.operationalHfTargetBps(), 18000);
        assertEq(hedge.hfRepairTriggerBps(), 14000);
    }

    function testHfCompatibilityEnforcesTheSameStressLimitAsApplication() public {
        vm.mockCall(address(engine), abi.encodeCall(engine.depositorStressParameters, ()), abi.encode(uint16(18000), uint16(2500)));
        assertFalse(hedge.depositorHfTargetCompatible(3000));
        assertTrue(hedge.depositorHfTargetCompatible(9000));
        vm.prank(voter);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.applyDepositorParameter(4, 3000, 1);
        _apply(4, 9000);
        assertEq(hedge.operationalHfTargetBps(), 24000);
        assertEq(hedge.hfRepairTriggerBps(), 14000);
    }

    function testReferenceRepairBoundaryAndStressArithmetic() public view {
        assertEq(hedge.reserveHfTargetBps(), 15000);
        assertEq(hedge.hfRepairTriggerBps(), 14000);
        assertEq(uint256(12500) * 12500 / 10000, 15625);
        assertEq(uint256(18000) * 10000 / 12500, 14400);
        assertEq(uint256(20000) * 10000 / 12500, 16000);
        assertEq(uint256(24000) * 10000 / 12500, 19200);
        assertEq(uint256(24000) * 10000 / 20000, 12000);
    }

    function testTailRiskAndOrdinaryHedgeCooldownStayOutsideVote() public {
        (uint16 stress, uint16 tail) = engine.depositorStressParameters();
        uint32 cooldown = hedge.hedgeAdjustCooldown();
        _apply(0, 500);
        _apply(1, 43200);
        _apply(2, 2500);
        _apply(3, 1500);
        _apply(4, 3000);
        (uint16 afterStress, uint16 afterTail) = engine.depositorStressParameters();
        assertEq(stress, afterStress);
        assertEq(tail, afterTail);
        assertEq(hedge.hedgeAdjustCooldown(), cooldown);
        uint256 revision = engine.depositorConfigurationRevision();
        vm.prank(voter);
        vm.expectRevert(RangeStrategyEngine.InvalidConfiguration.selector);
        engine.applyDepositorParameter(5, 100, revision);
    }

    function _newFactoryHedge()
        internal
        returns (AaveHedgeManager fresh, address[4] memory addrs, uint16[4] memory params)
    {
        installationSealed = false;
        DnStrategyTreasuryMock treasury = new DnStrategyTreasuryMock();
        fresh = new AaveHedgeManager(
            address(this),
            address(this),
            address(aave),
            address(hedge.usdc()),
            address(hedge.weth()),
            address(hedge.aTokenUsdc()),
            address(hedge.variableDebtWeth()),
            address(0x555),
            500
        );
        RangeStrategyEngine nextEngine = new RangeStrategyEngine(
            address(rangeManager),
            address(fresh),
            address(treasury),
            IRangeStrategyEngine.StrategyProfile.DELTA_NEUTRAL,
            _config()
        );
        nextEngine.installDepositorVoting(voter);
        vm.mockCall(address(rangeManager), abi.encodeWithSignature("strategyEngine()"), abi.encode(address(nextEngine)));
        addrs = [address(rangeManager), address(treasury), address(rangeManager.positionManager()), address(market)];
        params = [uint16(300), 100, 15000, 8500];
    }

    function testFactoryBootstrapIsAtomicAndDisappearsAfterSealWithoutChangingSafe() public {
        (AaveHedgeManager fresh, address[4] memory addrs, uint16[4] memory params) = _newFactoryHedge();
        fresh.installFromFactory(addrs, params, voter, 600, 14400);
        assertTrue(fresh.installationSealed());
        assertEq(fresh.safe(), address(this));
        assertEq(fresh.depositorVoting(), voter);
        assertEq(fresh.hfRepairTriggerBps(), 14000);
        // The factory configuration now enforces the HedgeManager seal before
        // reaching the already-bound voting policy. Require this exact guard.
        vm.expectRevert(abi.encodeWithSelector(AutonomousCheck.selector, bytes4(0x9a247fa1)));
        fresh.installFromFactory(addrs, params, voter, 600, 14400);
        assertTrue(fresh.installationSealed());
        assertEq(fresh.safe(), address(this));
        assertEq(fresh.depositorVoting(), voter);
        assertEq(fresh.adjustHedgeBps(), params[0]);
        assertEq(fresh.criticalHedgeBps(), 600);
        assertEq(fresh.hedgeAdjustCooldown(), 14400);
        assertEq(fresh.hfRepairTriggerBps(), 14000);
    }

    function testFactoryBootstrapRejectsUnrelatedCallerSealedVaultAndWrongVoting() public {
        (AaveHedgeManager fresh, address[4] memory addrs, uint16[4] memory params) = _newFactoryHedge();
        vm.prank(address(0xbad));
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        fresh.installFromFactory(addrs, params, voter, 600, 14400);
        installationSealed = true;
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        fresh.installFromFactory(addrs, params, voter, 600, 14400);
        installationSealed = false;
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        fresh.installFromFactory(addrs, params, address(0xbad), 600, 14400);
        assertEq(fresh.depositorVoting(), address(0));
        assertFalse(fresh.installationSealed());
    }

    function testFactoryBootstrapFailureRollsBackConfigurationAndPermissions() public {
        (AaveHedgeManager fresh, address[4] memory addrs, uint16[4] memory params) = _newFactoryHedge();
        aave.setConfiguration(0);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        fresh.installFromFactory(addrs, params, voter, 600, 14400);
        assertEq(fresh.rangeManager(), address(0));
        assertEq(fresh.depositorVoting(), address(0));
        assertFalse(fresh.installationSealed());
    }
}

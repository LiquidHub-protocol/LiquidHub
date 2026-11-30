// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {NativeFactoryFixture, StandardVault, AaveHedgeManager} from "./NativeFactoryFixture.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {NativeV3Dossier} from "../src/NativeV3Dossier.sol";
import {NativeV3StartupValidation,IStartupMarket} from "../src/NativeV3StartupValidation.sol";
import {MultiUserVault as DNVault} from "dn/MultiUserVault.sol";

contract NativeStandardFactoryForkTest is NativeFactoryFixture {
    function setUp() public {
        _setUpNative(G.Profile.EXPOSED);
    }

    function testNativeStandardRealCreateAndPublicActivation() public {
        _deploySuite();
        _assertCompanyFeeRecipient();
        assertTrue(StandardVault(payable(suite.vault)).installationSealed());
        assertEq(StandardVault(payable(suite.vault)).owner(), founder);
        assertEq(journal.sourceCount(), 2);
        assertTrue(catalogue.isActivatedVault(suite.vault));
        assertTrue(registry.isRegistered(suite.vault));
        assertTrue(registry.isDepositorVotingPool(suite.vault, suite.engine, suite.hedge, config.modelId));
        (address installedEngine,,,,,,,) = voting.pools(suite.vault);
        assertEq(installedEngine, suite.engine);
        assertEq(treasury.sourceOf(suite.rebate), suite.vault);
        assertTrue(gov.installationFinalized(suite.vault));
        assertTrue(catalogue.finalizedInstallation(config.instanceId));
        assertEq(catalogue.activatedModelCount(config.modelId), 1);
        assertEq(
            factory.installationDigest(config.instanceId),
            catalogue.authorization(config.instanceId).request.installationHash
        );
    }

    function testExposedFactoryCommissionChoices() public {
        _assertCommissionChoices(G.Profile.EXPOSED);
    }

    function testFinishRechecksCurrentEpochBeforeSealingOrRegisteringTheVault() public {
        _stageSecuritySuite();
        NativeV3Dossier.Strategy memory s = abi.decode(config.strategyConfig,(NativeV3Dossier.Strategy));
        uint32 endAgo = uint32(vm.getBlockTimestamp() % s.epoch);
        uint32[] memory windows = new uint32[](3);
        windows[0] = endAgo + s.strategic; windows[1] = endAgo + s.tactical; windows[2] = endAgo;
        vm.mockCallRevert(config.dexPool,abi.encodeCall(IStartupMarket.observe,(windows)),bytes("OLD"));
        vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
        factory.finish(config.instanceId);
        assertFalse(StandardVault(payable(suite.vault)).installationSealed());
        assertFalse(registry.isRegistered(suite.vault));
        vm.clearMockedCalls();
        vm.mockCall(config.feed1,abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1),int256(1e8),uint256(1),uint256(1),uint80(1)));
        vm.expectRevert(NativeV3StartupValidation.StartupMarketUnavailable.selector);
        factory.finish(config.instanceId);
        assertFalse(registry.isRegistered(suite.vault));
        vm.clearMockedCalls();
        factory.finish(config.instanceId);
        assertTrue(registry.isRegistered(suite.vault));
    }

    function testUnreceivedCreationPrefixCannotConsumePermit() public {
        bytes memory bad = creationCodes[0];
        bad[bad.length - 1] = bytes1(uint8(bad[bad.length - 1]) ^ 1);
        vm.expectRevert();
        factory.start(config.instanceId, abi.encode(config), bad, componentProofs[0]);
        assertEq(uint8(catalogue.authorization(config.instanceId).state), uint8(G.InstanceState.Available));
    }

    function testVolatilePairCannotUseStableProfile() public {
        vm.expectRevert();
        validator.validateConfiguration(abi.encode(config), G.Profile.STABLE);
    }

    function testDifferentConfigurationCannotUseVote() public {
        config.maxDepositUsdE8 += 1;
        vm.expectRevert();
        factory.start(config.instanceId, abi.encode(config), creationCodes[0], componentProofs[0]);
    }
}

contract NativeDNFactoryForkTest is NativeFactoryFixture {
    function testDnFactoryCommissionChoices() public {
        _assertCommissionChoices(G.Profile.DN);
    }
    function testNativeDNRejectsVolatileCollateralBeforeCreate() public {
        config.token1 = WETH;
        vm.expectRevert(bytes4(keccak256("UnsupportedDNCollateral()")));
        validator.validateConfiguration(abi.encode(config), G.Profile.DN);
        assertEq(factory.installers(config.instanceId), address(0));
    }

    function setUp() public {
        _setUpNative(G.Profile.DN);
    }

    function testNativeDNRealCreateAndPublicActivation() public {
        _deploySuite();
        _assertCompanyFeeRecipient();
        assertTrue(StandardVault(payable(suite.vault)).installationSealed());
        assertTrue(suite.hedge.code.length > 0);
        assertEq(StandardVault(payable(suite.vault)).owner(), founder);
        assertTrue(catalogue.isActivatedVault(suite.vault));
        assertTrue(registry.isRegistered(suite.vault));
        assertTrue(registry.isDepositorVotingPool(suite.vault, suite.engine, suite.hedge, config.modelId));
        (address installedEngine,,,,,,,) = voting.pools(suite.vault);
        assertEq(installedEngine, suite.engine);
        assertEq(treasury.sourceOf(suite.rebate), suite.vault);
        assertTrue(gov.installationFinalized(suite.vault));
        assertTrue(catalogue.finalizedInstallation(config.instanceId));
        assertEq(catalogue.activatedModelCount(config.modelId), 1);
        assertEq(AaveHedgeManager(suite.hedge).adjustHedgeBps(), 2000);
        assertEq(DNVault(payable(suite.vault)).dnPostCheckMaxDriftBps(), NativeV3Dossier.DN_POST_DEPOSIT_MAX_DRIFT_BPS);
        assertEq(AaveHedgeManager(suite.hedge).criticalHedgeBps(), 2475);
        assertEq(AaveHedgeManager(suite.hedge).hedgeAdjustCooldown(), 14400);
    }

    function testCriticalAndCooldownArePartOfModelAndExactInstanceCommitment() public {
        bytes32 economics = validator.economicHash(config);
        config.hedgeCriticalBps = 2500;
        assertTrue(validator.economicHash(config) != economics);
        vm.expectRevert();
        factory.start(config.instanceId, abi.encode(config), creationCodes[0], componentProofs[0]);
        config.hedgeCriticalBps = 2475;
        config.hedgeAdjustCooldown = 18000;
        assertTrue(validator.economicHash(config) != economics);
        vm.expectRevert();
        factory.start(config.instanceId, abi.encode(config), creationCodes[0], componentProofs[0]);
    }

    function testFactoryRejectsCriticalHysteresisAndCooldownOutsideReceivedSafetyDomain() public {
        config.hedgeCriticalBps = 2249;
        vm.expectRevert();
        validator.validateConfiguration(abi.encode(config), G.Profile.DN);
        config.hedgeCriticalBps = 2475;
        config.hedgeAdjustCooldown = 86401;
        vm.expectRevert();
        validator.validateConfiguration(abi.encode(config), G.Profile.DN);
    }
}

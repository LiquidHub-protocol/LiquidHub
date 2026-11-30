// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {NativeFactoryFixture} from "./NativeFactoryFixture.sol";
import {NativeStableFactoryFixture} from "./NativeStableFactory.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";

contract NativeStandardIntegrationSecurityForkTest is NativeFactoryFixture {
    function testFactorySafeBlocksDepositsIndefinitelyWithoutGovernanceOverride() public { _assertPersistentDepositProtection(); }
    function setUp() public {
        _setUpNative(G.Profile.EXPOSED);
    }

    function testTreasuryFirstSourceRollsBackWhenFinalActivationFails() public {
        _stageSecuritySuite();
        bytes memory reason = abi.encodeWithSignature("Error(string)", "activation unavailable");
        vm.mockCallRevert(address(catalogue), abi.encodeWithSelector(catalogue.activate.selector), reason);
        vm.expectRevert(reason);
        factory.finish(config.instanceId);
        assertFalse(treasury.revenueSourceSealed(suite.vault));
        assertEq(treasury.sourceOf(suite.rebate),address(0));
    }

    function testPublicTreasuryPreinstallationCannotBlockFinish() public {
        _assertSourceSealedOnlyAtFinish();
    }

    function testCompanyIntegrationSurvivesExpiredCatalogueRoute() public {
        _assertPermanentCompanyIntegration();
    }
}

contract NativeDNIntegrationSecurityForkTest is NativeFactoryFixture {
    function testFactorySafeBlocksDepositsIndefinitelyWithoutGovernanceOverride() public { _assertPersistentDepositProtection(); }
    function setUp() public {
        _setUpNative(G.Profile.DN);
    }

    function testPublicTreasuryPreinstallationCannotBlockFinish() public {
        _assertSourceSealedOnlyAtFinish();
    }

    function testCompanyIntegrationSurvivesExpiredCatalogueRoute() public {
        _assertPermanentCompanyIntegration();
    }
}

contract NativeStableIntegrationSecurityForkTest is NativeStableFactoryFixture {
    function testFactorySafeBlocksDepositsIndefinitelyWithoutGovernanceOverride() public { _assertPersistentDepositProtection(); }
    function setUp() public {
        _setUpNative(G.Profile.STABLE);
    }

    function testPublicTreasuryPreinstallationCannotBlockFinish() public {
        _assertSourceSealedOnlyAtFinish();
    }

    function testCompanyIntegrationSurvivesExpiredCatalogueRoute() public {
        _assertPermanentCompanyIntegration();
    }
}

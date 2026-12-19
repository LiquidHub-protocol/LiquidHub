// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MultiUserVault as Vault} from "standard/MultiUserVault.sol";
import {RangeManager as Manager} from "standard/RangeManager.sol";
import {MultiUserVault as DnVault} from "dn/MultiUserVault.sol";
import {RangeManager as DnManager} from "dn/RangeManager.sol";
import {MultiUserVault as StableVault} from "stable/MultiUserVault.sol";
import {RangeManager as StableManager} from "stable/RangeManager.sol";

/// The Vault, RangeManager and linked sealing policy are real for each native model.
/// Independent installation dependencies return their already-validated bindings locally.
contract ExecutorSealTest is Test {
    address private constant TOKEN0 = address(0x1000);
    address private constant TOKEN1 = address(0x2000);
    address private constant FACTORY = address(0x3000);
    address private constant POOL = address(0x4000);
    address private constant MODULE = address(0x5000);
    address private constant ENGINE = address(0x6000);
    address private constant HEDGE = address(0x7000);
    address private constant PAUSE = address(0x8000);
    address private constant TREASURY = address(0x9000);
    address private constant SIGNER = address(0xA000);

    function _creation(bytes memory code, bytes memory args) private returns (address deployed) {
        bytes memory initCode = bytes.concat(code, args);
        assembly ("memory-safe") {
            deployed := create(0, add(initCode, 32), mload(initCode))
            if iszero(deployed) {
                let reason := mload(0x40)
                returndatacopy(reason, 0, returndatasize())
                revert(reason, returndatasize())
            }
        }
    }

    function _returns(address peer, string memory signature, bytes memory result) private {
        vm.mockCall(peer, abi.encodePacked(bytes4(keccak256(bytes(signature)))), result);
    }

    function _install(uint8 profile) private returns (Vault vault, Manager manager) {
        bool dn = profile == 1;
        bytes memory vaultCode = dn ? type(DnVault).creationCode : profile == 2 ? type(StableVault).creationCode : type(Vault).creationCode;
        bytes memory managerCode = dn ? type(DnManager).creationCode : profile == 2 ? type(StableManager).creationCode : type(Manager).creationCode;
        vault = Vault(payable(_creation(vaultCode, abi.encode(address(1), TOKEN0, TOKEN1, PAUSE, TREASURY, 1000, 1))));
        _returns(FACTORY, "getPool(address,address,uint24)", abi.encode(POOL));
        _returns(TOKEN0, "allowance(address,address)", abi.encode(uint256(0)));
        _returns(TOKEN1, "allowance(address,address)", abi.encode(uint256(0)));
        _returns(TOKEN0, "approve(address,uint256)", abi.encode(true));
        _returns(TOKEN1, "approve(address,uint256)", abi.encode(true));
        bytes memory args = abi.encode(address(vault), PAUSE, address(1), FACTORY,
            TOKEN0, TOKEN1, uint24(500), uint8(18), uint8(18), address(1));
        if (profile == 2) args = bytes.concat(args, abi.encode(address(2))); // Stable swap bridge.
        manager = Manager(_creation(managerCode, bytes.concat(args, abi.encode(TREASURY, 10_000))));
        vault.setRangeManager(address(manager));
        if (dn) DnVault(payable(address(vault))).setHedgeManager(HEDGE);
        vault.setBotModule(MODULE);
        vault.setupRangeManagerSafeAuthorization();
        _returns(MODULE, "botAddress()", abi.encode(SIGNER));
        _returns(ENGINE, "pool()", abi.encode(POOL));
        _returns(ENGINE, "rangeManager()", abi.encode(address(manager)));
        _returns(ENGINE, "hedgeManager()", abi.encode(dn ? HEDGE : address(0)));
        _returns(ENGINE, "profile()", abi.encode(profile));
        vault.executeSafetyAdjustment(abi.encodeWithSignature("setStrategyEngine(address,address)", ENGINE, MODULE));
        _returns(ENGINE, "owner()", abi.encode(address(vault)));
        _returns(PAUSE, "safe()", abi.encode(address(this)));
        _returns(PAUSE, "verifyMarketInstallation()", "");
        _returns(MODULE, "owner()", abi.encode(address(this)));
        _returns(MODULE, "safe()", abi.encode(address(this)));
        _returns(MODULE, "pendingOwner()", abi.encode(address(0)));
        _returns(MODULE, "vault()", abi.encode(address(vault)));
        _returns(MODULE, "pauseController()", abi.encode(PAUSE));
        _returns(MODULE, "directExecution()", abi.encode(true));
        _returns(TREASURY, "configurationSealed()", abi.encode(true));
        _returns(TREASURY, "wrappedNative()", abi.encode(TOKEN0));
        _returns(TREASURY, "usdc()", abi.encode(TOKEN1));
        _returns(TREASURY, "assetSealed(address)", abi.encode(true));
        _returns(TREASURY, "sourceOf(address)", abi.encode(address(vault)));
        _returns(TREASURY, "revenueSourceSealed(address)", abi.encode(true));
        if (dn) {
            _returns(HEDGE, "installationSealed()", abi.encode(true));
            _returns(HEDGE, "vault()", abi.encode(address(vault)));
            _returns(HEDGE, "safe()", abi.encode(address(this)));
            _returns(HEDGE, "rangeManager()", abi.encode(address(manager)));
            _returns(HEDGE, "treasuryAddress()", abi.encode(TREASURY));
        }
    }

    function _checkSeal(uint8 profile, bool grantHedge, bool factoryFinalization) private {
        (Vault vault, Manager manager) = _install(profile);
        if (grantHedge) vault.authorizeExecutorOnRangeManager(HEDGE, true);
        vault.authorizeExecutorOnRangeManager(MODULE, true);
        uint256 expected = grantHedge ? 2 : 1;
        assertEq(manager.authorizedExecutorCount(), expected);
        vault.authorizeExecutorOnRangeManager(SIGNER, true);
        vault.authorizeExecutorOnRangeManager(SIGNER, true);
        assertEq(manager.authorizedExecutorCount(), expected + 1);
        vm.expectRevert(bytes("Executor binding"));
        if (factoryFinalization) vault.finalizeFactoryInstallation(address(this));
        else vault.sealInstallation();
        assertFalse(vault.installationSealed());
        vault.authorizeExecutorOnRangeManager(SIGNER, false);
        vault.authorizeExecutorOnRangeManager(SIGNER, false);
        assertEq(manager.authorizedExecutorCount(), expected);
        if (factoryFinalization) vault.finalizeFactoryInstallation(address(this));
        else vault.sealInstallation();
        assertTrue(vault.installationSealed());
        assertTrue(manager.authorizedExecutors(MODULE));
        assertFalse(manager.authorizedExecutors(SIGNER));
        assertEq(manager.authorizedExecutors(HEDGE), grantHedge);
    }

    function testExposedManualExecutorSeal() public { _checkSeal(0, false, false); }
    function testStableManualExecutorSeal() public { _checkSeal(2, false, false); }
    function testDnManualExecutorSealWithHedge() public { _checkSeal(1, true, false); }
    function testDnFactoryExecutorSealWithModuleOnly() public { _checkSeal(1, false, true); }

    function testSameNumberOfExecutorsCannotSubstituteTheModule() public {
        (Vault vault, Manager manager) = _install(0);
        vault.authorizeExecutorOnRangeManager(MODULE, false);
        vault.authorizeExecutorOnRangeManager(address(this), true);
        assertEq(manager.authorizedExecutorCount(), 1);
        vm.expectRevert(bytes("Executor binding"));
        vault.sealInstallation();
    }

    function testRangeManagerSafeMustMatchVaultSafe() public {
        (Vault vault,) = _install(0);
        vault.executeSafetyAdjustment(abi.encodeWithSignature("setSafeAddress(address)", SIGNER));
        vm.expectRevert(bytes("Executor binding"));
        vault.sealInstallation();
    }
}

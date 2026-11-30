// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {NativeFactoryFixture} from "../test/NativeFactoryFixture.sol";
import {NativeStableFactoryFixture} from "../test/NativeStableFactory.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";

// Disposable fork-only model publication/admission. This creates no network
// deployment and makes no economic-calibration claim. Reuse current preset
// constructor bytes to test the public workflow without parameter search.
abstract contract PublicCalibrationPresetFixture is NativeFactoryFixture {
    function _nativeForkBlock() internal pure override returns (uint256) { return 517269005; }
    function _configuration(G.Profile p) internal override {
        super._configuration(p);
        this.applyFixedPreset(p);
    }
    function applyFixedPreset(G.Profile p) external {
        require(msg.sender == address(this));
        string memory body = vm.readFile(vm.envString("PUBLIC_CALIBRATION_PRESETS"));
        config.strategyConfig = vm.parseJsonBytes(body, p == G.Profile.DN ? ".dn" : ".exposed");
    }
    function testExportLocalModel() public { _exportNativeQuote(); }
}
contract PublicCalibrationExposedBootstrapTest is PublicCalibrationPresetFixture {
    function setUp() public { _setUpNative(G.Profile.EXPOSED); }
}
contract PublicCalibrationDnBootstrapTest is PublicCalibrationPresetFixture {
    function setUp() public { _setUpNative(G.Profile.DN); }
}
contract PublicCalibrationStableBootstrapTest is NativeStableFactoryFixture {
    function _nativeForkBlock() internal pure override returns (uint256) { return 517269005; }
    function setUp() public { _setUpNative(G.Profile.STABLE); }
    function _configuration(G.Profile p) internal override {
        super._configuration(p);
        this.applyFixedPreset();
    }
    function applyFixedPreset() external {
        require(msg.sender == address(this));
        config.strategyConfig = vm.parseJsonBytes(vm.readFile(vm.envString("PUBLIC_CALIBRATION_PRESETS")), ".stable");
    }
    function testExportLocalModel() public { _exportNativeQuote(); }
}

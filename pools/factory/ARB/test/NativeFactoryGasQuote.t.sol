// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {NativeFactoryFixture} from "./NativeFactoryFixture.sol";
import {NativeStableFactoryFixture} from "./NativeStableFactory.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";

/// @notice State/calldata exports for local sequential transaction estimates.
/// Explicitly skipped by ordinary tests; no network deployment or broadcast.
contract NativeStandardGasQuoteExportTest is NativeFactoryFixture {
    function setUp() public { _setUpNative(G.Profile.EXPOSED, true); }
    function testExportNativeFactoryGasFixture() public { _exportNativeQuote(); }
}
contract NativeDNGasQuoteExportTest is NativeFactoryFixture {
    function setUp() public { _setUpNative(G.Profile.DN, true); }
    function testExportNativeFactoryGasFixture() public { _exportNativeQuote(); }
}
contract NativeStableGasQuoteExportTest is NativeStableFactoryFixture {
    function setUp() public { _setUpNative(G.Profile.STABLE, true); }
    function testExportNativeFactoryGasFixture() public { _exportNativeQuote(); }
}

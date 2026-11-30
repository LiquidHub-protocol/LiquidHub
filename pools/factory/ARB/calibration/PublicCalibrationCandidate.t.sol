// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {
    NativeFactoryFixture,
    StandardVault,
    StandardRangeManager,
    StandardEngine,
    UniswapV3SuiteValidator,
    F
} from "../test/NativeFactoryFixture.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";

interface ICalibrationFeed {
    function underlyingFeed() external view returns (address);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice Candidate-specific pre-vote installation and deposit/exit smoke test.
/// The exact received PoolConfig is reused. Authorities and registry are local
/// fixtures, since the real instance has not yet been voted. This is not a live
/// authorization, a complete stress matrix, or historical profitability proof.
contract PublicCalibrationCandidateTest is NativeFactoryFixture {
    string private candidateJson;

    function _nativeForkBlock() internal view override returns (uint256) {
        return vm.envUint("CALIBRATION_FORK_BLOCK");
    }

    function setUp() public virtual {
        string memory file = vm.envOr("PUBLIC_CALIBRATION_INSTANCE", string(""));
        if (bytes(file).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "Candidate file required");
            vm.skip(true);
        }
        candidateJson = vm.readFile(file);
        // The bootstrap may already exist in a disposable rehearsal fork at
        // the standard Forge test address. Keep this fresh clone disjoint.
        vm.setNonce(address(this), 10000);
        uint256 selectedProfile = vm.envUint("CALIBRATION_PROFILE");
        require(selectedProfile <= uint256(G.Profile.STABLE), "Candidate profile");
        _setUpNative(G.Profile(selectedProfile));
        _deploySuite();
    }

    function _configuration(G.Profile profile) internal override {
        super._configuration(profile);
        config = abi.decode(vm.parseJsonBytes(candidateJson, ".configuration"), (F.PoolConfig));
        address receivedValidator = vm.parseJsonAddress(candidateJson, ".validator");
        UniswapV3SuiteValidator received = UniswapV3SuiteValidator(receivedValidator);
        F.ChainBindings memory bindings = validator.chainBindings();
        // Only replace fork-local protocol authorities. Real USD feed/pair
        // roots, sequencer protection, DEX, gas asset and routes remain those
        // of the admitted model. No newly invented feed root admits an asset.
        F.ChainBindings memory original = received.chainBindings();
        require(original.uniswapFactory == bindings.uniswapFactory && original.positionManager == bindings.positionManager
            && original.swapRouter == bindings.swapRouter && original.settlementUsdc == bindings.settlementUsdc,
            "Unsupported native chain/DEX binding");
        bindings.nativeUsdFeed = original.nativeUsdFeed;
        bytes32[] memory venues = new bytes32[](0);
        bytes32 leaf = received.venueLeaf(config.token0, config.token1, config.liquidityRoutes);
        if (leaf != bytes32(0)) {
            require(received.approvedVenues(leaf), "Candidate venue not approved by model");
            venues = new bytes32[](1);
            venues[0] = leaf;
        }
        validator = new UniswapV3SuiteValidator(
            bindings, received.usdFeedsRoot(), received.stablePairsRoot(), SEQUENCER, marketRisk,
            received.approvedAaveProvider(), received.approvedAavePool(), venues
        );
        t0 = config.token0;
        t1 = config.token1;
    }

    function _configureNativeTreasury() internal override {
        if (vm.envUint("CALIBRATION_PROFILE") != uint256(G.Profile.STABLE)) return;
        address receivedValidator = vm.parseJsonAddress(candidateJson, ".validator");
        F.ChainBindings memory original = UniswapV3SuiteValidator(receivedValidator).chainBindings();
        // Stable tokens do not register WETH as a fee asset. The local fixture
        // installs the gas asset explicitly, as the bootstrap Treasury does.
        treasury.setSwapFeed(WETH, original.nativeUsdFeed, 100, 172800);
        treasury.setSwapPoolFee(WETH, 500);
        treasury.setPublicConversion(WETH, 1 ether, 1e6, 1 hours);
        treasury.sealAsset(WETH);
    }

    function _shares(address user) internal view returns (uint256 shares) {
        (shares,,,,,,,,) = StandardVault(payable(suite.vault)).userInfo(user);
    }

    function testCandidateExactNativeInstallation() public view {
        assertTrue(StandardVault(payable(suite.vault)).installationSealed());
        assertTrue(catalogue.isActivatedVault(suite.vault));
        assertEq(uint8(StandardEngine(suite.engine).profile()), uint8(nativeProfile));
        assertEq(factory.installationDigest(config.instanceId), catalogue.authorization(config.instanceId).request.installationHash);
    }

    function testCandidateKeeperFirstMintAndDepositorPartialThenFullExit() public {
        StandardVault vault = StandardVault(payable(suite.vault));
        StandardRangeManager manager = StandardRangeManager(suite.rangeManager);
        StandardEngine engine = StandardEngine(suite.engine);
        manager.refreshPriceCache();
        (uint128 p0, uint128 p1,,,,) = manager.priceCache();
        uint256 usd = config.minDepositUsdE8 + (config.maxDepositUsdE8 - config.minDepositUsdE8) / 4;
        uint256 amount1 = Math.mulDiv(usd, 10 ** config.decimals1, p1, Math.Rounding.Up);
        deal(t1, alice, amount1);
        vm.startPrank(alice);
        IERC20(t1).approve(suite.vault, amount1);
        vault.deposit(0, amount1);
        vm.stopPrank();
        if (engine.checkpointDue()) {
            vm.prank(keeper);
            engine.checkpointMarketState();
        }
        (bool zero, uint256 amount) = vault.getDepositSwapParams();
        uint256[] memory inputs = new uint256[](amount == 0 ? 0 : 1);
        uint256[] memory outputs = new uint256[](inputs.length);
        if (amount != 0) {
            inputs[0] = amount;
            outputs[0] = zero
                ? Math.mulDiv(amount, uint256(p0) * 10 ** config.decimals1, uint256(p1) * 10 ** config.decimals0)
                : Math.mulDiv(amount, uint256(p1) * 10 ** config.decimals0, uint256(p0) * 10 ** config.decimals1);
            outputs[0] = outputs[0] * 99 / 100; // a minimum, never a modeled execution price
        }
        vm.prank(keeper);
        vault.processDepositPermissionless(inputs, outputs, zero ? t0 : t1, zero ? t1 : t0);
        assertGt(_shares(alice), 0, "Keeper first mint must invest the candidate deposit");
        uint256 beforeShares = _shares(alice);
        vm.warp(vm.getBlockTimestamp() + config.depositCooldown + 1);
        vm.roll(vm.getBlockNumber() + 1);
        // A historical fork cannot receive future off-chain Chainlink rounds.
        // Simulate only heartbeat timestamps after the cooldown; preserve the
        // real archived answer. This is a labelled zero-price-move scenario,
        // not evidence of future oracle availability or market profitability.
        _refreshHeartbeat(config.feed0);
        _refreshHeartbeat(config.feed1);
        manager.refreshPriceCache();
        vm.prank(alice);
        vault.withdrawPercentage(50);
        assertGt(_shares(alice), 0);
        assertLt(_shares(alice), beforeShares);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(alice);
        vault.withdrawPercentage(100);
        assertEq(_shares(alice), 0);
        assertGt(IERC20(t0).balanceOf(alice) + IERC20(t1).balanceOf(alice), 0);
    }

    function _refreshHeartbeat(address wrapper) internal {
        address raw = ICalibrationFeed(wrapper).underlyingFeed();
        (uint80 round, int256 answer,,, uint80 answered) = ICalibrationFeed(raw).latestRoundData();
        vm.mockCall(raw, abi.encodeWithSelector(ICalibrationFeed.latestRoundData.selector),
            abi.encode(round, answer, vm.getBlockTimestamp(), vm.getBlockTimestamp(), answered));
    }
}

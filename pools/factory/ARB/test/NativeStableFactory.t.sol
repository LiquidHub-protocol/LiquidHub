// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {
    NativeFactoryFixture,
    StandardVault,
    StandardRangeManager,
    StandardEngine,
    StandardModule,
    StandardPause,
    SequencerCheckedAggregator,
    UniswapV3SuiteValidator,
    F
} from "./NativeFactoryFixture.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {DepositorVoting} from "depositor/DepositorVoting.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {GovernanceFeeRebate} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {IRangeStrategyEngine} from "standard/interfaces/IRangeStrategyEngine.sol";
import {RangeOperations} from "standard/RangeOperations.sol";
import {IUniswapV3Pool} from "v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ISwapRouter} from "v3-periphery/contracts/interfaces/ISwapRouter.sol";
import {INonfungiblePositionManager} from "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import {AggregatorV3Interface} from "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IAssetAdmissionRegistry} from "../src/UniswapV3SuiteValidator.sol";

contract AdmittedStableDescriptorBoundary {
    function externalDependenciesApproved(bytes32,bytes calldata) external pure returns(bool){return true;}
    function admittedDependencies(bytes32) external pure returns (bool) { return true; }
    function executionProgram(bytes32) external pure returns (address, address, bytes32) {
        return (address(0), address(0), bytes32(0));
    }
}

/// @notice Native Arbitrum USDC/USDt0 fixture. Tokens, USD oracles, V3 market,
/// router and position manager come from the frozen real archive. Only seat
/// bootstrap, wallet funding and explicitly labelled stress observations are
/// fixtures. No network transaction or token/market mock is used for the normal
/// installation, deposit, withdrawal, maintenance or conversion paths.
abstract contract NativeStableFactoryFixture is NativeFactoryFixture {
    address internal constant USDT0 = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;
    address internal constant USDT_USD_FEED = 0x3f3f5dF88dC9F13eac63DF89EC16ef6e7E25DdE7;
    address internal constant STABLE_POOL = 0xbE3aD6a5669Dc0B8b12FeBC03608860C31E2eef6;
    uint256 internal constant STABLE_FORK_BLOCK = 516951710;
    SequencerCheckedAggregator internal stableNativeFeed;

    function _nativeForkBlock() internal pure virtual override returns (uint256) {
        return STABLE_FORK_BLOCK;
    }

    function _configureNativeTreasury() internal virtual override {
        // A first STABLE pool cannot rely on another WETH pool to register the
        // chain-native fee asset. This is initial Treasury configuration only.
        stableNativeFeed = new SequencerCheckedAggregator(ETH_FEED, SEQUENCER, 3600);
        treasury.setSwapFeed(WETH, address(stableNativeFeed), 100, 172800);
        treasury.setSwapPoolFee(WETH, 500);
        treasury.setPublicConversion(WETH, 1 ether, 1e6, 1 hours);
        treasury.sealAsset(WETH);
    }

    function _configuration(G.Profile profile) internal virtual override {
        require(profile == G.Profile.STABLE);
        // Reuse the received Standard constructor family and its exact linked
        // creation bytecodes. Schema leaves are pure (profile,index) bindings.
        super._configuration(profile);
        t0 = USDC;
        t1 = USDT0;
        SequencerCheckedAggregator f0 = new SequencerCheckedAggregator(USDC_FEED, SEQUENCER, 3600);
        SequencerCheckedAggregator f1 = new SequencerCheckedAggregator(USDT_USD_FEED, SEQUENCER, 3600);
        bytes32 leaf0 = keccak256(abi.encode(block.chainid, t0, address(f0), uint32(172800), bytes32("USD")));
        bytes32 leaf1 = keccak256(abi.encode(block.chainid, t1, address(f1), uint32(172800), bytes32("USD")));
        bytes32 stableLeaf = keccak256(abi.encode(block.chainid, t0, t1, bytes32("STABLE")));
        F.ChainBindings memory bindings = validator.chainBindings();
        // Native gas remains ETH. Its USD wrapper is distinct from token0 USDC.
        bindings.nativeUsdFeed = address(stableNativeFeed);
        validator = new UniswapV3SuiteValidator(
            bindings, _pair(leaf0, leaf1), stableLeaf, SEQUENCER, marketRisk,
            0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb, AAVE, new bytes32[](0)
        );
        config.token0 = t0;
        config.token1 = t1;
        config.dexPool = STABLE_POOL;
        config.feed0 = address(f0);
        config.feed1 = address(f1);
        config.fee = 100;
        config.decimals0 = 6;
        config.decimals1 = 6;
        StandardEngine.InitialConfig memory stableInitial = StandardEngine.InitialConfig(
            900, 900, 3600, 900, 14400, 3600, 100, 100, 50, 300, 4000, 300, 4000, 2000, 2500, 1250, 5000, 5, 0
        );
        string memory selectedFile = vm.envOr("NATIVE_STABLE_CONFIGURATION_FILE", string(""));
        if (bytes(selectedFile).length != 0) {
            string memory json = vm.readFile(selectedFile);
            require(
                keccak256(bytes(vm.parseJsonString(json, ".schema"))) == keccak256("liquidhub.stable-research-receipt.v1")
                    && keccak256(bytes(vm.parseJsonString(json, ".configuration.profile"))) == keccak256("STABLE")
                    && vm.parseJsonUint(json, ".subject.chainId") == block.chainid
                    && vm.parseJsonAddress(json, ".subject.dexPool") == STABLE_POOL
                    && vm.parseJsonUint(json, ".subject.feePips") == 100
                    && vm.parseJsonUint(json, ".configuration.token0Decimals") == 6
                    && vm.parseJsonUint(json, ".configuration.token1Decimals") == 6
                    && vm.parseJsonUint(json, ".configuration.tickSpacing") == 1,
                "Selected STABLE market mismatch"
            );
            stableInitial = _selectedInitialConfig(json);
            // This digest binds the exact selected result, not a substituted
            // default. Publication is still an explicitly labelled local test.
            config.calibrationDigest = sha256(bytes(json));
        }
        config.strategyConfig = abi.encode(stableInitial);
        config.token0Route = "";
        config.token1Route = abi.encodePacked(USDT0, uint24(100), USDC);
        delete config.conversionMaxInput[0];
        delete config.conversionMinUsdc[0];
        delete config.conversionCooldown[0];
        delete config.conversionSlippageBps[0];
        config.conversionMaxInput[1] = 1000e6;
        config.conversionMinUsdc[1] = 1e6;
        config.conversionCooldown[1] = 1 hours;
        config.conversionSlippageBps[1] = 100;
        delete config.feed0Proof;
        delete config.feed1Proof;
        config.feed0Proof.push(leaf1);
        config.feed1Proof.push(leaf0);
        // Explicit STABLE voting grids, not the volatile-pair default policy.
        // The final calibrated domains are also tested by the research receipt.
        config.stableVotingBounds = [uint32(200), 500, 50, 7200, 28800, 7200, 1000, 2500, 500, 2000, 4000, 500];
        bytes32 venue = validator.venueLeaf(config.token0, config.token1, config.liquidityRoutes);
        if (venue != bytes32(0)) {
            bytes32[] memory leaves = new bytes32[](1);
            leaves[0] = venue;
            validator = new UniswapV3SuiteValidator(
                bindings, _pair(leaf0, leaf1), stableLeaf, SEQUENCER, marketRisk,
                0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb, AAVE, leaves
            );
        }
    }

    function _selectedU32(string memory json, string memory field) private pure returns (uint32) {
        uint256 value = vm.parseJsonUint(json, string.concat(".configuration.", field));
        require(value <= type(uint32).max, "Selected constructor uint32 overflow");
        return uint32(value);
    }

    function _selectedU16(string memory json, string memory field) private pure returns (uint16) {
        uint256 value = vm.parseJsonUint(json, string.concat(".configuration.", field));
        require(value <= type(uint16).max, "Selected constructor uint16 overflow");
        return uint16(value);
    }

    function _selectedInitialConfig(string memory json) private pure returns (StandardEngine.InitialConfig memory c) {
        c.epochSeconds = _selectedU32(json, "epochSeconds");
        c.tacticalHorizonSeconds = _selectedU32(json, "tacticalHorizonSeconds");
        c.strategicHorizonSeconds = _selectedU32(json, "strategicHorizonSeconds");
        c.decisionValiditySeconds = _selectedU32(json, "decisionValiditySeconds");
        c.rebalanceCooldownSeconds = _selectedU32(json, "rebalanceCooldownSeconds");
        c.maxOutOfRangeSeconds = _selectedU32(json, "maxOutOfRangeSeconds");
        c.fallbackRangeUpTicks = _selectedU16(json, "fallbackRangeUpTicks");
        c.fallbackRangeDownTicks = _selectedU16(json, "fallbackRangeDownTicks");
        c.minHalfRangeTicks = _selectedU16(json, "minHalfRangeTicks");
        c.maxHalfRangeTicks = _selectedU16(json, "maxHalfRangeTicks");
        c.maxSkewBps = _selectedU16(json, "maxSkewBps");
        c.minEdgeBps = _selectedU16(json, "minEdgeBps");
        c.tailRiskBps = _selectedU16(json, "tailRiskBps");
        c.learningInfluenceBps = _selectedU16(json, "learningInfluenceBps");
        c.maxLearningInfluenceBps = _selectedU16(json, "maxLearningInfluenceBps");
        c.maxCenterMoveBps = _selectedU16(json, "maxCenterMoveBps");
        c.maxWidthChangeBps = _selectedU16(json, "maxWidthChangeBps");
        c.transitionCostBps = _selectedU16(json, "transitionCostBps");
        c.dnMinStressHfBps = _selectedU16(json, "dnMinStressHfBps");
    }

    function _queueStable(address user, uint256 amount0, uint256 amount1) internal {
        deal(t0, user, amount0);
        deal(t1, user, amount1);
        vm.startPrank(user);
        IERC20(t0).approve(suite.vault, amount0);
        IERC20(t1).approve(suite.vault, amount1);
        StandardVault(payable(suite.vault)).deposit(amount0, amount1);
        vm.stopPrank();
    }

    function _processStable(address executor) internal {
        StandardVault v = StandardVault(payable(suite.vault));
        StandardRangeManager rm = StandardRangeManager(suite.rangeManager);
        if (StandardEngine(suite.engine).checkpointDue()) {
            vm.prank(executor);
            StandardEngine(suite.engine).checkpointMarketState();
        }
        rm.refreshPriceCache();
        (bool zero, uint256 amount) = v.getDepositSwapParams();
        uint256[] memory inputs = new uint256[](amount == 0 ? 0 : 1);
        uint256[] memory outputs = new uint256[](inputs.length);
        if (amount > 0) {
            (uint128 p0, uint128 p1,,,,) = rm.priceCache();
            inputs[0] = amount;
            // Both assets use six decimals; Chainlink values remain independent.
            outputs[0] = amount * uint256(zero ? p0 : p1) / uint256(zero ? p1 : p0) * 99 / 100;
        }
        vm.prank(executor);
        v.processDepositPermissionless(inputs, outputs, zero ? t0 : t1, zero ? t1 : t0);
    }

    function _investStable(address user, uint256 amount0, uint256 amount1) internal {
        _queueStable(user, amount0, amount1);
        _processStable(keeper);
    }

    function _shares(address user) internal view returns (uint256 shares) {
        (shares,,,,,,,,) = StandardVault(payable(suite.vault)).userInfo(user);
    }

    // These wrappers make expectRevert cover the complete fixture transition;
    // its preliminary view reads are not the operation being asserted.
    function queueForFixture(address user, uint256 amount0, uint256 amount1) external {
        require(msg.sender == address(this));
        _queueStable(user, amount0, amount1);
    }

    function processForFixture(address executor) external {
        require(msg.sender == address(this));
        _processStable(executor);
    }

    function _freshStableFeeds() internal {
        (, int256 p0,,,) = AggregatorV3Interface(USDC_FEED).latestRoundData();
        (, int256 p1,,,) = AggregatorV3Interface(USDT_USD_FEED).latestRoundData();
        _stressFeed(USDC_FEED, p0, vm.getBlockTimestamp());
        _stressFeed(USDT_USD_FEED, p1, vm.getBlockTimestamp());
        (, int256 nativePrice,,,) = AggregatorV3Interface(ETH_FEED).latestRoundData();
        _stressFeed(ETH_FEED, nativePrice, vm.getBlockTimestamp());
    }

    function _stressFeed(address feed, int256 price, uint256 updated) internal {
        // Used exclusively after time travel or to inject labelled stress.
        vm.mockCall(
            feed,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), price, updated, updated, uint80(1))
        );
    }

    function _tradeStable(bool usdcIn, uint256 amount) internal returns (uint256 output) {
        address trader = address(0x7ADE);
        address input = usdcIn ? t0 : t1;
        address out = usdcIn ? t1 : t0;
        (, int24 beforeTick,,,,,) = IUniswapV3Pool(STABLE_POOL).slot0();
        // Real in-range fees need only a bounded move. The separate rebalance
        // test deliberately crosses the installed position's range.
        // After a downward swap ending exactly on a boundary, V3 reports the
        // lower tick. Two ticks upward keep the next limit strictly above spot.
        uint160 limit = RangeOperations.getSqrtRatioAtTick(beforeTick + (usdcIn ? int24(-1) : int24(2)));
        deal(input, trader, amount);
        vm.startPrank(trader);
        IERC20(input).approve(ROUTER, amount);
        output = ISwapRouter(ROUTER).exactInputSingle(
            ISwapRouter.ExactInputSingleParams(input, out, 100, trader, block.timestamp, amount, 0, limit)
        );
        vm.stopPrank();
        (, int24 afterTick,,,,,) = IUniswapV3Pool(STABLE_POOL).slot0();
        int24 moved = afterTick > beforeTick ? afterTick - beforeTick : beforeTick - afterTick;
        assertLe(moved, 2, "fee-volume fixture stays bounded");
        assertGt(output, 0, "fee-volume fixture swaps real tokens");
    }
}

contract NativeStableFactoryForkTest is NativeStableFactoryFixture {
    function setUp() public {
        _setUpNative(G.Profile.STABLE);
        _deploySuite();
    }

    function testStableFactoryCommissionChoices() public {
        _assertCommissionChoices(G.Profile.STABLE);
    }

    function testGovernedStableUsesPermanentApprovalInsteadOfFrozenPairProof() public {
        validator.configureDependencyRegistry(IAssetAdmissionRegistry(address(new AdmittedStableDescriptorBoundary())));
        validator.validateConfiguration(abi.encode(config), G.Profile.STABLE);
        config.stablePairProof.push(bytes32(uint256(1)));
        validator.validateConfiguration(abi.encode(config), G.Profile.STABLE);
    }

    function testNativeStableExactMarketUsdFeedsAndPublicInstallation() public view {
        _assertCompanyFeeRecipient();
        assertEq(IERC20Metadata(t0).decimals(), 6);
        assertEq(IERC20Metadata(t1).decimals(), 6);
        assertEq(config.dexPool, STABLE_POOL);
        assertEq(uint8(StandardEngine(suite.engine).profile()), uint8(G.Profile.STABLE));
        assertEq(suite.hedge, address(0));
        assertTrue(StandardVault(payable(suite.vault)).installationSealed());
        assertTrue(catalogue.isActivatedVault(suite.vault));
        assertTrue(registry.isRegistered(suite.vault));
        assertTrue(registry.isDepositorVotingPool(suite.vault, suite.engine, suite.hedge, config.modelId));
        (address installedEngine,,,,,,,) = voting.pools(suite.vault);
        assertEq(installedEngine, suite.engine);
        assertEq(treasury.sourceOf(suite.rebate), suite.vault);
        assertEq(address(SequencerCheckedAggregator(config.feed0).underlyingFeed()), USDC_FEED);
        assertEq(address(SequencerCheckedAggregator(config.feed1).underlyingFeed()), USDT_USD_FEED);
        assertTrue(validator.chainBindings().nativeUsdFeed != config.feed0);
        assertEq(validator.chainBindings().settlementUsdc, t0);
        assertEq(config.token0Route.length, 0);
        assertEq(config.token1Route, abi.encodePacked(t1, uint24(100), t0));
        (bool ok, bytes memory raw) = suite.engine.staticcall(abi.encodeWithSignature("strategyConfig()"));
        assertTrue(ok);
        StandardEngine.StrategyConfig memory installed = abi.decode(raw, (StandardEngine.StrategyConfig));
        StandardEngine.InitialConfig memory reconstructed = StandardEngine.InitialConfig({
            epochSeconds: installed.epochSeconds,
            tacticalHorizonSeconds: installed.tacticalHorizonSeconds,
            strategicHorizonSeconds: installed.strategicHorizonSeconds,
            decisionValiditySeconds: installed.decisionValiditySeconds,
            rebalanceCooldownSeconds: installed.rebalanceCooldownSeconds,
            maxOutOfRangeSeconds: installed.maxOutOfRangeSeconds,
            fallbackRangeUpTicks: installed.fallbackRangeUpTicks,
            fallbackRangeDownTicks: installed.fallbackRangeDownTicks,
            minHalfRangeTicks: installed.minHalfRangeTicks,
            maxHalfRangeTicks: installed.maxHalfRangeTicks,
            maxSkewBps: installed.maxSkewBps,
            minEdgeBps: installed.minEdgeBps,
            tailRiskBps: installed.tailRiskBps,
            learningInfluenceBps: StandardEngine(suite.engine).learningInfluenceBps(),
            maxLearningInfluenceBps: StandardEngine(suite.engine).maxLearningInfluenceBps(),
            maxCenterMoveBps: installed.maxCenterMoveBps,
            maxWidthChangeBps: installed.maxWidthChangeBps,
            transitionCostBps: installed.transitionCostBps,
            dnMinStressHfBps: installed.dnMinStressHfBps
        });
        assertEq(abi.encode(reconstructed), config.strategyConfig, "All nineteen constructor fields must match the selected candidate");
        for (uint8 i; i < 4; ++i) {
            (uint32 current, uint32 minimum, uint32 maximum, uint32 step) = StandardEngine(suite.engine).depositorParameter(i);
            uint256 offset = uint256(i) * 3;
            assertEq(minimum, config.stableVotingBounds[offset]);
            assertEq(maximum, config.stableVotingBounds[offset + 1]);
            assertEq(step, config.stableVotingBounds[offset + 2]);
            assertGe(current, minimum);
            assertLe(current, maximum);
        }
    }

    function testKeeperFirstMintAcceptsUsdcToken0AndUpdatesRealJournals() public {
        _investStable(alice, 50e6, 0);
        StandardVault v = StandardVault(payable(suite.vault));
        assertTrue(v.initialPositionEstablished());
        assertEq(v.getPendingDepositsCount(), 0);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length, 1);
        assertEq(GovernanceFeeRebate(suite.rebate).shares(alice), _shares(alice));
        (uint256 shares,,,,) = journal.holdings(alice, suite.vault);
        assertEq(shares, _shares(alice));
        assertTrue(registry.isCanonicalActive(suite.vault));
    }

    function testUsdt0DepositPartialAndCompleteExitPreserveSharedPositionAccounting() public {
        _investStable(alice, 50e6, 0);
        vm.warp(vm.getBlockTimestamp() + 901);
        vm.roll(vm.getBlockNumber() + 1);
        _investStable(bob, 0, 50e6);
        StandardVault v = StandardVault(payable(suite.vault));
        uint256 aliceShares = _shares(alice);
        uint256 bobShares = _shares(bob);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length, 1);
        vm.warp(vm.getBlockTimestamp() + 4 hours + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        uint256 before = IERC20(t0).balanceOf(alice) + IERC20(t1).balanceOf(alice);
        vm.prank(alice);
        v.withdrawPercentage(50);
        assertEq(_shares(alice), aliceShares - aliceShares / 2);
        assertEq(_shares(bob), bobShares);
        assertGt(IERC20(t0).balanceOf(alice) + IERC20(t1).balanceOf(alice), before);
        vm.prank(alice);
        v.withdrawPercentage(100);
        vm.prank(bob);
        v.withdrawPercentage(100);
        assertEq(_shares(alice), 0);
        assertEq(_shares(bob), 0);
        assertEq(v.totalShares(), 1_000_000);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length, 0);
    }

    function testRealStableFeesCompoundAndPublicUsdtConversionKeepPrincipalSeparate() public {
        _investStable(alice, 50e6, 0);
        _tradeStable(true, 1000000e6);
        _tradeStable(false, 1000000e6);
        vm.prank(keeper);
        StandardVault(payable(suite.vault)).syncFeesForDeposits();
        GovernanceFeeRebate rebate = GovernanceFeeRebate(suite.rebate);
        assertGt(rebate.lotCount(), 0, "actual V3 fees must be collected");
        // Additional actual commissions are credited as source revenue. A
        // separate labelled treasury-only top-up exercises conversion threshold
        // independently of this tiny test depositor's pro-rata fee share.
        uint256 treasuryUsdt = IERC20(t1).balanceOf(address(treasury));
        deal(t1, address(treasury), treasuryUsdt + 10e6);
        uint256 principal0 = IERC20(t0).balanceOf(suite.rangeManager);
        uint256 principal1 = IERC20(t1).balanceOf(suite.rangeManager);
        uint256 usdcBefore = IERC20(t0).balanceOf(address(treasury));
        uint256 keeperBefore = IERC20(t0).balanceOf(keeper);
        vm.prank(keeper);
        uint256 converted = treasury.convertFeesToUSDC(t1);
        assertGt(converted, 0);
        uint256 reward = IERC20(t0).balanceOf(keeper) - keeperBefore;
        assertEq(IERC20(t0).balanceOf(address(treasury)) + reward, usdcBefore + converted);
        assertEq(IERC20(t0).balanceOf(suite.rangeManager), principal0);
        assertEq(IERC20(t1).balanceOf(suite.rangeManager), principal1);
        vm.expectRevert();
        treasury.convertFeesToUSDC(t1);
        // Shared-position maintenance is open to a different unaffiliated caller.
        deal(t0, suite.rangeManager, principal0 + 1e6);
        deal(t1, suite.rangeManager, principal1 + 1e6);
        vm.prank(address(0xCE11));
        assertGt(StandardModule(payable(suite.module)).compound(), 0);
        assertEq(_shares(alice), rebate.shares(alice));
    }

    function testStableDepositorVoteAppliesExactReceivedBoundWithoutSafeSignature() public {
        _investStable(alice, 50e6, 0);
        vm.warp(vm.getBlockTimestamp() + 901);
        vm.roll(vm.getBlockNumber() + 1);
        _investStable(bob, 0, 50e6);
        vm.warp(vm.getBlockTimestamp() + 901);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        _investStable(address(0xDE903), 50e6, 0);
        vm.warp(vm.getBlockTimestamp() + 7 days + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        voting.processMaturities(suite.vault, 256);
        (uint32 oldEdge, uint32 minimum,,) = StandardEngine(suite.engine).depositorParameter(0);
        uint32 votedEdge = oldEdge == 250 ? minimum : 250;
        vm.prank(alice);
        uint256 id = voting.propose(suite.vault, 0, votedEdge, keccak256("received stable edge grid"));
        vm.warp(voting.getProposal(id).startsAt);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(alice);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(bob);
        voting.vote(id, DepositorVoting.Choice.For);
        vm.prank(address(0xDE903));
        voting.vote(id, DepositorVoting.Choice.Against);
        vm.warp(voting.getProposal(id).endsAt);
        vm.roll(vm.getBlockNumber() + 1);
        voting.finalize(id);
        vm.warp(voting.getProposal(id).executableAt);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        vm.prank(keeper);
        voting.execute(id);
        (uint32 current,,,) = StandardEngine(suite.engine).depositorParameter(0);
        assertEq(current, votedEdge);
        vm.expectRevert();
        vm.prank(founder);
        StandardEngine(suite.engine).applyDepositorParameter(0, 500, 1);
    }

    function testDepegGuardsNewInvestmentAndResumesWithoutAdministrativeIntervention() public {
        _investStable(alice, 50e6, 0);
        _queueStable(bob, 0, 50e6);
        vm.warp(vm.getBlockTimestamp() + 4 hours + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        _stressFeed(USDT_USD_FEED, 97e6, vm.getBlockTimestamp());
        StandardRangeManager(suite.rangeManager).refreshPriceCache();
        IRangeStrategyEngine.Decision memory decision = StandardEngine(suite.engine).previewDecision();
        assertEq(uint8(decision.reason), uint8(IRangeStrategyEngine.ReasonCode.ORACLE_GUARD));
        assertFalse(StandardPause(suite.pause).acceptsMinimumDeposit());
        assertTrue(registry.isCanonicalActive(suite.vault));
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireHfDepositFloor(suite.vault);
        vm.expectRevert();
        this.processForFixture(keeper);
        vm.expectRevert();
        vm.prank(keeper);
        StandardModule(payable(suite.module)).compound();
        // Normal withdrawals also require coherent pricing. Returning the feed
        // to its real archived value reopens ordinary operations automatically.
        _stressFeed(USDT_USD_FEED, 99898672, vm.getBlockTimestamp());
        _processStable(keeper);
        assertGt(_shares(bob), 0);
        assertTrue(StandardPause(suite.pause).acceptsMinimumDeposit());
        registry.requireHfDepositFloor(suite.vault);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(alice);
        StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(_shares(alice), 0);
    }

    function testStaleUsdOracleCannotBeBypassedByKeeperAndRecoversWhenFresh() public {
        _investStable(alice, 50e6, 0);
        _queueStable(bob, 0, 50e6);
        _stressFeed(USDT_USD_FEED, 99898672, vm.getBlockTimestamp() - 172801);
        vm.expectRevert();
        this.processForFixture(keeper);
        assertEq(StandardVault(payable(suite.vault)).getPendingDepositsCount(), 1);
        _stressFeed(USDT_USD_FEED, 99898672, vm.getBlockTimestamp());
        _processStable(keeper);
        assertEq(StandardVault(payable(suite.vault)).getPendingDepositsCount(), 0);
    }

    function testStaleOracleSafeBurnAllowsOnlyEachDepositorToRecoverOwnPrincipal() public {
        _investStable(alice, 50e6, 0);
        _queueStable(bob, 0, 50e6);
        _stressFeed(USDT_USD_FEED, 99898672, vm.getBlockTimestamp() - 172801);
        StandardVault v = StandardVault(payable(suite.vault));
        vm.expectRevert();
        vm.prank(keeper);
        v.EmergencyBurnPositions();
        vm.prank(founder);
        StandardPause(suite.pause).closeForSafety(2, keccak256("persistent stale oracle; user-owned exits"));
        uint256 safe0 = IERC20(t0).balanceOf(founder);
        uint256 safe1 = IERC20(t1).balanceOf(founder);
        vm.prank(founder);
        v.EmergencyBurnPositions();
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length, 0);
        vm.expectRevert();
        vm.prank(founder);
        v.EmergencyRecoverUser(alice);
        uint256 aliceBefore = IERC20(t0).balanceOf(alice) + IERC20(t1).balanceOf(alice);
        vm.prank(alice);
        v.EmergencyRecoverUser(alice);
        assertGt(IERC20(t0).balanceOf(alice) + IERC20(t1).balanceOf(alice), aliceBefore);
        assertEq(_shares(alice), 0);
        assertEq(v.getPendingDepositsCount(), 1, "other user's pending reserve remains protected");
        vm.prank(bob);
        v.EmergencyRecoverUser(bob);
        assertEq(IERC20(t1).balanceOf(bob), 50e6);
        assertEq(v.getPendingDepositsCount(), 0);
        assertEq(IERC20(t0).balanceOf(founder), safe0);
        assertEq(IERC20(t1).balanceOf(founder), safe1);
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        require(msg.sender == STABLE_POOL);
        if (amount0 > 0) IERC20(t0).transfer(msg.sender, uint256(amount0));
        if (amount1 > 0) IERC20(t1).transfer(msg.sender, uint256(amount1));
    }

    function testRealStableOutOfRangeRebalanceUsesPublicCanonicalDecision() public {
        _investStable(alice, 50e6, 0);
        StandardRangeManager rm = StandardRangeManager(suite.rangeManager);
        StandardEngine engine = StandardEngine(suite.engine);
        uint256 oldId = rm.getOwnerPositions()[0];
        (,,,,,, int24 upper,,,,,) = INonfungiblePositionManager(NPM).positions(oldId);
        (uint160 initialPrice, int24 spot,,,,,) = IUniswapV3Pool(STABLE_POOL).slot0();
        (, int256 initialUsdtUsd,,,) = AggregatorV3Interface(USDT_USD_FEED).latestRoundData();
        int24 target = upper + 2;
        assertLt(target - spot, 180, "stress stays below the immutable 2% stable guard");
        // Fund a labelled test trader, then move the real canonical market via
        // its own swap callback. Pool observations and NFT accounting are real.
        deal(t1, address(this), 1e18);
        IUniswapV3Pool(STABLE_POOL).swap(address(this), false, int256(1e18), RangeOperations.getSqrtRatioAtTick(target), "");
        (uint160 sqrt,,,,,,) = IUniswapV3Pool(STABLE_POOL).slot0();
        uint256 price1 = Math.mulDiv(99984589, uint256(1) << 192, uint256(sqrt) * uint256(sqrt));
        _stressFeed(USDC_FEED, 99984589, vm.getBlockTimestamp());
        _stressFeed(USDT_USD_FEED, int256(price1), vm.getBlockTimestamp());
        StandardEngine.InitialConfig memory selected = abi.decode(config.strategyConfig, (StandardEngine.InitialConfig));
        uint256 settle = selected.rebalanceCooldownSeconds;
        if (settle < selected.strategicHorizonSeconds) settle = selected.strategicHorizonSeconds;
        if (settle < 4 hours) settle = 4 hours;
        vm.warp(vm.getBlockTimestamp() + settle + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        vm.prank(keeper);
        engine.checkpointMarketState();
        vm.warp(vm.getBlockTimestamp() + selected.maxOutOfRangeSeconds + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        vm.prank(keeper);
        IRangeStrategyEngine.Decision memory decision = engine.checkpointMarketState();
        assertEq(uint8(decision.action), uint8(IRangeStrategyEngine.Action.RANGE_REBALANCE));
        assertTrue(decision.dataFresh);
        assertFalse(StandardVault(payable(suite.vault)).depositMaintenanceReady());
        assertFalse(StandardPause(suite.pause).acceptsMinimumDeposit());
        assertTrue(registry.isCanonicalActive(suite.vault));
        vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.requireHfDepositFloor(suite.vault);
        RangeOperations.OptimalSwapParams memory plan = rm.getOptimalSwapParams();
        uint256[] memory inputs = new uint256[](plan.swapNeeded ? 1 : 0);
        uint256[] memory outputs = new uint256[](inputs.length);
        if (plan.swapNeeded) {
            (,,,, uint24 slippage,,,) = rm.config();
            (uint128 p0, uint128 p1,,,,) = rm.priceCache();
            inputs[0] = plan.amountIn;
            outputs[0] = plan.amountIn * uint256(plan.zeroForOne ? p0 : p1) / uint256(plan.zeroForOne ? p1 : p0)
                * (10000 - slippage) / 10000;
        }
        vm.prank(keeper);
        rm.rebalance(decision.decisionHash, inputs, outputs, plan.zeroForOne ? t0 : t1, plan.zeroForOne ? t1 : t0);
        assertEq(rm.getOwnerPositions().length, 1);
        assertTrue(rm.getOwnerPositions()[0] != oldId);
        rm.refreshPriceCache();
        assertTrue(StandardVault(payable(suite.vault)).depositMaintenanceReady());
        // The stressed interval may have insufficient external liquidity even after the NFT is repaired.
        // Trade back to the original market, let the native depth observations settle and process another deposit.
        deal(t0, address(this), 1e18);
        IUniswapV3Pool(STABLE_POOL).swap(address(this), true, int256(1e18), initialPrice, "");
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _stressFeed(USDT_USD_FEED, initialUsdtUsd, vm.getBlockTimestamp());
        _freshStableFeeds();
        rm.refreshPriceCache();
        assertFalse(StandardPause(suite.pause).acceptsMinimumDeposit());
        vm.prank(keeper);
        engine.checkpointMarketState();
        assertTrue(StandardPause(suite.pause).acceptsMinimumDeposit());
        registry.requireHfDepositFloor(suite.vault);
        _investStable(bob, 50e6, 0);
        assertGt(_shares(bob), 0);
        assertFalse(StandardVault(payable(suite.vault)).isRebalancing());
        assertGt(_shares(alice), 0);
    }

    function testBoundedSafetyClosurePreservesLastExitAndPublicFinalRetirement() public {
        _investStable(alice, 50e6, 0);
        vm.prank(founder);
        StandardPause(suite.pause).closeForSafety(1, keccak256("explicit stable safety finding"));
        vm.expectRevert();
        this.queueForFixture(bob, 0, 50e6);
        vm.warp(vm.getBlockTimestamp() + 4 hours + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _freshStableFeeds();
        vm.prank(alice);
        StandardVault(payable(suite.vault)).withdrawPercentage(100);
        vm.prank(keeper);
        registry.governanceFinalizeRetired(suite.vault);
        assertFalse(registry.isCanonicalActive(suite.vault));
        assertEq(StandardPause(suite.pause).lifecycle(), 2);
    }
}

contract NativeStableMemberAuthorForkTest is NativeStableFactoryFixture {
    uint16 private votedCommission = 1000;

    function _proposalAuthor() internal view override returns(address) { return alice; }

    function _configuration(G.Profile profile) internal override {
        super._configuration(profile);
        config.botOperator = address(0);
        config.commissionBps = votedCommission;
    }

    function _encodedConfig() internal view override returns(bytes memory) {
        return bytes.concat(abi.encode(config), abi.encode(alice, keeper, uint256(0.1 ether), keccak256("LIQUIDHUB_POOL_AUTHOR_V1")));
    }

    function _attestPoolKeeper() internal override {
        bytes memory raw = _encodedConfig();
        vm.deal(keeper,1 ether);
        vm.prank(keeper); factory.attestKeeper(raw, "tested RPC capabilities", 2);
    }

    // Each round earns only a few dozen USDC/USD₮0 base units for this small LP.
    // Accumulate actual volume before collection so a one-percent credit is representable.
    function _accrueAuthorFees() internal {
        for (uint256 i; i<8; ++i) {
            _tradeStable(true, 1000000e6);
            _tradeStable(false, 1000000e6);
        }
    }

    function testStableCompanyCheckpointAfterPriorityKeepsAuthorsCoverageClock() external {
        _setUpNative(G.Profile.STABLE);
        address runner = makeAddr("stable company fallback");
        validator.nominateCompanyRunner(runner);
        vm.prank(runner);
        validator.acceptCompanyRunner();
        _deploySuite();
        assertEq(StandardModule(payable(suite.module)).botAddress(), runner);
        _investStable(bob, 50e6, 0);
        GovernanceFeeRebate rebate = GovernanceFeeRebate(suite.rebate);
        uint64 proof = rebate.lastKeeperProof();
        uint32 epoch = abi.decode(config.strategyConfig, (uint32));
        uint256 due = (vm.getBlockTimestamp() / epoch + 1) * epoch;
        StandardEngine engine = StandardEngine(suite.engine);
        vm.warp(due + 59);
        vm.expectRevert(StandardEngine.KeeperWindowActive.selector);
        vm.prank(runner);
        engine.checkpointMarketState();
        vm.warp(due + 60);
        vm.prank(runner);
        engine.checkpointMarketState();
        assertFalse(engine.checkpointDue());
        assertEq(rebate.lastKeeperProof(), proof);
        assertTrue(rebate.authorCovered());
    }

    function testStableMemberReceivesOnlyCoveredCollections() external { _checkCoveredCollections(); }

    function testMemberVotesFractionalCommissionStable() external {
        votedCommission = 1725;
        _checkCoveredCollections();
    }

    function _checkCoveredCollections() private {
        _setUpNative(G.Profile.STABLE);
        _deploySuite();
        _investStable(bob, 50e6, 0);
        GovernanceFeeRebate rebate = GovernanceFeeRebate(suite.rebate);
        assertEq(rebate.poolAuthor(),alice);
        _accrueAuthorFees();
        StandardVault vault = StandardVault(payable(suite.vault));
        _assertAuthorCollection(false);
        uint256 credit0 = rebate.authorCredit0();
        uint256 credit1 = rebate.authorCredit1();
        assertGt(credit0 + credit1, 0);
        vm.warp(uint256(rebate.lastKeeperProof()) + 72 hours);
        assertFalse(rebate.authorCovered());
        _accrueAuthorFees();
        uint256 treasuryBefore = IERC20(t0).balanceOf(address(treasury)) + IERC20(t1).balanceOf(address(treasury));
        _assertAuthorCollection(true);
        assertEq(rebate.authorCredit0(),credit0);
        assertEq(rebate.authorCredit1(),credit1);
        assertGt(IERC20(t0).balanceOf(address(treasury))+IERC20(t1).balanceOf(address(treasury)),treasuryBefore);
        _accrueAuthorFees();
        _assertAuthorCollection(false);
        assertGt(rebate.authorCredit0()+rebate.authorCredit1(),credit0+credit1);
        vm.roll(vm.getBlockNumber()+1);
        _freshStableFeeds();
        vm.prank(bob); vault.withdrawPercentage(100);
        assertEq(_shares(bob),0);
    }
}

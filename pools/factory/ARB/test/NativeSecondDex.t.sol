// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {NativeFactoryFixture, StandardVault, StandardRangeManager, SequencerCheckedAggregator, UniswapV3SuiteValidator, F}
    from "./NativeFactoryFixture.sol";
import {NativeFeeRebateBase} from "./NativeFeeRebate.t.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {UniswapV3MarketRisk, IRiskConversionFeed} from "../src/UniswapV3MarketRisk.sol";
import {GovernanceFeeRebate} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {GovernanceTreasuryInstallationGuard} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {ISwapRouter} from "v3-periphery/contracts/interfaces/ISwapRouter.sol";
import {NativeStableFactoryFixture} from "./NativeStableFactory.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {INonfungiblePositionManager} from "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";

interface ISecondDexIdentity {
    function configureProtocol(bytes32 protocol) external;
}

// WETH commission input qualified against the Sushi market at Arbitrum block 501800198.
uint128 constant SUSHI_WETH_FORK_TRANCHE = 0.04 ether;

/// @notice Second real V3 venue; no token, DEX, custody or router mock. Its
/// official deployment addresses are recorded in sushiswap/v3-periphery,
/// deployments/arbitrum/{UniswapV3Factory,NonfungiblePositionManager,SwapRouter}.
/// The synthetic bootstrap seats and historical oracle-time boundary are the
/// same explicit fixtures as the original native suite, not consensus proof.
abstract contract SecondDexFixture is NativeFeeRebateBase {
    address internal constant SUSHI_FACTORY = 0x1af415a1EbA07a4986a52B6f2e7dE7003D82231e;
    address internal constant SUSHI_NPM = 0xF0cBce1942A68BEB3d1b73F0dd86C8DCc363eF49;
    address internal constant SUSHI_ROUTER = 0x8A21F6768C1f8075791D08546Dadf6daA0bE820c;
    address internal constant SUSHI_WETH_USDC = 0xf3Eb87C1F6020982173C908E7eB31aA66c1f0296;

    function _configuration(G.Profile profile) internal virtual override {
        super._configuration(profile);
        F.ChainBindings memory bindings = validator.chainBindings();
        bindings.uniswapFactory = SUSHI_FACTORY;
        bindings.positionManager = SUSHI_NPM;
        bindings.swapRouter = SUSHI_ROUTER;
        validator = new UniswapV3SuiteValidator(bindings, validator.usdFeedsRoot(), validator.stablePairsRoot(),
            SEQUENCER, marketRisk, 0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb, AAVE, new bytes32[](0));
        ISecondDexIdentity(address(validator)).configureProtocol(bytes32("SUSHISWAP_V3"));
        ISecondDexIdentity(address(factory)).configureProtocol(bytes32("SUSHISWAP_V3"));
        config.dexPool = SUSHI_WETH_USDC;
        config.conversionMaxInput[0] = SUSHI_WETH_FORK_TRANCHE;
    }

    function _assertCustodyAndEconomics() internal {
        _deploySuite();
        assertEq(factory.protocolId(), bytes32("SUSHISWAP_V3"));
        assertEq(validator.chainBindings().positionManager, SUSHI_NPM);
        assertEq(StandardVault(payable(suite.vault)).commissionRate(), 1000);
        assertEq(StandardVault(payable(suite.vault)).treasuryAddress(), address(treasury));
        assertTrue(StandardVault(payable(suite.vault)).installationSealed());
        // The pool kernel owns neither arbitrary implementations nor a new
        // receiver; custody remains pinned to the real received NPM.
        assertEq(address(StandardRangeManager(suite.rangeManager).positionManager()), SUSHI_NPM);
        _invest(alice);
        _assertNativeHooks();
        uint256[] memory positions = StandardRangeManager(suite.rangeManager).getOwnerPositions();
        assertEq(INonfungiblePositionManager(SUSHI_NPM).ownerOf(positions[0]), suite.rangeManager);
        // Generate real fees on the received second venue, not synthetic
        // accounting deposits. The trader's round trip preserves the price.
        address trader = address(0x7ADE);
        deal(USDC, trader, 100e6);
        vm.startPrank(trader);
        IERC20(USDC).approve(SUSHI_ROUTER, 100e6);
        uint256 bought = ISwapRouter(SUSHI_ROUTER).exactInputSingle(
            ISwapRouter.ExactInputSingleParams(USDC, WETH, 500, trader, block.timestamp, 100e6, 0, 0));
        IERC20(WETH).approve(SUSHI_ROUTER, bought);
        ISwapRouter(SUSHI_ROUTER).exactInputSingle(
            ISwapRouter.ExactInputSingleParams(WETH, USDC, 500, trader, block.timestamp, bought, 0, 0));
        vm.stopPrank();
        vm.prank(keeper);
        StandardVault(payable(suite.vault)).syncFeesForDeposits();
        assertGt(GovernanceFeeRebate(suite.rebate).lotCount(), 0);
        vm.warp(vm.getBlockTimestamp() + 4 hours + 1);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(alice);
        StandardVault(payable(suite.vault)).withdrawPercentage(100);
        assertEq(StandardRangeManager(suite.rangeManager).getOwnerPositions().length, 0);
        assertGt(IERC20(USDC).balanceOf(alice) + IERC20(WETH).balanceOf(alice), 0);
        vm.expectRevert();
        StandardVault(payable(suite.vault)).executeSafetyAdjustment(
            abi.encodeWithSignature("installExecutionCore(address,address,bytes32)", address(1), address(2), bytes32(0))
        );
    }
}

contract NativeSecondDexExposedForkTest is SecondDexFixture {
    function setUp() public { _setUpNative(G.Profile.EXPOSED); }
    function testSecondDexReceivesNativeProtectedCustodyAndFees() public { _assertCustodyAndEconomics(); }
}

contract NativeSecondDexDnForkTest is SecondDexFixture {
    function setUp() public { _setUpNative(G.Profile.DN); }
    function testSecondDexDnReceivesNativeProtectedCustodyAndFees() public { _assertCustodyAndEconomics(); }
}

contract NativeSecondDexStableForkTest is NativeStableFactoryFixture {
    address private constant SUSHI_FACTORY = 0x1af415a1EbA07a4986a52B6f2e7dE7003D82231e;
    address private constant SUSHI_NPM = 0xF0cBce1942A68BEB3d1b73F0dd86C8DCc363eF49;
    address private constant SUSHI_ROUTER = 0x8A21F6768C1f8075791D08546Dadf6daA0bE820c;
    address private constant SUSHI_STABLE = 0xD1E1Ac29B31B35646EaBD77163E212b76fE3b6A2;
    function _configuration(G.Profile profile) internal override {
        super._configuration(profile);
        F.ChainBindings memory bindings = validator.chainBindings();
        bindings.uniswapFactory = SUSHI_FACTORY; bindings.positionManager = SUSHI_NPM; bindings.swapRouter = SUSHI_ROUTER;
        validator = new UniswapV3SuiteValidator(bindings, validator.usdFeedsRoot(), validator.stablePairsRoot(),
            SEQUENCER, marketRisk, 0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb, AAVE, new bytes32[](0));
        ISecondDexIdentity(address(validator)).configureProtocol(bytes32("SUSHISWAP_V3"));
        ISecondDexIdentity(address(factory)).configureProtocol(bytes32("SUSHISWAP_V3"));
        config.dexPool = SUSHI_STABLE;
    }
    function receiveStableFixture() external {
        require(msg.sender == address(this));
        _setUpOnSelectedNativeFork(G.Profile.STABLE);
        _deploySuite();
    }
    function testSecondDexStableRejectsInsufficientRealDepth() public {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC", string(""));
        if(bytes(rpc).length==0){
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS",false),"Factory fork requires AUDIT_FORK_RPC");
            vm.skip(true);return;
        }
        vm.createSelectFork(rpc, STABLE_FORK_BLOCK);
        UniswapV3MarketRisk risk = new UniswapV3MarketRisk(address(new LiquidHubVaultRegistry(address(this))));
        (,int256 usdcUsd,,,) = IRiskConversionFeed(USDC_FEED).latestRoundData();
        (,int256 usdtUsd,,,) = IRiskConversionFeed(USDT_USD_FEED).latestRoundData();
        assertGt(usdcUsd, 0);
        assertGt(usdtUsd, 0);
        // This historical market holds roughly $12,005 against the independent $50,000 pool minimum.
        vm.expectRevert(bytes("TVL below filter"));
        risk.capacity(SUSHI_STABLE, USDC, USDT0, 6, 6, uint256(usdcUsd), uint256(usdtUsd));

        // The full installation checks its 1,000 USDt0 commission tranche before it reaches the TVL filter.
        F.PoolConfig memory proposed;
        proposed.token0 = USDC;
        proposed.token1 = USDT0;
        proposed.decimals0 = 6;
        proposed.decimals1 = 6;
        proposed.feed0 = address(new SequencerCheckedAggregator(USDC_FEED, SEQUENCER, 3600));
        proposed.feed1 = address(new SequencerCheckedAggregator(USDT_USD_FEED, SEQUENCER, 3600));
        proposed.maxAge0 = 2 days;
        proposed.maxAge1 = 2 days;
        proposed.token1Route = abi.encodePacked(USDT0, uint24(100), USDC);
        proposed.conversionMinUsdc[1] = 1e6;
        proposed.conversionMaxInput[1] = 1000e6;
        proposed.conversionCooldown[1] = 1 hours;
        proposed.conversionSlippageBps[1] = 100;
        address emptyTreasury = address(this.deployFixtureTreasury(1e6, false, 0));
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(proposed), SUSHI_FACTORY, emptyTreasury, USDC);

        // Market availability is checked when the governor first reads the dossier,
        // so changing depth can be reviewed again before any authorization is consumed.
        vm.expectRevert(GovernanceTreasuryInstallationGuard.DossierReadUnavailable.selector);
        this.receiveStableFixture();
    }
}

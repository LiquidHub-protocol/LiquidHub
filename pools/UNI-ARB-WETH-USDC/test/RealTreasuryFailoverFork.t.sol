// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Treasury} from "../contracts/src/Treasury.sol";
import {AutonomousRevenueLib} from "../contracts/src/AutonomousRevenueLib.sol";
import {TreasuryPolicyLib} from "../contracts/src/TreasuryPolicyLib.sol";
import {TreasurySettlementLib} from "../contracts/src/TreasurySettlementLib.sol";
import {TreasuryConversionFallback, IFallbackRouter, IFallbackFactory} from "../contracts/src/TreasuryConversionFallback.sol";
import {ArbitrumUsdt0ConversionFeed, ICurveStableMarket} from "../contracts/src/ArbitrumUsdt0ConversionFeed.sol";
import {SequencerCheckedAggregator} from "../contracts/src/SequencerCheckedAggregator.sol";
import {TreasuryLimitMockFeed} from "./TreasuryDepositBountyLimits.t.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {AggregatorV3Interface} from "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

interface IForkFrameGas {
    function lastFrameGas() external view returns (Vm.Gas memory);
}

interface IForkOracleProxy {
    function aggregator() external view returns (address);
}

/// @dev Run on historical Arbitrum 525698847 and Base 59522038. The fault is local.
/// Swap execution, ERC-20 transfers, sequencer, USD feeds and backup markets use fork state.
contract RealTreasuryFailoverForkTest is Test {
    uint256 private constant KEEPER_TRANSACTION_GAS = 1_600_000;
    address private constant ARB_WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address private constant ARB_ETH_USD = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address private constant ARB_ETH_BACKUP = 0x197225B3B017eb9b72Ac356D6B3c267d0c04c57c;
    Treasury private t;
    TreasuryConversionFallback private policy;
    address private token;
    address private usd;
    address private raw;
    address private original;
    address private alternate;
    address private fallbackFeed;
    address private usdFeed;
    address private usdReserve;
    address private seq;
    uint24 private primaryFee;
    uint24 private altFee;

    function setUp() public {
        if (block.chainid != 42161 && block.chainid != 8453) {
            vm.skip(true);
            return;
        }
        try vm.activeFork() returns (uint256) {}
        catch {
            vm.skip(true);
            return;
        }
        vm.rollFork(block.chainid == 42161 ? 525698847 : 59522038);
    }

    function _prepare(bool stable) private {
        _prepareAt(stable, block.chainid == 42161 ? 525698847 : 59522038);
    }

    function _prepareAt(bool stable, uint256 observation) private {
        // Install each preset at an actual archive block where both prices are fresh.
        // Later tests observe the same locally installed policy at their chosen block,
        // including blocks where a new approval would correctly be refused.
        // rollFork takes an L2 archive height. Arbitrum's NUMBER opcode reports the L1 height.
        vm.rollFork(block.chainid == 42161 ? 517064902 : 52985377);
        _configure(stable);
        t.approveConversionFallback(usd, usdReserve, address(0), 0);
        t.approveConversionFallback(token, fallbackFeed, alternate, altFee);
        _preserveInstallation();
        vm.rollFork(observation);
        deal(token, address(t), stable ? 200e6 : 0.1 ether);
    }

    function _preserveInstallation() private {
        vm.makePersistent(address(t), address(policy), t.swapFeeds(usd));
        vm.makePersistent(t.swapFeeds(token));
        address composite = policy.stableMarketFeed();
        if (composite != address(0)) vm.makePersistent(composite);
        if (block.chainid == 42161 && token != ARB_WETH) vm.makePersistent(t.swapFeeds(ARB_WETH));
    }

    function _configure(bool stable) private {
        bool arb = block.chainid == 42161;
        token = arb
            ? (stable ? 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9 : ARB_WETH)
            : 0x4200000000000000000000000000000000000006;
        usd = arb ? 0xaf88d065e77c8cC2239327C5EDb3A432268e5831 : 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
        seq = arb ? 0xFdB631F5EE196F0ed6FAa767959853A9F217697D : 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
        usdReserve = arb ? 0x4BAD96DD1C7D541270a0C92e1D4e5f12EEEA7a57 : 0xDd87FD0FD6F68AcB6897d05fCf31F3AB1165a49F;
        usdFeed = arb ? 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3 : 0x7e860098F58bBFC8648a4311b374B1D669a2bc6B;
        original = arb ? 0xE592427A0AEce92De3Edee1F18E0157C05861564 : 0xFB7eF66a7e61224DD6FcD0D7d9C3be5C8B049b9f;
        alternate = arb ? 0x8A21F6768C1f8075791D08546Dadf6daA0bE820c : 0x1b81D678ffb9C0263b24A97847620C99d213eB14;
        raw = arb
            ? (stable ? 0x3f3f5dF88dC9F13eac63DF89EC16ef6e7E25DdE7 : ARB_ETH_USD)
            : 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
        primaryFee = stable ? 100 : 500;
        altFee = arb && !stable ? 500 : 100;
        t = new Treasury(usd, original, 10e6, false, 0);
        fallbackFeed = stable
            ? t.conversionFallback().stableMarketFeed()
            : (arb ? ARB_ETH_BACKUP : 0xe8D9FbC10e00ecc9f0694617075fDAF657a76FB2);
        policy = t.conversionFallback();
        t.setSwapFeed(token, address(new SequencerCheckedAggregator(raw, seq, 3600)), 100, 3600);
        t.setSwapFeed(usd, address(new SequencerCheckedAggregator(usdFeed, seq, 3600)), 100, 3600);
        t.setSwapPoolFee(token, primaryFee);
        t.setPublicConversion(token, stable ? 200e6 : 0.1 ether, 1e6, 1 hours);
        t.setConversionBountyCooldown(6 hours, 100);
        t.setConversionBounty(true, 500000);
        t.installGovernancePolicy(address(this), address(this), address(this));
        t.sealAsset(token);
        t.sealAsset(usd);
        if (stable) {
            // The Arbitrum launch uses one Treasury for WETH, USDC and USD₮0.
            t.setSwapFeed(ARB_WETH, address(new SequencerCheckedAggregator(ARB_ETH_USD, seq, 1 hours)), 100, 1 hours);
            t.setSwapPoolFee(ARB_WETH, 500);
            t.setPublicConversion(ARB_WETH, 0.1 ether, 1e6, 1 hours);
            t.sealAsset(ARB_WETH);
        }
        t.sealConfiguration();
    }

    function _coolConversion() private {
        vm.cool(IFallbackFactory(IFallbackRouter(alternate).factory()).getPool(token, usd, altFee));
        vm.cool(t.swapFeeds(token));
        vm.cool(t.swapFeeds(usd));
        vm.cool(address(t.conversionFallback()));
        vm.cool(seq);
        vm.cool(raw);
        vm.cool(original);
        vm.cool(alternate);
        vm.cool(fallbackFeed);
        vm.cool(token);
        vm.cool(usd);
        vm.cool(0xa17aFCAb059F3C6751F5B64347b5a503C3291868);
        vm.cool(0x49b720F1Aab26260BEAec93A7BeB5BF2925b2A8F);
        vm.cool(address(t));
    }

    function _failPrimary() private {
        address factory = IFallbackRouter(original).factory();
        vm.mockCall(factory, abi.encodeCall(IFallbackFactory.getPool, (token, usd, primaryFee)), abi.encode(address(0)));
        vm.mockCallRevert(raw, abi.encodeWithSignature("latestRoundData()"), "source unavailable");
    }

    function testRealBackupProxySourceDriftFailsClosed() public {
        _prepare(false);
        _failPrimary();
        assertEq(policy.feedFor(token), fallbackFeed);
        vm.mockCall(fallbackFeed, abi.encodeWithSignature("aggregator()"), abi.encode(usdReserve));
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        policy.feedFor(token);
    }

    function testRealSwapAndOracleFailoverThenReturnToPrimary() public {
        _prepare(false);
        assertEq(t.effectiveConversionFeed(token), t.swapFeeds(token));
        _failPrimary();
        assertEq(t.effectiveConversionFeed(token), fallbackFeed);
        _coolConversion();
        uint256 beforeUsd = IERC20(usd).balanceOf(address(t));
        uint256 keeperBefore = IERC20(usd).balanceOf(address(this));
        uint256 start = gasleft();
        uint256 received = t.convertSourceFeeChunk{gas: 1_200_000}(address(t), token, 0.04 ether);
        emit log_named_uint("WETH backup conversion gas", start - gasleft());
        assertGt(received, 60e6);
        assertEq(IERC20(usd).balanceOf(address(t)) - beforeUsd, received - 500000);
        assertEq(t.lastConversionBountyAt(), block.timestamp);
        assertEq(IERC20(usd).balanceOf(address(this)) - keeperBefore, 500000);
        assertEq(IERC20(token).balanceOf(address(t)), 0.06 ether);
        assertEq(IERC20(token).allowance(address(t), alternate), 0);
        vm.clearMockedCalls();
        (address router,,) = t.conversionFallback().routeFor(token);
        assertEq(router, original);
        assertEq(t.effectiveConversionFeed(token), t.swapFeeds(token));
        assertGt(t.convertSourceFeeChunk(address(t), token, 0.01 ether), 10e6);
    }

    function testRealPositivePrimaryProbeThenBackupAndPrimaryRecoveryWithinKeeperGas() public {
        _prepare(false);
        address source = address(t);
        address keeper = address(0xB017);
        address primaryMarket = policy.primaryDirectMarket(token);
        address backupMarket = IFallbackFactory(IFallbackRouter(alternate).factory()).getPool(token, usd, altFee);
        (uint256 cap, uint256 minimum, uint64 cooldown) = t.sourceConversionLimits(source, token);
        assertEq(cap, 0.1 ether);
        assertEq(minimum, 1e6);
        assertEq(cooldown, 1 hours);
        assertTrue(primaryMarket != backupMarket);
        assertGt(IERC20(usd).balanceOf(primaryMarket), minimum);
        (address selected, uint24 tier,) = policy.routeForSource(source, token);
        assertEq(selected, original);
        assertEq(tier, primaryFee);

        // The router, callback and pricing all run on fork state. Only the primary venue's final
        // input payment is made unavailable, after its pool has already computed the swap.
        bytes memory payment = abi.encodeCall(IERC20.transferFrom, (source, primaryMarket, 0.04 ether));
        vm.mockCallRevert(token, payment, bytes("primary settlement temporarily unavailable"));
        _measureKeeperThreshold(keeper, 0.04 ether, "accepted budget: late primary failure and backup");
        vm.expectCall(token, payment, 1);
        uint256 primaryBefore = IERC20(token).balanceOf(primaryMarket);
        uint256 backupBefore = IERC20(token).balanceOf(backupMarket);
        uint256 treasuryBefore = IERC20(usd).balanceOf(source);
        uint256 keeperBefore = IERC20(usd).balanceOf(keeper);
        uint256 received = _keeperGasChunk(keeper, 0.04 ether, "late failure then real backup");
        assertGt(received, 60e6);
        assertEq(IERC20(token).balanceOf(primaryMarket), primaryBefore);
        assertEq(IERC20(token).balanceOf(backupMarket) - backupBefore, 0.04 ether);
        assertEq(IERC20(usd).balanceOf(source) - treasuryBefore, received - 500000);
        assertEq(IERC20(usd).balanceOf(keeper) - keeperBefore, 500000);
        assertEq(t.cumulativeUsdcRevenue(source), received);
        assertEq(t.pendingRevenue(source, token), 0.06 ether);

        vm.clearMockedCalls();
        (selected, tier,) = policy.routeForSource(source, token);
        assertEq(selected, original);
        assertEq(tier, primaryFee);
        _measureKeeperThreshold(keeper, 0.01 ether, "accepted budget: recovered primary");
        uint256 recovered = _keeperGasChunk(keeper, 0.01 ether, "recovered primary");
        assertGt(recovered, 10e6);
        assertEq(IERC20(token).balanceOf(primaryMarket) - primaryBefore, 0.01 ether);
        assertEq(IERC20(token).balanceOf(backupMarket) - backupBefore, 0.04 ether);
        assertEq(IERC20(usd).balanceOf(source) - treasuryBefore, received + recovered - 500000);
        assertEq(IERC20(usd).balanceOf(keeper) - keeperBefore, 500000);
        assertEq(t.cumulativeUsdcRevenue(source), received + recovered);
        assertEq(t.pendingRevenue(source, token), 0.05 ether);
        assertEq(IERC20(token).allowance(source, original), 0);
        assertEq(IERC20(token).allowance(source, alternate), 0);
    }

    function _coldKeeperConversion() private {
        address primaryFactory = IFallbackRouter(original).factory();
        address backupFactory = IFallbackRouter(alternate).factory();
        address primaryMarket = policy.primaryDirectMarket(token);
        _coolConversion();
        vm.cool(primaryFactory);
        vm.cool(backupFactory);
        vm.cool(primaryMarket);
        vm.cool(usdFeed);
        vm.cool(address(AutonomousRevenueLib));
        vm.cool(address(TreasuryPolicyLib));
        vm.cool(address(TreasurySettlementLib));
    }

    function _intrinsicGas(bytes memory data) private pure returns (uint256 cost) {
        cost = 21_000;
        for (uint256 i; i < data.length; ++i) cost += data[i] == 0 ? 4 : 16;
    }

    /// Reuse the exact keeper calldata, sender and pre-conversion state for every estimate.
    /// The final live call independently proves the declared ceiling can settle.
    function _measureKeeperThreshold(address keeper, uint256 amount, string memory label) private {
        bytes memory data = abi.encodeCall(t.convertSourceFeeChunk, (address(t), token, amount));
        uint256 intrinsic = _intrinsicGas(data);
        uint256 low = intrinsic;
        uint256 high = KEEPER_TRANSACTION_GAS;
        while (high - low > 5_000) {
            uint256 attempt = (low + high) / 2;
            uint256 snapshot = vm.snapshotState();
            _coldKeeperConversion();
            vm.prank(keeper, keeper);
            (bool ok,) = address(t).call{gas: attempt - intrinsic}(data);
            assertTrue(vm.revertToStateAndDelete(snapshot));
            if (ok) high = attempt;
            else low = attempt;
        }
        emit log_named_uint(label, high);
    }

    function _keeperGasChunk(address keeper, uint256 amount, string memory label) private returns (uint256 received) {
        bytes memory data = abi.encodeCall(t.convertSourceFeeChunk, (address(t), token, amount));
        uint256 intrinsic = _intrinsicGas(data);
        _coldKeeperConversion();
        vm.prank(keeper, keeper);
        received = t.convertSourceFeeChunk{gas: KEEPER_TRANSACTION_GAS - intrinsic}(address(t), token, amount);
        emit log_named_uint(label, intrinsic + IForkFrameGas(address(vm)).lastFrameGas().gasTotalUsed);
    }

    function testRotateBackupRouteOnExistingChain() public {
        _prepare(false);
        // Select a different fee tier over a real, funded market on this fork.
        IFallbackFactory factory = IFallbackFactory(IFallbackRouter(original).factory());
        uint24[3] memory tiers = [uint24(3000), uint24(100), uint24(10000)];
        uint24 replacementFee;
        for (uint256 i; i < tiers.length; ++i) {
            address market = factory.getPool(token, usd, tiers[i]);
            if (tiers[i] != primaryFee && market.code.length != 0 && IERC20(usd).balanceOf(market) > 0) {
                replacementFee = tiers[i];
                break;
            }
        }
        assertGt(replacementFee, 0);
        policy.scheduleConversionFallbackRotation(token, address(0), original, replacementFee, address(0));
        (uint64 id, uint64 executableAt,,,,) = t.conversionFallback().pendingRotations(token);
        vm.expectRevert();
        policy.executeConversionFallbackRotation(token, id);
        vm.warp(executableAt);
        policy.executeConversionFallbackRotation(token, id);
        (address feed,,,address router,uint24 tier) = t.conversionFallback().backups(token);
        assertEq(feed, fallbackFeed);
        assertEq(router, original);
        assertEq(tier, replacementFee);
        (,tier,) = t.conversionFallback().routeFor(token);
        assertEq(tier,primaryFee);
        vm.mockCall(usd,abi.encodeCall(IERC20.balanceOf,(factory.getPool(token,usd,primaryFee))),abi.encode(0));
        (,tier,) = t.conversionFallback().routeFor(token);
        assertEq(tier,replacementFee);
    }

    function testRealSealedWethOracleOriginSurvivesOutageThroughRecoveryNotice() public {
        vm.rollFork(block.chainid == 42161 ? 517064902 : 52985377);
        _configure(false);
        address primary = t.swapFeeds(token);
        address realOrigin = IForkOracleProxy(raw).aggregator();
        assertGt(realOrigin.code.length, 0);
        assertTrue(realOrigin != raw);
        assertEq(address(SequencerCheckedAggregator(primary).underlyingFeed()), raw);
        assertEq(policy.sealedPrimaryOrigin(token), realOrigin);
        (address previous, address guard, uint32 grace,,) = policy.backups(token);
        assertEq(previous, address(0));
        assertEq(guard, seq);
        assertEq(grace, 1 hours);

        (,int256 price,,,) = SequencerCheckedAggregator(primary).latestRoundData();
        TreasuryLimitMockFeed candidate = new TreasuryLimitMockFeed(price);
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(price);
        address aliasFeed = address(new SequencerCheckedAggregator(raw, seq, 1 hours));
        _preserveInstallation();
        vm.makePersistent(address(candidate), address(witness));
        vm.etch(primary, bytes(""));
        _disableWethProxy();
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        policy.scheduleOracleRecovery(token, address(candidate), aliasFeed);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        policy.scheduleOracleRecovery(token, address(candidate), realOrigin);
        policy.scheduleOracleRecovery(token, address(candidate), address(witness));
        (uint64 id, uint64 earliest,,,,) = policy.pendingRotations(token);
        assertEq(earliest, vm.getBlockTimestamp() + 7 days);
        bytes32 origins = keccak256(abi.encode(realOrigin, address(candidate), address(witness)));
        assertEq(policy.pendingRecoveryOrigins(token), origins);
        vm.warp(earliest - 1);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        policy.executeConversionFallbackRotation(token, id);

        // Set the two test observations to the actual ETH/USD price at the later archive block.
        // The sequencer, USDC oracle, router and swap market continue to use chain state.
        vm.clearMockedCalls();
        vm.rollFork(block.chainid == 42161 ? 525698847 : 59522038);
        assertGe(vm.getBlockTimestamp(), earliest);
        assertEq(primary.code.length, 0);
        (,price,,,) = AggregatorV3Interface(raw).latestRoundData();
        candidate.setAnswer(price);
        witness.setAnswer(price);
        _disableWethProxy();
        address keeper = address(0xB017);
        vm.prank(keeper);
        policy.executeConversionFallbackRotation(token, id);
        (address installedWitness, bytes32 installedOrigins) = policy.recoveryEvidence(token);
        assertEq(installedWitness, address(witness));
        assertEq(installedOrigins, origins);
        assertEq(t.effectiveConversionFeed(token), address(candidate));
        uint256 beforeUsd = IERC20(usd).balanceOf(address(t));
        deal(token, address(t), 0.04 ether);
        uint256 received = _keeperGasChunk(keeper, 0.04 ether, "real settlement after oracle recovery");
        assertGt(received, 60e6);
        assertEq(IERC20(usd).balanceOf(address(t)) - beforeUsd, received - 500000);
        assertEq(t.cumulativeUsdcRevenue(address(t)), received);
    }

    function _disableWethProxy() private {
        vm.mockCallRevert(raw, abi.encodeCall(IForkOracleProxy.aggregator, ()), bytes("WETH proxy metadata unavailable"));
        vm.mockCallRevert(raw, abi.encodeWithSignature("latestRoundData()"), bytes("WETH proxy price unavailable"));
    }

    function testDustBelowSourceMinimumUsesBackupAndExactMinimumRestoresPrimary() public {
        _prepare(false);
        address pool = policy.primaryDirectMarket(token);
        assertEq(pool, IFallbackFactory(IFallbackRouter(original).factory()).getPool(token, usd, primaryFee));
        (,uint256 minimum,) = t.sourceConversionLimits(address(t),token);
        assertEq(minimum, 1e6);
        vm.mockCall(usd, abi.encodeCall(IERC20.balanceOf, (pool)), abi.encode(minimum - 1));
        (address selected,,) = policy.routeFor(token);
        assertEq(selected, alternate);
        // A second source on the same route can have a lower minimum. Neither source
        // inherits the requested input or the other source's settlement threshold.
        address other = address(0xB017);
        vm.mockCall(address(t), abi.encodeCall(t.sourceConversionLimits, (other,token)), abi.encode(1 ether,minimum - 1,uint64(1 hours)));
        (selected,,) = policy.routeForSource(other, token);
        assertEq(selected, original);
        assertGt(t.convertSourceFeeChunk(address(t), token, 0.04 ether), 60e6);
        vm.mockCall(usd, abi.encodeCall(IERC20.balanceOf, (pool)), abi.encode(minimum));
        (selected,,) = policy.routeFor(token);
        assertEq(selected, original);
    }

    function testSafeCanApproveAndRotateAnIndependentRouteWhilePrimaryLookupIsDown() public {
        _configure(false);
        IFallbackFactory factory = IFallbackFactory(IFallbackRouter(original).factory());
        address primary = policy.primaryDirectMarket(token);
        assertEq(primary, factory.getPool(token,usd,primaryFee));
        uint24[3] memory tiers = [uint24(3000), uint24(100), uint24(10000)];
        uint24 replacement;
        for (uint256 i; i < tiers.length; ++i) {
            address pool = factory.getPool(token,usd,tiers[i]);
            if (pool.code.length != 0 && IERC20(usd).balanceOf(pool) >= 1e6) { replacement = tiers[i]; break; }
        }
        assertGt(replacement,0);
        vm.mockCallRevert(address(factory),abi.encodeCall(factory.getPool,(token,usd,primaryFee)),bytes("market unavailable"));
        t.approveConversionFallback(token,address(0),alternate,altFee);
        vm.prank(address(0xB017)); vm.expectRevert();
        policy.scheduleConversionFallbackRotation(token,address(0),original,replacement,address(0));
        policy.scheduleConversionFallbackRotation(token,address(0),original,replacement,address(0));
        (uint64 id,uint64 deadline,,,,) = policy.pendingRotations(token);
        (address selected,,) = policy.routeFor(token);
        assertEq(selected,alternate);
        vm.expectRevert(); policy.executeConversionFallbackRotation(token,id);
        vm.warp(deadline);
        vm.prank(address(0xB017)); policy.executeConversionFallbackRotation(token,id);
        (,uint24 selectedFee,) = policy.routeFor(token);
        assertEq(selectedFee,replacement);
        vm.clearMockedCalls();
        (,selectedFee,) = policy.routeFor(token);
        assertEq(selectedFee,primaryFee);
        assertEq(policy.primaryDirectMarket(token),primary);
    }

    function testIntegerAssetFeedPreservesSubDollarSettlementAndFractionalInput() public {
        _prepare(false);
        uint256 finish = vm.getBlockTimestamp();
        (,int256 actual,,,) = SequencerCheckedAggregator(t.swapFeeds(token)).latestRoundData();
        int256 dollars = (actual + 5e7) / 1e8;
        vm.warp(finish - 48 hours);
        TreasuryLimitMockFeed next = new TreasuryLimitMockFeed(dollars);
        vm.mockCall(address(next),abi.encodeWithSignature("decimals()"),abi.encode(uint8(0)));
        _freshRound(raw,actual);
        policy.scheduleConversionFallbackRotation(token,address(next),address(0),0,address(0));
        (uint64 id,uint64 deadline,,,,) = policy.pendingRotations(token);
        assertEq(deadline, finish);
        vm.warp(deadline);
        _freshRound(raw,actual);
        policy.executeConversionFallbackRotation(token,id);
        vm.mockCallRevert(raw,abi.encodeWithSignature("latestRoundData()"),bytes("primary feed offline"));
        assertEq(t.effectiveConversionFeed(token),address(next));
        for(uint256 price = 99_990_000; price <= 100_010_000; price += 10_000) {
            _freshRound(usdFeed,int256(price));
            (uint256 amount,uint256 minimum,) = t.previewFeeConversion(token);
            assertEq(amount,0.1 ether);
            uint256 theoretical = amount * uint256(dollars) * 1e14 / (1e18 * price);
            assertEq(minimum,theoretical * 9900 / 10_000);
        }
        assertGt(t.convertSourceFeeChunk(address(t),token,0.04 ether),60e6);
    }

    function testRotatePresetOracleWithIndependentPricesAndKeepStableLimit() public {
        bool composite = block.chainid == 42161;
        _prepare(composite);
        (,int256 answer,,,) = SequencerCheckedAggregator(t.swapFeeds(token)).latestRoundData();
        // The wrapper normalizes prices to 8 decimals. Only the replacement sources
        // and oracle round timestamps after advancing the local clock are simulated.
        assertEq(SequencerCheckedAggregator(t.swapFeeds(token)).decimals(), 8);
        TreasuryLimitMockFeed next = new TreasuryLimitMockFeed(answer);
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(answer);
        if (composite) {
            vm.expectRevert();
            policy.scheduleConversionFallbackRotation(token,address(next),address(0),0,address(0));
            vm.expectRevert();
            policy.scheduleConversionFallbackRotation(token,address(next),address(0),0,address(next));
        }
        policy.scheduleConversionFallbackRotation(token,address(next),address(0),0,composite ? address(witness) : address(0));
        (uint64 id,uint64 executableAt,,,,) = t.conversionFallback().pendingRotations(token);
        vm.warp(executableAt);
        _freshRound(raw, answer);
        _freshRound(usdFeed, 1e8);
        policy.executeConversionFallbackRotation(token,id);
        vm.mockCallRevert(raw,abi.encodeWithSignature("latestRoundData()"),"unavailable");
        assertEq(t.effectiveConversionFeed(token),address(next));
        if (composite) {
            assertEq(t.conversionFallback().previewLimit(token,200e6),100e6);
            witness.setAnswer(answer * 1003 / 1000);
            vm.expectRevert();
            t.effectiveConversionFeed(token);
            witness.setAnswer(answer);
            vm.mockCall(address(witness), abi.encodeWithSignature("underlyingFeed()"), abi.encode(address(next)));
            vm.expectRevert();
            t.effectiveConversionFeed(token);
        }
    }

    function _freshRound(address feed, int256 price) private {
        uint256 now_ = vm.getBlockTimestamp();
        vm.mockCall(feed,abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1),price,now_,now_,uint80(1)));
    }

    function testFirstUsdcApprovalWaitsForTwoRealFreshRounds() public {
        bool arb = block.chainid == 42161;
        vm.rollFork(arb ? 517077424 : 52918927);
        _configure(false);
        _preserveInstallation();
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.approveConversionFallback(usd, usdReserve, address(0), 0);
        (address empty,,,,) = policy.backups(usd);
        assertEq(empty, address(0));
        vm.rollFork(arb ? 517177402 : 52985377);
        _assertHistoricalSpread(t.swapFeeds(usd), usdReserve, 25);
        t.approveConversionFallback(usd, usdReserve, address(0), 0);
        (address installed,,,,) = policy.backups(usd);
        assertEq(installed, usdReserve);
    }

    function testInitialCatalogueApprovalsAreAtomicAndCanBeRetriedAtRealPrices() public {
        bool arb = block.chainid == 42161;
        vm.rollFork(arb ? 517177402 : 52918927);
        _configure(arb);
        _preserveInstallation();
        address weth = arb ? ARB_WETH : token;
        // In both cases at least one valid earlier call must roll back with the last oracle.
        vm.expectRevert();
        this.approveCatalogueBackups();
        (address previous,,,address previousRouter,) = policy.backups(weth);
        assertEq(previous, address(0));
        assertEq(previousRouter, address(0));
        (previous,,,,) = policy.backups(usd);
        assertEq(previous, address(0));
        vm.rollFork(arb ? 517196999 : 52985377);
        this.approveCatalogueBackups();
        (address installed,,,address route,) = policy.backups(weth);
        assertEq(installed, arb ? ARB_ETH_BACKUP : fallbackFeed);
        assertEq(route, alternate);
        (installed,,,,) = policy.backups(usd);
        assertEq(installed, usdReserve);
        if (arb) {
            (installed,,,,) = policy.backups(token);
            assertEq(installed, policy.stableMarketFeed());
        }
    }

    function testInitialCatalogueAtRehearsalBlock() public {
        bool arb = block.chainid == 42161;
        vm.rollFork(arb ? 517061000 : 52985377);
        _configure(arb);
        // Allow ten minutes of local mining before signing the Arbitrum rehearsal batch.
        if (arb) vm.warp(vm.getBlockTimestamp() + 10 minutes);
        this.approveCatalogueBackups();
        (address installed,,,,) = policy.backups(usd);
        assertEq(installed, usdReserve);
    }

    // One EVM transaction with the same calls and ordering as the preset Safe batch.
    function approveCatalogueBackups() external {
        require(msg.sender == address(this));
        if (block.chainid == 42161) t.approveConversionFallback(ARB_WETH, ARB_ETH_BACKUP, alternate, 500);
        else t.approveConversionFallback(token, fallbackFeed, alternate, altFee);
        t.approveConversionFallback(usd, usdReserve, address(0), 0);
        if (block.chainid == 42161) t.approveConversionFallback(token, fallbackFeed, alternate, altFee);
    }

    function testFirstWethApprovalWithRealOutageOrPriceDivergenceAndRecovery() public {
        bool arb = block.chainid == 42161;
        vm.rollFork(arb ? 517069195 : 57394534);
        _configure(false);
        _preserveInstallation();
        // On Base both prices are fresh but differ by 57.92 bps. On Arbitrum the reserve is stale.
        if (!arb) _assertHistoricalSpread(t.swapFeeds(token), fallbackFeed, 58);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.approveConversionFallback(token, fallbackFeed, alternate, altFee);
        (address empty,,,address noRoute,) = policy.backups(token);
        assertEq(empty, address(0));
        assertEq(noRoute, address(0));
        vm.rollFork(arb ? 517089945 : 57404569);
        _assertHistoricalSpread(t.swapFeeds(token), fallbackFeed, 50);
        t.approveConversionFallback(token, fallbackFeed, alternate, altFee);
        (address installed,,,address route,) = policy.backups(token);
        assertEq(installed, fallbackFeed);
        assertEq(route, alternate);
    }

    function testFirstPresetPriceBoundsAndExactIdentity() public {
        _configure(block.chainid == 42161);
        _checkFirstPresetBounds(usd, usdFeed, usdReserve, 25);
        _checkFirstPresetBounds(token, raw, fallbackFeed, block.chainid == 42161 ? 25 : 50);
    }

    function _checkFirstPresetBounds(address asset, address source, address preset, uint256 limit) private {
        // Isolate the inclusive arithmetic on the actual preset addresses.
        // Separate historical tests above read the unmodified oracle contracts.
        _freshRound(source, 1e8);
        address differentSource = address(new TreasuryLimitMockFeed(1e8));
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.approveConversionFallback(asset, differentSource, address(0), 0);
        uint256 stale = vm.getBlockTimestamp() - 3601;
        vm.mockCall(preset, abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(1e8), stale, stale, uint80(1)));
        vm.expectRevert();
        t.approveConversionFallback(asset, preset, address(0), 0);
        int256 margin = int256(1e8 * limit / 10000);
        _freshRound(preset, 1e8 - margin - 1);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.approveConversionFallback(asset, preset, address(0), 0);
        _freshRound(preset, 1e8 + margin + 1);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        t.approveConversionFallback(asset, preset, address(0), 0);
        _freshRound(preset, 1e8 + margin);
        t.approveConversionFallback(asset, preset, address(0), 0);
        (address installed,,,,) = policy.backups(asset);
        assertEq(installed, preset);
    }

    function testHistoricalWethRotation() public {
        bool arb = block.chainid == 42161;
        _historicalRotation(arb ? 524596778 : 59172123, arb ? 525175761 : 60036122, false, false);
    }

    function testHistoricalSettlementRotation() public {
        bool arb = block.chainid == 42161;
        _historicalRotation(arb ? 522869752 : 53332674, arb ? 523461964 : 53419076, true, false);
    }

    function testHistoricalStableRotationOrNoBasePreset() public {
        if (block.chainid == 8453) {
            _prepare(false);
            assertEq(policy.stableMarketFeed(), address(0));
            return;
        }
        _historicalRotation(523051736, 523636972, false, true);
    }

    function _historicalRotation(uint256 start, uint256 finish, bool settlement, bool stable) private {
        _prepareAt(stable, start);
        address asset = settlement ? usd : token;
        address primary = t.swapFeeds(asset);
        address replacement;
        if (stable) {
            // Set up a previous provider so the real Camelot/Curve composite can be
            // proposed as its replacement. All mocked rounds are cleared before
            // either measured checkpoint.
            uint256 checkpoint = vm.getBlockTimestamp();
            vm.warp(checkpoint - 48 hours);
            TreasuryLimitMockFeed prior = new TreasuryLimitMockFeed(1e8);
            TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(1e8);
            _freshRound(raw, 1e8);
            _freshRound(usdFeed, 1e8);
            policy.scheduleConversionFallbackRotation(asset, address(prior), address(0), 0, address(witness));
            (uint64 priorId,,,,,) = policy.pendingRotations(asset);
            vm.warp(checkpoint);
            _freshRound(raw, 1e8);
            _freshRound(usdFeed, 1e8);
            policy.executeConversionFallbackRotation(asset, priorId);
            vm.clearMockedCalls();
            replacement = policy.stableMarketFeed();
        } else {
            // The new wrapper forwards both rounds to the original RedStone proxy.
            replacement = address(new SequencerCheckedAggregator(settlement ? usdReserve : fallbackFeed, seq, 1 hours));
        }
        vm.makePersistent(address(t), address(policy), replacement);
        vm.makePersistent(t.swapFeeds(token), t.swapFeeds(usd));
        _assertHistoricalSpread(primary, replacement, settlement || stable ? 25 : 50);
        policy.scheduleConversionFallbackRotation(asset, replacement, address(0), 0, address(0));
        (uint64 id,uint64 earliest,,,,) = policy.pendingRotations(asset);
        vm.rollFork(finish);
        assertGe(vm.getBlockTimestamp(), earliest);
        _assertHistoricalSpread(primary, replacement, settlement || stable ? 25 : 50);
        vm.prank(address(1122));
        policy.executeConversionFallbackRotation(asset, id);
        (address installed,,,,) = policy.backups(asset);
        assertEq(installed, replacement);
        assertEq(policy.feedFor(asset), primary);
    }

    function _assertHistoricalSpread(address primary, address reserve, uint256 bps) private view {
        // Both wrappers and the USD₮0 market composite report eight decimals.
        assertEq(SequencerCheckedAggregator(primary).decimals(), 8);
        assertEq(SequencerCheckedAggregator(reserve).decimals(), 8);
        (,int256 a,,uint256 t1,) = SequencerCheckedAggregator(primary).latestRoundData();
        (,int256 b,,uint256 t2,) = SequencerCheckedAggregator(reserve).latestRoundData();
        assertGt(a, 0);
        assertGt(b, 0);
        assertLe(vm.getBlockTimestamp() - t1, 1 hours);
        assertLe(vm.getBlockTimestamp() - t2, 1 hours);
        assertLe(uint256(a > b ? a-b : b-a) * 10000, uint256(a) * bps);
    }

    function testWethRotationAtHistoricalPeakAndRecovery() public {
        bool arb = block.chainid == 42161;
        _prepareAt(false, arb ? 522424168 : 56521490);
        address primary = t.swapFeeds(token);
        address next = address(new SequencerCheckedAggregator(fallbackFeed, seq, 1 hours));
        vm.makePersistent(address(t), address(policy), next);
        vm.makePersistent(primary);
        policy.scheduleConversionFallbackRotation(token, next, address(0), 0, address(0));
        (uint64 id,uint64 earliest,,,,) = policy.pendingRotations(token);
        vm.rollFork(arb ? 523050250 : 57394534);
        assertGe(vm.getBlockTimestamp(), earliest);
        if (!arb) {
            // Real 57.9166 bps: both feeds were fresh and the old 200 bps rule would pass.
            _assertHistoricalSpread(primary, next, 200);
            vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
            policy.executeConversionFallbackRotation(token, id);
            (address previous,,,,) = policy.backups(token);
            assertEq(previous, fallbackFeed);
            (uint64 pending,,,,,) = policy.pendingRotations(token);
            assertEq(pending, id);
            vm.rollFork(57404569); // Same request, 33 minutes 27 seconds later.
        }
        _assertHistoricalSpread(primary, next, 50);
        policy.executeConversionFallbackRotation(token, id);
        (address installed,,,,) = policy.backups(token);
        assertEq(installed, next);
    }

    function testRotationBoundsBothSidesAndOtherChainIdentities() public {
        _prepare(false);
        assertEq(policy.rotationDeviationBps(token), 50);
        assertEq(policy.rotationDeviationBps(usd), 25);
        assertEq(policy.rotationDeviationBps(address(999)), 50);
        address foreignWeth = block.chainid == 42161
            ? 0x4200000000000000000000000000000000000006 : 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
        assertEq(policy.rotationDeviationBps(foreignWeth), 50);
        for (int256 sign = -1; sign <= 1; sign += 2) {
            _checkBoundary(token, raw, 2000e8, 50, sign, false);
            _checkBoundary(usd, usdFeed, 1e8, 25, sign, false);
        }
    }

    function testStableRotationBoundsBothIndependentPrices() public {
        if (block.chainid == 8453) {
            _prepare(false);
            assertEq(policy.rotationDeviationBps(0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9), 50);
            return;
        }
        _prepare(true);
        assertEq(policy.rotationDeviationBps(token), 25);
        _checkBoundary(token, raw, 1e8, 25, -1, true);
        _checkBoundary(token, raw, 1e8, 25, 1, true);
    }

    function _checkBoundary(address asset, address source, int256 referencePrice, int256 bps, int256 sign, bool stable) private {
        int256 edge = referencePrice + sign * (referencePrice * bps / 10000);
        TreasuryLimitMockFeed next = new TreasuryLimitMockFeed(edge);
        TreasuryLimitMockFeed witness = new TreasuryLimitMockFeed(edge);
        address second = stable ? address(witness) : address(0);
        _freshRound(source, referencePrice);
        if (stable) _freshRound(usdFeed, 1e8);
        next.setAnswer(edge + sign);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        policy.scheduleConversionFallbackRotation(asset, address(next), address(0), 0, second);
        next.setAnswer(edge);
        if (stable) {
            witness.setAnswer(edge + sign);
            vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
            policy.scheduleConversionFallbackRotation(asset, address(next), address(0), 0, second);
            witness.setAnswer(edge);
        }
        policy.scheduleConversionFallbackRotation(asset, address(next), address(0), 0, second);
        (uint64 id,uint64 earliest,,,,) = policy.pendingRotations(asset);
        vm.warp(earliest);
        _freshRound(source, referencePrice);
        if (stable) _freshRound(usdFeed, 1e8);
        if (stable) witness.setAnswer(edge + sign); else next.setAnswer(edge + sign);
        vm.expectRevert(TreasuryConversionFallback.InvalidBackup.selector);
        policy.executeConversionFallbackRotation(asset, id);
        if (stable) witness.setAnswer(edge); else next.setAnswer(edge);
        policy.executeConversionFallbackRotation(asset, id);
        (address installed,,,,) = policy.backups(asset);
        assertEq(installed, address(next));
    }

    function testRotatedSettlementFeedKeepsMinimumOutputAtSixDecimals() public { _checkSettlementPrecision(6); }
    function testRotatedSettlementFeedKeepsMinimumOutputAtEighteenDecimals() public { _checkSettlementPrecision(18); }

    function _checkSettlementPrecision(uint8 precision) private {
        bool stable = block.chainid == 42161;
        _prepare(stable);
        uint256 observedAt = vm.getBlockTimestamp();
        // Schedule earlier and finish at the fork timestamp to retain the markets' real observations.
        vm.warp(observedAt - 48 hours);
        TreasuryLimitMockFeed next = new TreasuryLimitMockFeed(int256(10 ** uint256(precision)));
        vm.mockCall(address(next), abi.encodeWithSignature("decimals()"), abi.encode(precision));
        _freshRound(usdFeed, 1e8);
        policy.scheduleConversionFallbackRotation(usd, address(next), address(0), 0, address(0));
        (uint64 id, uint64 executableAt,,,,) = policy.pendingRotations(usd);
        assertEq(executableAt, observedAt);
        vm.warp(executableAt);
        _freshRound(usdFeed, 1e8);
        policy.executeConversionFallbackRotation(usd, id);
        _failPrimary();
        (, uint256 beforeMinimum,) = t.previewFeeConversion(token);
        assertGt(beforeMinimum, 0);
        vm.mockCallRevert(usdFeed, abi.encodeWithSignature("latestRoundData()"), "settlement price unavailable");
        assertEq(t.effectiveConversionFeed(usd), address(next));
        (, uint256 afterMinimum,) = t.previewFeeConversion(token);
        assertEq(afterMinimum, beforeMinimum);
    }

    function testUsdcBackupOnlySettlesWithARecentRealRound() public {
        _prepare(false);
        vm.mockCallRevert(usdFeed, abi.encodeWithSignature("latestRoundData()"), "USD primary unavailable");
        vm.expectRevert(TreasuryConversionFallback.OracleUnavailable.selector);
        t.effectiveConversionFeed(usd);
        uint256 revenue = IERC20(token).balanceOf(address(t));
        vm.expectRevert();
        t.convertSourceFeeChunk(address(t), token, 0.04 ether);
        assertEq(IERC20(token).balanceOf(address(t)), revenue);
        assertEq(t.lastConversionBountyAt(), 0);
        vm.clearMockedCalls();
        // RedStone posted a fresh, independent USDC observation at these blocks.
        vm.rollFork(block.chainid == 42161 ? 525552358 : 59258238);
        vm.mockCallRevert(usdFeed, abi.encodeWithSignature("latestRoundData()"), "USD primary unavailable");
        assertEq(t.effectiveConversionFeed(usd), usdReserve);
        vm.clearMockedCalls();
        // At the original block the primary genuinely satisfies the sealed age again.
        vm.rollFork(block.chainid == 42161 ? 525698847 : 59522038);
        assertEq(t.effectiveConversionFeed(usd), t.swapFeeds(usd));
    }

    function testStableTwoMarketPriceAndCappedSaleOrNoForeignChainAdapter() public {
        if (block.chainid == 8453) {
            _prepare(false);
            assertEq(t.conversionFallback().stableMarketFeed(), address(0));
            return;
        }
        _prepare(true);
        _failPrimary();
        (uint256 available, uint256 floor,) = t.previewFeeConversion(token);
        assertEq(available, 100e6);
        assertGt(floor, 98e6);
        vm.expectRevert();
        t.convertSourceFeeChunk(address(t), token, 100e6 + 1);
        _coolConversion();
        uint256 keeperBefore = IERC20(usd).balanceOf(address(this));
        uint256 start = gasleft();
        uint256 received = t.convertSourceFeeChunk{gas: 1_200_000}(address(t), token, 60e6);
        emit log_named_uint("USDt0 backup conversion gas", start - gasleft());
        assertGt(received, 59e6);
        assertLe(received, 61e6);
        assertEq(IERC20(usd).balanceOf(address(this)) - keeperBefore, 500000);
        assertEq(IERC20(token).allowance(address(t), alternate), 0);
        // Losing either independent price source closes conversion even if the swap market is live.
        vm.mockCallRevert(
            0x49b720F1Aab26260BEAec93A7BeB5BF2925b2A8F,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            "unavailable"
        );
        vm.expectRevert();
        t.previewFeeConversion(token);
    }

    function testUnusableSecondaryMarketPreservesRevenueAndBounty() public {
        bool stable = block.chainid == 42161;
        _prepare(stable);
        _failPrimary();
        uint256 revenue = IERC20(token).balanceOf(address(t));
        uint256 amount = stable ? 60e6 : 0.04 ether;
        if (stable) {
            address curve = 0x49b720F1Aab26260BEAec93A7BeB5BF2925b2A8F;
            // Stay inside the peg band while moving away from the previously agreeing Camelot price.
            uint256 divergentPrice = ICurveStableMarket(curve).price_oracle(0) >= 1e18 ? 9951e14 : 10049e14;
            vm.mockCall(curve, abi.encodeCall(ICurveStableMarket.price_oracle, (0)), abi.encode(divergentPrice));
            vm.expectRevert(ArbitrumUsdt0ConversionFeed.Unavailable.selector);
            ArbitrumUsdt0ConversionFeed(fallbackFeed).latestRoundData();
            vm.expectRevert();
            t.convertSourceFeeChunk(address(t), token, amount);
            vm.clearMockedCalls();
            _failPrimary();
            vm.mockCall(curve, abi.encodeCall(ICurveStableMarket.balances, (1)), abi.encode(uint256(4999e6)));
            vm.expectRevert(ArbitrumUsdt0ConversionFeed.Unavailable.selector);
            ArbitrumUsdt0ConversionFeed(fallbackFeed).latestRoundData();
        } else {
            vm.mockCallRevert(fallbackFeed, abi.encodeWithSignature("latestRoundData()"), "backup unavailable");
        }
        vm.expectRevert();
        t.convertSourceFeeChunk(address(t), token, amount);
        assertEq(IERC20(token).balanceOf(address(t)), revenue);
        assertEq(t.lastConversionBountyAt(), 0);
    }
}

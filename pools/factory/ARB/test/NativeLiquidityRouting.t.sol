// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {NativeFactoryFixture, IV3FactoryFixture, StandardVault, StandardRangeManager, StandardPause} from "./NativeFactoryFixture.sol";
import {NativeStableFactoryFixture} from "./NativeStableFactory.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {LiquidityRoutes} from "standard/interfaces/ILiquidityRoutes.sol";
import {PoolExternalAddressReview, TechnicalGovernance} from "./NativeFactoryFixture.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

contract NativeRoutedStandardFactoryForkTest is NativeFactoryFixture {
    function setUp() public virtual { _setUpNative(G.Profile.EXPOSED); }
    function testFactorySignerHandoverPreservesAdmission() public {
        _checkInstalledSignerHandover();
    }
    function _nativeLiquidityRoutes() internal view virtual override returns(bytes memory) {
        LiquidityRoutes memory r;
        r.alternativeFee=3000;r.minVeloraTvlUsd=500000;r.maxExternalSwapUsd=2000000;r.maxExternalTvlBps=5000;
        return abi.encode(r);
    }
    function testFactoryInstallsReceivedRoutesAndSafeCanChangeLiveCapWithoutInvalidatingReceipt() public {
        _deploySuite();
        StandardPause pause=StandardPause(suite.pause);
        LiquidityRoutes memory r=StandardRangeManager(payable(suite.rangeManager)).liquidityRoutes();
        assertEq(r.alternativeFee,3000);assertEq(r.maxExternalSwapUsd,2000000);
        assertEq(pause.maxPoolTvlUsd(),5000000);
        vm.prank(keeper);vm.expectRevert();pause.setMaxPoolTvlUsd(10000000);
        pause.setMaxPoolTvlUsd(10000000);
        assertEq(pause.maxPoolTvlUsd(),10000000);
        assertTrue(factory.verifyInstallation(config.instanceId,suite.vault,factory.installationDigest(config.instanceId)));
        // An alternative Uniswap tier alone does not establish independent
        // depth and cannot bypass the measured primary-market admission cap.
        vm.expectRevert();validator.validateAdditionalCapital(abi.encode(config),5000000e8);
    }
    function testReservedDepositMintsOnceAtTheMarketLimit() public {
        _assertReservedDepositMintsAtMarketLimit();
    }
    function testLiveCapReservesPendingAndSafeRaiseAdmitsNextDeposit() public {
        _deploySuite();StandardVault v=StandardVault(payable(suite.vault));
        // Explicit NAV fixture: tests admission, not a new 5M lifecycle qualification.
        StandardRangeManager manager=StandardRangeManager(payable(suite.rangeManager));manager.refreshPriceCache();
        (,uint128 token1Price,,,,)=manager.priceCache();
        uint256 incoming=100*uint256(token1Price); // 100 USDC at the actual fork oracle, not a presumed $1 peg.
        // This test isolates the mutable per-pool cap. The historical primary
        // market cannot support a 5M deposit on its own; the separate market
        // depth tests exercise that admission rule with real fork liquidity.
        vm.mockCall(address(marketRisk), abi.encodeWithSelector(marketRisk.capacity.selector),
            abi.encode(uint256(20_000_000e8), uint256(20_000_000e8), uint256(5_000_000e8)-incoming));
        vm.mockCall(suite.vault,abi.encodeWithSelector(v.getCurrentPortfolioValue.selector),abi.encode(uint256(5000000e8)-incoming));
        deal(USDC,alice,100e6);deal(USDC,bob,100e6);
        vm.startPrank(alice);IERC20(USDC).approve(suite.vault,100e6);v.deposit(0,100e6);vm.stopPrank();
        assertEq(v.getAvailableDepositCapacityUsd8(),0);
        vm.startPrank(bob);IERC20(USDC).approve(suite.vault,100e6);
        vm.expectRevert(StandardVault.PoolTvlCapacityExceeded.selector);v.deposit(0,100e6);vm.stopPrank();
        assertEq(IERC20(USDC).balanceOf(bob),100e6);
        StandardPause(suite.pause).setMaxPoolTvlUsd(6000000);
        vm.prank(bob);v.deposit(0,100e6);assertEq(v.getPendingDepositsCount(),2);
        (uint256 queued0, uint256 queued1) = v.pendingDepositTotals();
        assertEq(queued0,0);assertEq(queued1,200e6);
        StandardPause(suite.pause).setMaxPoolTvlUsd(5000000);
        assertEq(v.getAvailableDepositCapacityUsd8(),0);
        assertFalse(StandardPause(suite.pause).withdrawalsPaused());
        vm.warp(vm.getBlockTimestamp()+config.refundDelay+1);
        v.refundStaleHeadDeposit();v.refundStaleHeadDeposit();
        assertEq(v.getPendingDepositsCount(),0);
        (queued0, queued1) = v.pendingDepositTotals();
        assertEq(queued0,0);assertEq(queued1,0);
        assertEq(IERC20(USDC).balanceOf(alice),100e6);assertEq(IERC20(USDC).balanceOf(bob),100e6);
    }
    function testRoutingAndCapAreBoundToInstanceWithoutASeparateModelPerPair() public {
        bytes32 economics=validator.economicHash(config);
        bytes32 configuration = keccak256(abi.encode(config));
        config.maxPoolTvlUsd=6000000;
        assertNotEq(validator.economicHash(config),economics);
        assertNotEq(keccak256(abi.encode(config)), configuration);
        vm.expectRevert();factory.start(config.instanceId,abi.encode(config),creationCodes[0],componentProofs[0]);
        config.maxPoolTvlUsd=5000000;
        assertEq(keccak256(abi.encode(config)), configuration);
        LiquidityRoutes memory r=abi.decode(config.liquidityRoutes,(LiquidityRoutes));r.maxExternalSwapUsd=1000000;
        config.liquidityRoutes=abi.encode(r);assertEq(validator.economicHash(config),economics);
        assertNotEq(keccak256(abi.encode(config)), configuration);
        vm.expectRevert();factory.start(config.instanceId,abi.encode(config),creationCodes[0],componentProofs[0]);
    }
    function testInvalidCapRoutingLengthAndMissingIndependentTierAreRejected() public {
        bytes memory original=config.liquidityRoutes;
        config.maxPoolTvlUsd=49999;vm.expectRevert();validator.validateConfiguration(abi.encode(config),nativeProfile);
        config.maxPoolTvlUsd=5000000;config.liquidityRoutes=hex"1234";
        vm.expectRevert();validator.validateConfiguration(abi.encode(config),nativeProfile);
        LiquidityRoutes memory r=abi.decode(original,(LiquidityRoutes));r.alternativeFee=config.fee;config.liquidityRoutes=abi.encode(r);
        vm.expectRevert();validator.validateConfiguration(abi.encode(config),nativeProfile);
        config.liquidityRoutes=original;
        vm.mockCall(UNI_FACTORY,abi.encodeWithSignature("getPool(address,address,uint24)",config.token0,config.token1,uint24(3000)),abi.encode(address(0)));
        vm.expectRevert();validator.validateConfiguration(abi.encode(config),nativeProfile);
        vm.clearMockedCalls();
        config.liquidityRoutes="";vm.expectRevert();validator.validateAdditionalCapital(abi.encode(config),1000000000000e8);
    }
}
contract NativeRoutedDNFactoryForkTest is NativeRoutedStandardFactoryForkTest {
    function setUp() public override { _setUpNative(G.Profile.DN); }
}
abstract contract RoutedStableFixture is NativeStableFactoryFixture {
    function _nativeLiquidityRoutes() internal pure override returns(bytes memory) {
        LiquidityRoutes memory r;
        // Historical test identity only; production identities are imported from the reviewed pair's .env.
        r.curve=0x49b720F1Aab26260BEAec93A7BeB5BF2925b2A8F;
        r.minVeloraTvlUsd=500000;r.maxExternalSwapUsd=2000000;r.maxExternalTvlBps=5000;
        return abi.encode(r);
    }
}
contract NativeRoutedStableFactoryForkTest is RoutedStableFixture {
    function setUp() public { _setUpNative(G.Profile.STABLE); }
    function testFactorySignerHandoverPreservesAdmission() public {
        _checkInstalledSignerHandover();
    }
    function testReservedDepositMintsOnceAtTheMarketLimit() public {
        _assertReservedDepositMintsAtMarketLimit();
    }
    function testStableFactoryInstallsPairSpecificRoutesAndMutableAdmissionCap() public {
        _deploySuite();
        LiquidityRoutes memory r=StandardRangeManager(payable(suite.rangeManager)).liquidityRoutes();
        assertEq(r.curve,0x49b720F1Aab26260BEAec93A7BeB5BF2925b2A8F);assertEq(r.alternativeFee,0);
        StandardPause(suite.pause).setMaxPoolTvlUsd(7500000);
        assertEq(StandardPause(suite.pause).maxPoolTvlUsd(),7500000);
        assertTrue(factory.verifyInstallation(config.instanceId,suite.vault,factory.installationDigest(config.instanceId)));
        vm.expectRevert();
        validator.validateAdditionalCapital(abi.encode(config),5000000e8);
        validator.setExternalRouteEnvelope(config.token0,config.token1,config.fee,config.liquidityRoutes,
            5000000,2000000,5000,keccak256("stable route qualification"));
        validator.validateAdditionalCapital(abi.encode(config),5000000e8);

        // The two canonical USDC/USDt0 pools actually exist at this archive block.
        // Approving one fee tier reserves no external depth for the other.
        address otherMarket = IV3FactoryFixture(UNI_FACTORY).getPool(config.token0, config.token1, 500);
        assertGt(otherMarket.code.length, 0);
        assertNotEq(otherMarket, config.dexPool);
        bytes32 otherKey = validator.routeCapacityKey(config.token0, config.token1, 500, config.liquidityRoutes);
        (uint64 otherLimit,,) = validator.externalRouteEnvelopes(otherKey);
        assertEq(otherLimit, 0);
        validator.setExternalRouteEnvelope(config.token0, config.token1, 500, config.liquidityRoutes,
            250000, 100000, 1000, keccak256("separate allocation for the second market"));
        validator.setExternalRouteEnvelope(config.token0, config.token1, config.fee, config.liquidityRoutes,
            0, 0, 0, keccak256("first allocation suspended"));
        (otherLimit,,) = validator.externalRouteEnvelopes(otherKey);
        assertEq(otherLimit, 250000);
        vm.expectRevert();
        validator.validateAdditionalCapital(abi.encode(config),5000000e8);
    }
}

/// The vote registers the actual archived market's dependencies. Compare all three route limits
/// before and after execution, both for a new route and for an already qualified route.
contract AddressVoteRouteCapacityArbitrumForkTest is RoutedStableFixture {
    function setUp() public {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "Arbitrum fork RPC required");
            vm.skip(true);
        }
        vm.createSelectFork(rpc, _nativeForkBlock());
        assertEq(block.chainid, 42161);
        _prepareOnSelectedNativeFork(G.Profile.STABLE);
        _publishModelForPool(G.Profile.STABLE);
        _prepareBallotMarket();
    }

    function testAddressVoteLeavesUnqualifiedRouteAtZero() public {
        _voteAndCheckCapacity(0, 0, 0);
    }

    function testAddressVotePreservesExistingSafeRouteLimits() public {
        validator.setExternalRouteEnvelope(config.token0, config.token1, config.fee, config.liquidityRoutes,
            250000, 100000, 1000, keccak256("fork qualification"));
        _voteAndCheckCapacity(250000, 100000, 1000);
    }

    function _voteAndCheckCapacity(uint64 capital, uint32 swap, uint16 share) private {
        bytes32 key = validator.routeCapacityKey(config.token0, config.token1, config.fee, config.liquidityRoutes);
        bytes32 hash = catalogue.publishConfiguration(abi.encode(config));
        PoolExternalAddressReview review = catalogue.externalAddressReview();
        bytes32 digest = review.dossierDependencyDigest(config.modelId, hash);
        assertEq(catalogue.dependencyVotingEpoch(), 0);
        catalogue.setDependencyVoting(true);
        uint256 id = _proposal(G.Action.ApproveDossierDependencies,
            abi.encode(config.modelId, hash, catalogue.dependencyVotingEpoch(), digest));
        assertFalse(gov.proposal(id).founderFactory);
        vm.warp(gov.proposal(id).end);
        vm.roll(vm.getBlockNumber() + 1);
        _stampBallotPrices();
        gov.finalize(id);
        vm.warp(gov.proposal(id).eta);
        vm.roll(vm.getBlockNumber() + 1);
        _stampBallotPrices();
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
        review.assertApproved(config.instanceId, config.modelId, hash);
        assertEq(catalogue.instanceCount(), 0);
        catalogue.setDependencyVoting(false);
        assertEq(catalogue.dependencyVotingEpoch(), 2);
        review.assertApproved(config.instanceId, config.modelId, hash);
        (uint64 observedCapital, uint32 observedSwap, uint16 observedShare) = validator.externalRouteEnvelopes(key);
        assertEq(observedCapital, capital);
        assertEq(observedSwap, swap);
        assertEq(observedShare, share);
    }
}

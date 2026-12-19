// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard}from "governance-shared/GovernanceTreasuryInstallationGuard.sol";
import "forge-std/Test.sol";
import "../contracts/src/Treasury.sol";
import "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {GovernanceAdmissionRegistry} from "governance-shared/GovernanceAdmissionRegistry.sol";

contract PolicyToken is ERC20 {
    address public blocked;
    constructor() ERC20("Commission", "FEE") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function blockRecipient(address to) external {
        blocked = to;
    }

    function _beforeTokenTransfer(address from, address to, uint256 amount) internal override {
        require(to != blocked || blocked == address(0));
        super._beforeTokenTransfer(from, to, amount);
    }
}

contract PolicyActor {
    uint8 public lifecycle;
    function setLifecycle(uint8 value) external { lifecycle = value; }
    address public swapRouter;
    function setRouter(address router)external{swapRouter=router;}
    bool public installationSealed = true;

    function setSealed(bool value) external {
        installationSealed = value;
    }
}

contract ManualPolicySource {
    address public owner;
    address public treasuryAddress;
    address public token0;
    address public token1;
    address public rangeManager;
    uint256 public commissionRate = 1000;
    constructor(address c, address t, address a, address b) { owner=c; treasuryAddress=t; token0=a; token1=b; }
    function bind(address m) external { require(rangeManager==address(0)); rangeManager=m; }
}
contract ManualPolicyActor {
    address public immutable vault;
    constructor(address source) { vault=source; }
}

contract PolicyFeed {
    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }
}

contract PolicyCatalogue {
    GovernanceAdmissionRegistry public immutable admissionRegistry=new GovernanceAdmissionRegistry(address(this),address(this),address(this),new GovernanceTreasuryInstallationGuard());
    bool public allowed;
    address public factory;
    address public vault;

    function configure(address f, address v, bool yes) external {
        factory = f;
        vault = v;
        allowed = yes;
    }

    function isPreparingTreasurySource(bytes32, address f, address v) external view returns (bool) {
        return allowed && f == factory && v == vault;
    }
}

contract PolicyFactory {
    address private immutable installer = msg.sender;
    function installers(bytes32) external view returns (address) { return installer; }
    address public catalogue;
    address public governance;
    address[6] private actors;
    address[2] public tokens;
    address[2] public feeds;
    bytes[2] private paths;
    uint256[2] public maxInputs;
    uint16[2] public slips;
    uint256 private minimumUsdc = 1e6;
    uint64 private cooldown = 1 hours;

    constructor(
        address cat,
        address gov,
        address[6] memory entries,
        address[2] memory assets,
        address[2] memory usdFeeds,
        bytes memory path
    ) {
        catalogue = cat;
        governance = gov;
        actors = entries;
        tokens = assets;
        feeds = usdFeeds;
        paths[0] = path;
        maxInputs[0] = 100e6;
        slips[0] = 100;
    }

    function changeFeed(uint8 index, address feed) external {
        feeds[index] = feed;
    }

    function changeInput(uint256 input) external {
        maxInputs[0] = input;
    }

    function inheritSealedConversion() external { delete paths[0]; delete slips[0]; }

    function changeMinimumAndCooldown(uint256 minimum, uint64 interval) external {
        minimumUsdc = minimum;
        cooldown = interval;
    }

    function sourceInstallationAssets(bytes32)external view returns(address,address,address){return(actors[1],tokens[0],tokens[1]);}
    function sourceActors(bytes32) external view returns (address, address, address, address, address) {
        return (actors[0], actors[1], actors[2], actors[3], actors[4]);
    }

    function sourceRebate(bytes32) external view returns (address) {
        return actors[5];
    }

    function sourceAsset(bytes32, uint8 index) external view returns (address, address, uint32, bytes memory) {
        return (tokens[index], feeds[index], 3600, paths[index]);
    }

    function sourceAssetLimits(bytes32, uint8 index) external view returns (uint256, uint256, uint64, uint16) {
        return
            index == 0 ? (maxInputs[0], minimumUsdc, cooldown, slips[0]) : (uint256(0), uint256(0), uint64(0), uint16(0));
    }
}

contract PolicyRouteRouter {
    PolicyToken private stable;
    bool public partialFill;
    uint256 public output = 100e6;

    constructor(PolicyToken usd) {
        stable = usd;
    }

    function setPartial(bool yes) external {
        partialFill = yes;
    }

    function setOutput(uint256 amount) external {
        output = amount;
    }

    function exactInput(IFeeSwapRouter.ExactInputParams calldata p) external payable returns (uint256) {
        bytes memory path = p.path;
        address token;
        assembly ("memory-safe") { token := shr(96, mload(add(path, 32))) }
        IERC20(token).transferFrom(msg.sender, address(this), partialFill ? p.amountIn / 2 : p.amountIn);
        stable.mint(p.recipient, output);
        return output;
    }
}

contract TreasuryPolicyTest is Test {
    Treasury private treasury;
    PolicyToken private usd;
    PolicyActor private gov;
    PolicyCatalogue private catalogue;
    PolicyActor private sourceA;
    PolicyActor private managerA;
    PolicyActor private engineA;
    PolicyActor private hedgeA;
    PolicyActor private sourceB;
    PolicyActor private managerB;
    PolicyFeed private feed;
    PolicyRouteRouter private router;
    address private safe = address(0x5afe);
    address private company = address(0xc0);
    address private keeper = address(0x111);
    address private other = address(0x222);

    function setUp() public {
        vm.chainId(42161);
        vm.warp(100 days);
        usd = new PolicyToken();
        gov = new PolicyActor();
        catalogue = new PolicyCatalogue();
        feed = new PolicyFeed();
        router = new PolicyRouteRouter(usd);
        treasury = new Treasury(address(usd), address(router), 10e6, false, 0);
        treasury.setRescueSafe(safe);
        treasury.setCompany(safe);
        treasury.setSwapFeed(address(usd), address(feed), 100, 3600);
        treasury.sealAsset(address(usd));
        sourceA = new PolicyActor();
        managerA = new PolicyActor();
        engineA = new PolicyActor();
        hedgeA = new PolicyActor();
        sourceB = new PolicyActor();
        managerB = new PolicyActor();
        address[] memory a = new address[](4);
        a[0] = address(sourceA);
        a[1] = address(managerA);
        a[2] = address(engineA);
        a[3] = address(hedgeA);
        treasury.installRevenueSource(address(sourceA), a);
        treasury.authorizeVault(address(sourceA), true);
        treasury.authorizeRangeManager(address(managerA), true);
        treasury.authorizeStrategyEngine(address(engineA), true);
        treasury.authorizeHedgeManager(address(hedgeA), true);
        treasury.sealRevenueSource(address(sourceA));
        a = new address[](2);
        a[0] = address(sourceB);
        a[1] = address(managerB);
        treasury.installRevenueSource(address(sourceB), a);
        treasury.authorizeVault(address(sourceB), true);
        treasury.authorizeRangeManager(address(managerB), true);
        treasury.sealRevenueSource(address(sourceB));
        treasury.setDepositBountyLimits(60, 120, 5e6);

        treasury.installGovernancePolicy(address(gov), address(catalogue), address(new PolicyActor()));
        treasury.sealConfiguration();
    }

    function _revenue(uint256 amount) private {
        if (amount == 0) return;
        usd.mint(address(managerA), amount);
        vm.startPrank(address(managerA));
        usd.approve(address(treasury), amount);
        treasury.recordRevenue(address(usd), amount);
        vm.stopPrank();
    }

    function _reward(uint8 category, bytes32 key, address to) private returns (uint256) {
        vm.prank(address(gov));
        return treasury.payGovernanceBounty(category, key, to);
    }

    function _reserve() private view returns (uint256 reserve) {
        (, reserve,,,,,,) = treasury.governanceBountyState(keeper);
    }

    function testNewRevenueAllocatesOnlyHalfPercentAndRetainsExistingFivePercent() public {
        _revenue(100e6);
        assertEq(_reserve(), 0.5e6);
        assertEq(treasury.bountyReserveUsdc(), 5.5e6);
        assertEq(treasury.sourceBountyReserve(address(sourceA)), 4e6);
        assertEq(treasury.sourceBountyReserve(address(treasury)), 1e6);
        assertEq(treasury.distributableUsdc(), 94.5e6);
        vm.expectRevert();
        vm.prank(company);
        treasury.adminWithdraw(94.5e6, company);
        vm.prank(safe);
        treasury.adminWithdraw(94.5e6, company);
        assertEq(usd.balanceOf(company), 94.5e6);
        vm.prank(safe);
        vm.expectRevert();
        treasury.adminWithdraw(1, company);
    }

    function testUnaccountedBridgeReceiptProtectedBeforeSyncOrAdminWithdraw() public {
        usd.mint(address(treasury), 100e6);
        assertEq(treasury.bountyReserveUsdc(), 5.5e6);
        assertEq(treasury.distributableUsdc(), 94.5e6);
        vm.prank(safe);
        treasury.adminWithdraw(94.5e6, company);
        assertEq(_reserve(), 0.5e6);
        assertEq(treasury.bountyReserveUsdc(), 5.5e6);
        treasury.syncRevenue(address(usd));
        assertEq(_reserve(), 0.5e6);
    }

    function testGovernanceReserveCappedAtTwentyAndOnlyNewReceiptsRefill() public {
        _revenue(10000e6);
        assertEq(_reserve(), 20e6);
        assertEq(_reward(1, bytes32(uint256(1)), keeper), 0.05e6);
        assertEq(_reserve(), 19.95e6);
        treasury.syncRevenue(address(usd));
        assertEq(_reserve(), 19.95e6);
        _revenue(10e6);
        assertEq(_reserve(), 20e6);
    }

    function testVoluntaryFundingCannotDoubleAllocateGovernance() public {
        usd.mint(address(this), 100e6);
        usd.approve(address(treasury), 100e6);
        treasury.fundBounties(address(sourceA), 100e6);
        assertEq(_reserve(), 0);
        assertEq(treasury.bountyReserveUsdc(), 100e6);
    }

    function testNoBudgetKeyConsumedWithoutDebtOrRetry() public {
        bytes32 key = keccak256("no budget");
        assertEq(_reward(1, key, keeper), 0);
        assertTrue(treasury.governanceBountyKeyConsumed(key));
        _revenue(100e6);
        assertEq(_reward(1, key, keeper), 0);
        assertEq(_reward(1, keccak256("fresh"), keeper), 0.05e6);
    }

    function testCallerCannotNameAmountAndOnlyGovernanceMayRequest() public {
        _revenue(100e6);
        vm.expectRevert();
        treasury.payGovernanceBounty(1, keccak256("x"), keeper);
        assertEq(_reward(2, keccak256("x"), keeper), 0);
        assertEq(_reward(1, bytes32(0), keeper), 0);
        assertEq(_reward(1, keccak256("x"), address(0)), 0);
    }

    function testGlobalKeyDeduplicatedAcrossCategoriesAndAddresses() public {
        _revenue(100e6);
        bytes32 key = keccak256("unique");
        assertEq(_reward(1, key, keeper), 0.05e6);
        vm.warp(block.timestamp + 1 hours);
        assertEq(_reward(0, key, other), 0);
        assertEq(usd.balanceOf(other), 0);
    }

    function testBudgetAndCountersSurviveTokenFailureWithoutFutureClaim() public {
        _revenue(100e6);
        usd.blockRecipient(keeper);
        bytes32 key = keccak256("blocked");
        assertEq(_reward(1, key, keeper), 0);
        assertEq(_reserve(), 0.5e6);
        usd.blockRecipient(address(0));
        assertEq(_reward(1, key, keeper), 0);
        assertEq(_reward(1, keccak256("next"), keeper), 0.05e6);
    }

    function testOneControlPerGlobalQuarterHourNotOnePerKeeperOrBatch() public {
        _revenue(1000e6);
        assertEq(_reward(0, keccak256("one"), keeper), 0.04e6);
        assertEq(usd.balanceOf(keeper), 0.04e6);
        vm.warp(block.timestamp + 31);
        assertEq(_reward(0, keccak256("two"), other), 0);
        vm.warp((block.timestamp / 15 minutes + 1) * 15 minutes);
        assertEq(_reward(0, keccak256("three"), other), 0.04e6);
        assertEq(usd.balanceOf(other), 0.04e6);
    }

    function testGlobalThirtySecondsSpacingAndAddressTokenBucket() public {
        _revenue(1000e6);
        assertEq(_reward(1, keccak256("a"), keeper), 0.05e6);
        assertEq(_reward(1, keccak256("b"), other), 0);
        vm.warp(block.timestamp + 30);
        assertEq(_reward(1, keccak256("c"), keeper), 0);
        assertEq(_reward(1, keccak256("d"), other), 0.05e6);
        vm.warp(block.timestamp + 30);
        assertEq(_reward(1, keccak256("e"), address(0x333)), 0);
    }

    function testMinuteKeeperCannotSiphonGlobalDailyBudgetInMinutes() public {
        _revenue(10000e6);
        uint256 start = vm.getBlockTimestamp();
        uint256 paid;
        for (uint256 i; i < 60; ++i) {
            paid += _reward(1, bytes32(i + 1), keeper);
            vm.warp(start + 60 * (i + 1));
        }
        assertLe(paid, 0.1e6);
        assertLe(usd.balanceOf(keeper), 0.1e6);
    }

    function testGlobalAndCategoryUtcCapsWithRollingMidnightGuard() public {
        _revenue(10000e6);
        vm.warp(101 days - 1 hours);
        uint256 start = vm.getBlockTimestamp();
        uint256 paid;
        for (uint256 i; i < 48; ++i) {
            paid += _reward(1, bytes32(i + 1), address(uint160(0x1000 + i)));
            vm.warp(start + (i + 1) * 30 minutes);
        }
        assertLe(paid, 2e6);
        (,, uint256 spent,,,,,) = treasury.governanceBountyState(keeper);
        assertLe(spent, 2e6);
    }

    function testSafeOnlyAmountsAndCapsWithinImmutableBounds() public {
        (uint256 amount, uint256 cap) = treasury.sourceBounty(address(sourceA), 0);
        assertEq(amount, 2e6);
        assertEq(cap, 6e6);
        vm.expectRevert();
        treasury.setSourceBounty(address(sourceA), 0, 3e6, 18e6);
        vm.prank(address(gov));
        vm.expectRevert();
        treasury.setSourceBounty(address(sourceA), 0, 3e6, 18e6);
        vm.startPrank(safe);
        treasury.setSourceBounty(address(sourceA), 0, 3e6, 18e6);
        (amount, cap) = treasury.sourceBounty(address(sourceA), 0);
        assertEq(amount, 3e6);
        assertEq(cap, 18e6);
        (amount, cap) = treasury.sourceBounty(address(sourceB), 0);
        assertEq(amount, 2e6);
        assertEq(cap, 6e6);
        treasury.setSourceBounty(address(sourceA), 0, 0.5e6, 5e6);
        (amount, cap) = treasury.sourceBounty(address(sourceA), 0);
        assertEq(amount, 0.5e6);
        assertEq(cap, 5e6);
        treasury.setSourceBounty(address(sourceA), 0, 2e6, 50e6);
        (, cap) = treasury.sourceBounty(address(sourceA), 0);
        assertEq(cap, 50e6);
        vm.expectRevert();
        treasury.setSourceBounty(address(sourceA), 0, 0, 5e6);
        vm.expectRevert();
        treasury.setSourceBounty(address(sourceA), 0, 6e6, 50e6);
        vm.expectRevert();
        treasury.setSourceBounty(address(sourceA), 0, 3e6, 51e6);
        vm.expectRevert();
        treasury.setSourceBounty(address(sourceA), 0, 5e6, 4e6);
        vm.expectRevert();
        treasury.setSourceBounty(address(sourceA), 4, 0.5e6, 2e6);
        treasury.setSourceBounty(address(sourceA), 0, 2e6, 6e6);
        (amount, cap) = treasury.sourceBounty(address(sourceA), 0);
        assertEq(amount, 2e6);
        assertEq(cap, 6e6);
        vm.stopPrank();
    }

    function testDefaultRebalanceCapIsIndependentPerPoolAndResetsAtUtcMidnight() public {
        usd.mint(address(this), 40e6);
        usd.approve(address(treasury), 40e6);
        treasury.fundBounties(address(sourceA), 20e6);
        treasury.fundBounties(address(sourceB), 20e6);
        for (uint256 i; i < 3; ++i) {
            vm.prank(address(managerA));
            treasury.payKeeperBounty(i % 2 == 0 ? keeper : other);
        }
        assertEq(treasury.keeperBountyDailySpent(address(managerA)), 6e6);
        assertEq(usd.balanceOf(keeper), 4e6);
        assertEq(usd.balanceOf(other), 2e6);
        vm.expectRevert(abi.encodeWithSignature("AutonomousCheck(bytes4)", bytes4(0xa92dbde6)));
        vm.prank(address(managerA));
        treasury.payKeeperBounty(other);
        vm.prank(address(managerB));
        treasury.payKeeperBounty(other);
        assertEq(treasury.keeperBountyDailySpent(address(managerB)), 2e6);
        assertEq(treasury.keeperBountyDailySpent(address(managerA)), 6e6);
        vm.warp((vm.getBlockTimestamp() / 1 days + 1) * 1 days);
        vm.prank(address(managerA));
        treasury.payKeeperBounty(keeper);
        assertEq(treasury.keeperBountyDailySpent(address(managerA)), 2e6);
        assertEq(usd.balanceOf(keeper), 6e6);
    }

    function testSourceBoundsAndDefaultAmounts() public view {
        for (uint8 i; i < 5; ++i) {
            (uint256 amin, uint256 amax, uint256 cmin, uint256 cmax, uint256 initial, uint256 initialCap) =
                treasury.bountyBounds(i);
            assertGt(amin, 0);
            assertLe(amin, initial);
            assertLe(initial, amax);
            assertLe(cmin, initialCap);
            assertLe(initialCap, cmax);
        }
    }

    function testChangesNeverAffectOtherSourceOrResetSpent() public {
        _revenue(1000e6);
        vm.prank(address(managerA));
        treasury.payKeeperBounty(keeper);
        assertEq(treasury.keeperBountyDailySpent(address(managerA)), 2e6);
        vm.prank(safe);
        treasury.setSourceBounty(address(sourceA), 0, 0.5e6, 5e6);
        vm.prank(address(managerA));
        treasury.payKeeperBounty(keeper);
        assertEq(treasury.keeperBountyDailySpent(address(managerA)), 2.5e6);
        (uint256 b,) = treasury.sourceBounty(address(sourceB), 0);
        assertEq(b, 2e6);
        vm.prank(safe);
        treasury.setSourceBounty(address(sourceA), 0, 5e6, 5e6);
        vm.prank(address(managerA));
        vm.expectRevert();
        treasury.payKeeperBounty(keeper);
    }

    function testSourceMustBeSealedAndCannotUseOthersReserve() public {
        _revenue(1000e6);
        sourceA.setSealed(false);
        vm.prank(address(managerA));
        vm.expectRevert();
        treasury.payKeeperBounty(keeper);
        sourceA.setSealed(true);
        vm.prank(address(managerB));
        vm.expectRevert();
        treasury.payKeeperBounty(keeper);
    }

    function testTerminalRetirementStopsCheckpointRewardsAcrossDays() public {
        _revenue(1000e6);
        sourceA.setLifecycle(1);
        vm.prank(address(engineA));
        treasury.payStrategyCheckpointBounty(keeper, 1);
        uint256 balance = usd.balanceOf(keeper);
        uint256 reserve = treasury.sourceBountyReserve(address(sourceA));
        assertGt(balance, 0);
        sourceA.setLifecycle(2);
        for (uint64 epoch = 2; epoch <= 3; ++epoch) {
            vm.prank(address(engineA));
            treasury.payStrategyCheckpointBounty(keeper, epoch);
            assertEq(usd.balanceOf(keeper), balance);
            assertEq(treasury.sourceBountyReserve(address(sourceA)), reserve);
            assertEq(treasury.lastPaidStrategyCheckpointEpoch(address(engineA)), 1);
            skip(1 days);
        }
    }

    function testCheckpointEpochAndSharedHedgeBudgetSurviveSafeChange() public {
        _revenue(1000e6);
        vm.prank(address(engineA));
        treasury.payStrategyCheckpointBounty(keeper, 1);
        vm.prank(safe);
        treasury.setSourceBounty(address(sourceA), 1, 0.25e6, 1e6);
        vm.prank(address(engineA));
        vm.expectRevert();
        treasury.payStrategyCheckpointBounty(keeper, 1);
        assertEq(treasury.lastPaidStrategyCheckpointEpoch(address(engineA)), 1);
        for (uint8 i; i < 12; ++i) {
            vm.prank(address(hedgeA));
            treasury.payHedgeBounty(keeper);
        }
        vm.prank(address(hedgeA));
        vm.expectRevert();
        treasury.payHedgeBounty(keeper);
        assertEq(treasury.hedgeBountyDailySpent(address(hedgeA)), 3e6);
    }

    function testGovernanceSafeBoundsAndInconsistentBurstRejected() public {
        vm.expectRevert();
        treasury.setGovernanceBounties(0.04e6, 0.05e6, 2e6, 0.5e6);
        vm.startPrank(safe);
        vm.expectRevert();
        treasury.setGovernanceBounties(0.1e6, 0.2e6, 1e6, 0.1e6);
        vm.expectRevert();
        treasury.setGovernanceBounties(0.04e6, 0.05e6, 2e6, 0.6e6);
        treasury.setGovernanceBounties(0.1e6, 0.2e6, 10e6, 2.5e6);
        vm.stopPrank();
    }

    function testGlobalRaiseDoesNotMintBurstCredit() public {
        _revenue(10000e6);
        assertEq(_reward(1, keccak256("old"), keeper), 0.05e6);
        vm.prank(safe);
        treasury.setGovernanceBounties(0.1e6, 0.2e6, 10e6, 2.5e6);
        vm.warp(block.timestamp + 30);
        assertEq(_reward(1, keccak256("raised"), other), 0);
    }

    function testKeeperRaiseDoesNotMintBurstCreditAndClampsSurviveLoop() public {
        _revenue(10000e6);
        assertEq(_reward(1, keccak256("old"), keeper), 0.05e6);
        vm.startPrank(safe);
        treasury.setGovernanceBounties(0.01e6, 0.02e6, 1e6, 0.25e6);
        treasury.setGovernanceBounties(0.1e6, 0.2e6, 10e6, 2.5e6);
        vm.stopPrank();
        vm.warp(block.timestamp + 30);
        assertEq(_reward(1, keccak256("raised"), keeper), 0);
    }

    function testRaisingThenLoweringDoesNotResetDailyKeysOrReserves() public {
        _revenue(10000e6);
        bytes32 key = keccak256("old");
        assertEq(_reward(1, key, keeper), 0.05e6);
        uint256 reserve = _reserve();
        vm.startPrank(safe);
        treasury.setGovernanceBounties(0.01e6, 0.02e6, 1e6, 0.25e6);
        treasury.setGovernanceBounties(0.04e6, 0.05e6, 2e6, 0.5e6);
        vm.stopPrank();
        vm.warp(block.timestamp + 1 hours);
        assertEq(_reward(1, key, keeper), 0);
        assertEq(_reserve(), reserve);
    }

    function testModernSourceInstallationCannotBypassCatalogueAfterSeal() public {
        PolicyActor fresh = new PolicyActor();
        vm.prank(company);
        vm.expectRevert();
        treasury.installRevenueSource(address(fresh), new address[](0));
    }

    function testPublicBootstrapFinishesWithOnlyTheCompanySafeAsOwner()public{
        Treasury fresh=new Treasury(address(usd),address(router),10e6,true,2e6);
        fresh.setCompany(safe);fresh.setRescueSafe(safe);
        fresh.installGovernancePolicy(address(gov),address(catalogue),address(gov));
        address[] memory actors=new address[](2);actors[0]=address(sourceA);actors[1]=address(managerA);
        fresh.installRevenueSource(address(sourceA),actors);fresh.sealRevenueSource(address(sourceA));
        vm.prank(keeper);vm.expectRevert();fresh.finalizePublicBootstrap(safe);
        fresh.finalizePublicBootstrap(safe);
        assertEq(fresh.owner(),safe);assertEq(fresh.company(),safe);assertEq(fresh.rescueSafe(),safe);
        assertTrue(fresh.configurationSealed());assertEq(fresh.installer(),address(0));
        vm.expectRevert();fresh.setSourceBounty(address(sourceA),0,3e6,10e6);
        vm.prank(safe);fresh.setSourceBounty(address(sourceA),0,3e6,10e6);
        vm.prank(safe);vm.expectRevert();fresh.setCompany(other);
        vm.prank(safe);vm.expectRevert();fresh.finalizePublicBootstrap(safe);
    }
    function testNewVenueInstallsItsRouterAndASecondSourceCannotRewriteIt()public{
        PolicyToken asset=new PolicyToken();PolicyRouteRouter secondRouter=new PolicyRouteRouter(usd);
        bytes memory path=abi.encodePacked(address(asset),uint24(500),address(0x333),uint24(100),address(usd));
        (PolicyFactory f,address vault)=_factory(path,address(asset));
        (,address manager,,,)=f.sourceActors(bytes32(0));PolicyActor(manager).setRouter(address(secondRouter));
        treasury.installApprovedSource(bytes32(0),address(f));assertEq(treasury.conversionRouters(address(asset)),address(secondRouter));
        asset.mint(vault,100e6);vm.startPrank(vault);asset.approve(address(treasury),100e6);treasury.recordRevenue(address(asset),100e6);vm.stopPrank();
        assertEq(treasury.convertSourceFeesToUSDC(vault,address(asset)),100e6);
        assertEq(asset.allowance(address(treasury),address(secondRouter)),0);
        assertEq(asset.allowance(address(treasury),address(router)),0);
        (PolicyFactory f2,)=_factory(path,address(asset));treasury.installApprovedSource(bytes32(0),address(f2));
        assertEq(treasury.conversionRouters(address(asset)),address(secondRouter));
    }

    function testManualSourceCannotSealWhileTreasuryWithdrawalSignerDiffersFromLocalSafe() public {
        treasury = new Treasury(address(usd), address(router), 10e6, false, 0);
        treasury.setRescueSafe(safe);
        treasury.setCompany(company);
        treasury.setSwapFeed(address(usd), address(feed), 100, 3600);
        treasury.sealAsset(address(usd));
        treasury.installGovernancePolicy(address(gov), address(catalogue), address(new PolicyActor()));
        treasury.sealConfiguration();
        address token = address(new PolicyToken());
        address[6] memory actors = _manualActors(address(usd), token);
        TreasuryPolicyLib.CompanyAsset[2] memory assets;
        assets[0] = TreasuryPolicyLib.CompanyAsset(address(usd),address(feed),3600,hex"",0,0,0,0);
        assets[1] = TreasuryPolicyLib.CompanyAsset(token,address(feed),3600,
            abi.encodePacked(token,uint24(500),address(usd)),100e6,1e6,3600,100);
        vm.expectRevert(bytes4(keccak256("InvalidPublication()")));
        vm.prank(safe);
        treasury.installCompanySource(actors, assets);
        assertFalse(treasury.revenueSourceSealed(actors[0]));
        assertEq(treasury.sourceOf(actors[1]),address(0));
    }

    function testCompanyCanAppendCompleteSourceWithoutGeneralTreasurySetter() public {
        _checkCompanyInstallation(false);
    }

    function testCompanyInstallationValidatesNewConversionWithSettlementAssetFirst() public {
        _checkCompanyInstallation(true);
    }

    function _manualActors(address first, address second) private returns (address[6] memory actors) {
        ManualPolicySource source = new ManualPolicySource(safe, address(treasury), first, second);
        actors[0] = address(source);
        for (uint256 i = 1; i < actors.length; ++i) {
            if (i != 4) actors[i] = address(new ManualPolicyActor(address(source)));
        }
        source.bind(actors[1]);
    }

    function _checkCompanyInstallation(bool settlementFirst) private {
        PolicyToken token = new PolicyToken();
        address[6] memory actors = _manualActors(
            settlementFirst ? address(usd) : address(token), settlementFirst ? address(token) : address(usd)
        );
        uint256 conversionIndex = settlementFirst ? 1 : 0;
        TreasuryPolicyLib.CompanyAsset[2] memory assets;
        assets[conversionIndex]=TreasuryPolicyLib.CompanyAsset(address(token),address(feed),3600,
            abi.encodePacked(address(token),uint24(500),address(usd)),1_010_101,1e6,3600,100);
        assets[1-conversionIndex]=TreasuryPolicyLib.CompanyAsset(address(usd),address(feed),3600,hex"",0,0,0,0);
        uint256 reserve=treasury.bountyReserveUsdc();
        vm.prank(keeper); vm.expectRevert(); treasury.installCompanySource(actors,assets);
        vm.prank(company); vm.expectRevert(); treasury.installCompanySource(actors,assets);
        vm.expectRevert(abi.encodeWithSelector(Treasury.UnreachableConversionMinimum.selector, address(token)));
        vm.prank(safe); treasury.installCompanySource(actors,assets);
        assertFalse(treasury.assetSealed(address(token)));
        assertFalse(treasury.revenueSourceSealed(actors[0]));
        assets[conversionIndex].maxInput = 1_010_102;
        vm.prank(safe); treasury.installCompanySource(actors,assets);
        assertEq(treasury.sourceOf(actors[1]), actors[0]);
        assertTrue(treasury.revenueSourceSealed(actors[0]));
        assertTrue(treasury.assetSealed(address(token)));
        _assertConversionLimits(actors[0], token, 1_010_102, 1e6, 1 hours);
        _assertConversionLimits(address(treasury), token, 1_010_102, 1e6, 1 hours);
        assertEq(treasury.installer(),address(0));
        assertEq(treasury.bountyReserveUsdc(),reserve);
        vm.prank(safe); vm.expectRevert(); treasury.installCompanySource(actors,assets);
        vm.prank(company); vm.expectRevert(); treasury.authorizeVault(address(sourceA),false);
    }

    function testCompanyFreshSourceAuthorityCannotRewriteSealedAssetLimits() public {
        assertEq(treasury.installer(), address(0));
        uint16 oldSlippage = treasury.swapFeedSlippageBps(address(usd));
        uint32 oldAge = treasury.swapFeedMaxAges(address(usd));
        vm.prank(safe);
        vm.expectRevert();
        treasury.setSwapFeed(address(usd), address(feed), 1000, 172800);
        assertEq(treasury.swapFeedSlippageBps(address(usd)), oldSlippage);
        assertEq(treasury.swapFeedMaxAges(address(usd)), oldAge);
        vm.prank(company);
        vm.expectRevert();
        treasury.setSwapFeed(address(usd), address(feed), 1000, 172800);
    }

    function testFuzzTinyReceiptsPreserveFivePercentBeforeHalfPercent(uint64 raw, uint8 pieces) public {
        uint256 total = bound(raw, 1, 1e12);
        uint256 n = bound(pieces, 1, 64);
        uint256 part = total / n;
        for (uint256 i; i < n; ++i) {
            _revenue(i == n - 1 ? total - part * (n - 1) : part);
        }
        assertEq(_reserve(), total / 200 > 20e6 ? 20e6 : total / 200);
        assertEq(treasury.bountyReserveUsdc(), total / 20 + _reserve());
    }

    function _factory(bytes memory path, address token) private returns (PolicyFactory f, address vault) {
        address[6] memory actors;
        for (uint8 i; i < 6; ++i) {
            actors[i] = address(new PolicyActor());
        }
        vault = actors[0];
        PolicyActor(vault).setSealed(false);
        address[2] memory tokens = [token, address(usd)];
        address[2] memory feeds = [address(feed), address(feed)];
        f = new PolicyFactory(address(catalogue), address(gov), actors, tokens, feeds, path);
        catalogue.configure(address(f), vault, true);
    }

    function testFactoryAppendsSourceAssetsRebateAndSealsAtomically() public {
        PolicyToken asset = new PolicyToken();
        (PolicyFactory f, address vault) =
            _factory(abi.encodePacked(address(asset), uint24(500), address(usd)), address(asset));
        treasury.installApprovedSource(keccak256("one"), address(f));
        assertTrue(treasury.revenueSourceSealed(vault));
        assertTrue(treasury.assetSealed(address(asset)));
        assertEq(treasury.sourceOf(f.sourceRebate(bytes32(0))), vault);
        treasury.installApprovedSource(keccak256("one"), address(f));
        assertTrue(treasury.revenueSourceSealed(vault));
        vm.expectRevert();
        treasury.installApprovedSource(keccak256("other"), address(f));
        f.changeInput(99e6);
        vm.expectRevert();
        treasury.installApprovedSource(keccak256("one"), address(f));
    }

    function testNewConversionMinimumAtOracleBoundaryAndAtomicRetry() public {
        PolicyToken asset = new PolicyToken();
        (PolicyFactory f, address vault) = _factory(
            abi.encodePacked(address(asset), uint24(500), address(usd)), address(asset));
        f.changeInput(1_010_101);
        vm.expectRevert(abi.encodeWithSelector(Treasury.UnreachableConversionMinimum.selector, address(asset)));
        treasury.installApprovedSource(bytes32("floor"), address(f));
        assertFalse(treasury.assetSealed(address(asset)));
        assertFalse(treasury.revenueSourceSealed(vault));
        f.changeInput(1_010_102);
        vm.expectRevert(abi.encodeWithSelector(Treasury.UnreachableConversionMinimum.selector,address(asset)));
        treasury.installApprovedSource(bytes32("floor"), address(f));
        f.changeInput(25_252_526);
        treasury.installApprovedSource(bytes32("floor"), address(f));
        assertTrue(treasury.assetSealed(address(asset)));
        assertEq(treasury.conversionMinUsdc(address(asset)), 1e6);
    }

    function testUntrustedFactoryAndSealedSourceRejected() public {
        PolicyToken asset = new PolicyToken();
        (PolicyFactory f, address vault) =
            _factory(abi.encodePacked(address(asset), uint24(500), address(usd)), address(asset));
        catalogue.configure(address(f), vault, false);
        vm.expectRevert();
        treasury.installApprovedSource(bytes32(0), address(f));
        catalogue.configure(address(f), vault, true);
        PolicyActor(vault).setSealed(true);
        vm.expectRevert();
        treasury.installApprovedSource(bytes32(0), address(f));
        assertFalse(treasury.assetSealed(address(asset)));
    }

    function _recordAssetRevenue(address source, PolicyToken asset, uint256 amount) private {
        asset.mint(source, amount);
        vm.startPrank(source);
        asset.approve(address(treasury), amount);
        treasury.recordRevenue(address(asset), amount);
        vm.stopPrank();
    }

    function _available(address source, PolicyToken asset) private view returns (uint256 amount) {
        (amount,,) = treasury.previewSourceFeeConversion(source, address(asset));
    }

    function _assertConversionLimits(address source, PolicyToken asset, uint256 cap, uint256 minimum, uint64 interval)
        private view
    {
        (uint256 maxInput, uint256 minUsdc, uint64 cooldown) = treasury.sourceConversionLimits(source, address(asset));
        assertEq(maxInput, cap);
        assertEq(minUsdc, minimum);
        assertEq(cooldown, interval);
    }

    function testFactoryConversionLimitsAndReplayPreserveBothSourceWindows() public {
        PolicyToken asset = new PolicyToken();
        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(0x333), uint24(100), address(usd));
        (PolicyFactory first, address vaultA) = _factory(path, address(asset));
        treasury.installApprovedSource(bytes32("first"), address(first));
        (PolicyFactory second, address vaultB) = _factory(path, address(asset));
        second.changeInput(50e6);
        treasury.installApprovedSource(bytes32("second"), address(second));
        _assertConversionLimits(vaultA, asset, 100e6, 1e6, 1 hours);
        _assertConversionLimits(vaultB, asset, 50e6, 1e6, 1 hours);

        _recordAssetRevenue(vaultA, asset, 150e6);
        _recordAssetRevenue(vaultB, asset, 150e6);
        assertEq(_available(vaultA, asset), 100e6);
        assertEq(_available(vaultB, asset), 50e6);
        assertEq(treasury.convertSourceFeesToUSDC(vaultA, address(asset)), 100e6);
        assertEq(_available(vaultB, asset), 50e6);
        router.setOutput(50e6);
        assertEq(treasury.convertSourceFeesToUSDC(vaultB, address(asset)), 50e6);

        vm.mockCallRevert(address(feed), abi.encodeWithSelector(PolicyFeed.latestRoundData.selector), bytes("offline"));
        treasury.installApprovedSource(bytes32("second"), address(second));
        vm.clearMockedCalls();
        assertEq(treasury.pendingRevenue(vaultA, address(asset)), 50e6);
        assertEq(treasury.pendingRevenue(vaultB, address(asset)), 100e6);
        assertEq(_available(vaultA, asset), 0);
        assertEq(_available(vaultB, asset), 0);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        assertEq(_available(vaultA, asset), 50e6);
        assertEq(_available(vaultB, asset), 50e6);
    }

    function testGovernedNewAssetsGiveTheTreasuryIndependentConversionLimits() public {
        _checkTreasuryDefaultForGovernedAsset(100e6);
        _checkTreasuryDefaultForGovernedAsset(500e6);
    }

    function _checkTreasuryDefaultForGovernedAsset(uint256 proposedCap) private {
        PolicyToken asset = new PolicyToken();
        PolicyFeed assetFeed = new PolicyFeed();
        uint256 quotedAt = vm.getBlockTimestamp();
        vm.mockCall(address(assetFeed), abi.encodeWithSelector(PolicyFeed.decimals.selector), abi.encode(uint8(18)));
        vm.mockCall(address(assetFeed), abi.encodeWithSelector(PolicyFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(3e18), quotedAt, quotedAt, uint80(1)));
        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(0x333), uint24(100), address(usd));
        (PolicyFactory factory, address vault) = _factory(path, address(asset));
        factory.changeFeed(0, address(assetFeed));
        factory.changeInput(proposedCap);
        treasury.installApprovedSource(bytes32(proposedCap), address(factory));
        _assertConversionLimits(vault, asset, proposedCap, 1e6, 1 hours);
        // At 3 USDC per six-decimal token, a 100 USDC tranche rounds up by one input unit.
        uint256 treasuryCap = 33_333_334;
        _assertConversionLimits(address(treasury), asset, treasuryCap, 1e6, 1 hours);

        asset.mint(address(treasury), proposedCap);
        (uint256 available, uint256 minOut,) = treasury.previewFeeConversion(address(asset));
        assertEq(available, treasuryCap);
        assertEq(minOut, 99_000_001);
        router.setOutput(minOut);
        assertEq(treasury.convertFeesToUSDC(address(asset)), minOut);
        assertEq(treasury.pendingRevenue(address(treasury), address(asset)), proposedCap - treasuryCap);
    }

    function testGovernedAssetUnattributedFeesCanFundTheConversionBounty() public {
        treasury = new Treasury(address(usd), address(router), 10e6, false, 0);
        treasury.setRescueSafe(safe);
        treasury.setCompany(company);
        treasury.setSwapFeed(address(usd), address(feed), 100, 3600);
        treasury.sealAsset(address(usd));
        treasury.setConversionBountyCooldown(6 hours, 100);
        treasury.setConversionBounty(true, 0.5e6);
        treasury.installGovernancePolicy(address(gov), address(catalogue), address(new PolicyActor()));
        treasury.sealConfiguration();

        PolicyToken asset = new PolicyToken();
        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(0x333), uint24(100), address(usd));
        (PolicyFactory factory, address vault) = _factory(path, address(asset));
        factory.changeInput(30e6);
        treasury.installApprovedSource(bytes32("governed"), address(factory));
        _assertConversionLimits(vault, asset, 30e6, 1e6, 1 hours);
        _assertConversionLimits(address(treasury), asset, 100e6, 1e6, 1 hours);
        _recordAssetRevenue(vault, asset, 40e6);
        asset.mint(address(treasury), 60e6);

        (uint256 amount, uint256 floor,) = treasury.previewFeeConversion(address(asset));
        assertEq(amount, 60e6);
        assertEq(floor, 59.4e6);
        router.setOutput(60e6);
        vm.prank(keeper);
        assertEq(treasury.convertSourceFeeChunk(address(treasury), address(asset), amount), 60e6);
        assertEq(usd.balanceOf(keeper), 0.5e6);
        assertEq(usd.balanceOf(address(treasury)), 59.5e6);
        assertEq(treasury.pendingRevenue(address(treasury), address(asset)), 0);
        assertEq(treasury.pendingRevenue(vault, address(asset)), 40e6);
    }

    function testBootstrapAndTreasuryConversionDefaultsSurviveNewSource() public {
        PolicyToken asset = new PolicyToken();
        treasury = new Treasury(address(usd), address(router), 10e6, false, 0);
        treasury.setRescueSafe(safe);
        treasury.setCompany(company);
        treasury.setSwapFeed(address(usd), address(feed), 100, 3600);
        treasury.sealAsset(address(usd));
        treasury.setSwapFeed(address(asset), address(feed), 100, 3600);
        treasury.setSwapPoolFee(address(asset), 500);
        treasury.setPublicConversion(address(asset), 80e6, 8e6, 4 hours);
        treasury.sealAsset(address(asset));
        address[] memory actors = new address[](1);
        actors[0] = address(sourceA);
        treasury.installRevenueSource(address(sourceA), actors);
        treasury.sealRevenueSource(address(sourceA));
        treasury.installGovernancePolicy(address(gov), address(catalogue), address(new PolicyActor()));
        treasury.sealConfiguration();

        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(usd));
        (PolicyFactory factory, address newSource) = _factory(path, address(asset));
        treasury.installApprovedSource(bytes32("new"), address(factory));
        _assertConversionLimits(address(sourceA), asset, 80e6, 8e6, 4 hours);
        _assertConversionLimits(address(treasury), asset, 80e6, 8e6, 4 hours);
        _assertConversionLimits(newSource, asset, 100e6, 1e6, 1 hours);
        _recordAssetRevenue(address(sourceA), asset, 120e6);
        _recordAssetRevenue(newSource, asset, 120e6);
        asset.mint(address(treasury), 120e6);
        assertEq(_available(address(sourceA), asset), 80e6);
        assertEq(_available(address(treasury), asset), 80e6);
        assertEq(_available(newSource, asset), 100e6);
    }

    function testReusedConversionAssetRequiresQualifiedGovernedLimits() public {
        PolicyToken asset = new PolicyToken();
        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(usd));
        (PolicyFactory first, address vaultA) = _factory(path, address(asset));
        treasury.installApprovedSource(bytes32("qualified"), address(first));
        (PolicyFactory second, address vaultB) = _factory(path, address(asset));
        bytes memory invalid = abi.encodeWithSelector(Treasury.UnreachableConversionMinimum.selector, address(asset));
        second.changeInput(20e6);
        vm.expectRevert(invalid);
        treasury.installApprovedSource(bytes32("next"), address(second));
        second.changeInput(50e6);
        second.changeMinimumAndCooldown(2e6, 1 hours);
        vm.expectRevert(invalid);
        treasury.installApprovedSource(bytes32("next"), address(second));
        second.changeMinimumAndCooldown(1e6, 2 hours);
        vm.expectRevert(invalid);
        treasury.installApprovedSource(bytes32("next"), address(second));
        assertFalse(treasury.revenueSourceSealed(vaultB));
        _assertConversionLimits(vaultA, asset, 100e6, 1e6, 1 hours);
        second.changeMinimumAndCooldown(1e6, 1 hours);
        treasury.installApprovedSource(bytes32("next"), address(second));
        _assertConversionLimits(vaultB, asset, 50e6, 1e6, 1 hours);
    }

    function testSealedSettlementSourceUsesOnlyTheTreasurySelectedBackupWhenPrimaryDisappears() public {
        // The shared fixture also covers legacy split ownership. New fallback approvals
        // require the deployed configuration where the chain Safe holds all three roles.
        treasury = new Treasury(address(usd),address(router),10e6,false,0);
        treasury.setRescueSafe(safe);
        treasury.setCompany(safe);
        treasury.setSwapFeed(address(usd),address(feed),100,3600);
        treasury.sealAsset(address(usd));
        treasury.installGovernancePolicy(address(gov),address(catalogue),address(gov));
        treasury.finalizePublicBootstrap(safe);
        address sequencer = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;
        vm.etch(sequencer,hex"00");
        vm.mockCall(sequencer,abi.encodeWithSelector(PolicyFeed.latestRoundData.selector),
            abi.encode(uint80(1),int256(0),block.timestamp - 1 days,block.timestamp,uint80(1)));
        GovernanceTreasuryInstallationGuard guard = new GovernanceTreasuryInstallationGuard();
        PolicyFeed replacement = new PolicyFeed();
        PolicyFeed unrelated = new PolicyFeed();
        vm.prank(safe);
        treasury.approveConversionFallback(address(usd),address(replacement),address(0),0);
        vm.etch(address(feed),hex"");
        assertEq(treasury.conversionFallback().feedFor(address(usd)),address(replacement));
        assertEq(guard.assertAssetPolicy(address(treasury),address(usd),address(feed),3600,"",0,0,0,0),0);
        vm.expectRevert(abi.encodeWithSignature("InvalidPublication()"));
        guard.assertAssetPolicy(address(treasury),address(usd),address(replacement),3600,"",0,0,0,0);
        assertEq(treasury.swapFeeds(address(usd)),address(feed));
        // A pool can use a separate reviewed LP wrapper. Its factory cannot write to the USDC policy.
        PolicyToken asset = new PolicyToken();
        (PolicyFactory next,address vault) = _factory(abi.encodePacked(address(asset),uint24(500),address(usd)),address(asset));
        next.changeFeed(0,address(replacement));
        next.changeFeed(1,address(unrelated));
        treasury.installApprovedSource(bytes32("next"),address(next));
        assertTrue(treasury.revenueSourceSealed(vault));
        assertEq(treasury.swapFeeds(address(usd)),address(feed));
        vm.expectRevert(abi.encodeWithSignature("InvalidPublication()"));
        guard.assertAssetPolicy(address(treasury),address(usd),address(unrelated),3600,"",0,0,0,0);
        vm.mockCallRevert(address(replacement),abi.encodeWithSelector(PolicyFeed.latestRoundData.selector),bytes("unavailable"));
        vm.expectRevert(TreasuryConversionFallback.OracleUnavailable.selector);
        guard.assertAssetPolicy(address(treasury),address(usd),address(feed),3600,"",0,0,0,0);
    }

    function testSourceMayInheritOnlyAnAlreadySealedPolicy() public {
        PolicyToken asset = new PolicyToken();
        bytes memory path = abi.encodePacked(address(asset),uint24(500),address(usd));
        (PolicyFactory missing,) = _factory(path,address(asset));
        missing.inheritSealedConversion();
        vm.expectRevert(abi.encodeWithSignature("InvalidPublication()"));
        treasury.installApprovedSource(bytes32("first"),address(missing));
        (PolicyFactory first,address a) = _factory(path,address(asset));
        treasury.installApprovedSource(bytes32("first"),address(first));
        (PolicyFactory next,address b) = _factory(path,address(asset));
        next.inheritSealedConversion();
        next.changeFeed(0,address(new PolicyFeed()));
        next.changeInput(50e6);
        treasury.installApprovedSource(bytes32("next"),address(next));
        assertEq(treasury.conversionPath(address(asset)),path);
        assertEq(treasury.swapFeeds(address(asset)),address(feed));
        assertEq(treasury.swapFeedSlippageBps(address(asset)),100);
        _assertConversionLimits(a,asset,100e6,1e6,1 hours);
        _assertConversionLimits(b,asset,50e6,1e6,1 hours);
    }

    function testSharedConversionRouteAndPriceStaySealedAcrossSources() public {
        PolicyToken asset = new PolicyToken();
        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(usd));
        (PolicyFactory first,) = _factory(path, address(asset));
        treasury.installApprovedSource(bytes32("existing"), address(first));
        (PolicyFactory next, address wrongRoute) =
            _factory(abi.encodePacked(address(asset), uint24(3000), address(usd)), address(asset));
        vm.expectRevert(abi.encodeWithSignature("InvalidPublication()"));
        treasury.installApprovedSource(bytes32("venue"), address(next));
        assertFalse(treasury.revenueSourceSealed(wrongRoute));

        (PolicyFactory wrongPrice, address vault) = _factory(path, address(asset));
        wrongPrice.changeFeed(0, address(new PolicyFeed()));
        vm.expectRevert(abi.encodeWithSignature("InvalidPublication()"));
        treasury.installApprovedSource(bytes32("pricing"), address(wrongPrice));
        assertFalse(treasury.revenueSourceSealed(vault));
        assertEq(treasury.conversionPath(address(asset)), path);
        assertEq(treasury.swapFeeds(address(asset)), address(feed));
        assertEq(treasury.swapFeedSlippageBps(address(asset)), 100);
    }

    function testManualAndGovernedConversionLimitsShareSafePause() public {
        PolicyToken asset = new PolicyToken();
        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(0x333), uint24(100), address(usd));
        (PolicyFactory factory, address governed) = _factory(path, address(asset));
        treasury.installApprovedSource(bytes32("governed"), address(factory));
        address[6] memory actors = _manualActors(address(usd), address(asset));
        address manual = actors[0];
        TreasuryPolicyLib.CompanyAsset[2] memory assets;
        assets[0] = TreasuryPolicyLib.CompanyAsset(address(usd), address(feed), 3600, hex"", 0, 0, 0, 0);
        assets[1] = TreasuryPolicyLib.CompanyAsset(address(asset), address(feed), 3600, path, 40e6, 50e6, 2 hours, 100);
        vm.expectRevert(abi.encodeWithSelector(Treasury.UnreachableConversionMinimum.selector, address(asset)));
        vm.prank(safe);
        treasury.installCompanySource(actors, assets);
        assertFalse(treasury.revenueSourceSealed(manual));
        assets[1].minUsdc = 10e6;
        vm.prank(safe);
        treasury.installCompanySource(actors, assets);
        _assertConversionLimits(governed, asset, 100e6, 1e6, 1 hours);
        _assertConversionLimits(manual, asset, 40e6, 10e6, 2 hours);

        _recordAssetRevenue(governed, asset, 110e6);
        _recordAssetRevenue(manual, asset, 90e6);
        vm.prank(safe);
        treasury.pauseRevenueFor(1 hours);
        assertEq(_available(governed, asset), 0);
        assertEq(_available(manual, asset), 0);
        vm.prank(safe);
        treasury.setDistributionsPaused(false);
        assertEq(_available(governed, asset), 100e6);
        assertEq(_available(manual, asset), 40e6);
        vm.expectRevert();
        treasury.convertSourceFeeChunk(manual, address(asset), 5e6);
        router.setOutput(5e6);
        assertEq(treasury.convertSourceFeeChunk(governed, address(asset), 5e6), 5e6);
        router.setOutput(40e6);
        assertEq(treasury.convertSourceFeesToUSDC(manual, address(asset)), 40e6);
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + 1 hours);
        assertEq(_available(governed, asset), 100e6);
        assertEq(_available(manual, asset), 0);
        vm.warp(start + 2 hours);
        assertEq(_available(manual, asset), 40e6);
    }

    function testTwoHopConversionUsesSealedPathOracleFloorAndReceivedUsdcOnly() public {
        PolicyToken asset = new PolicyToken();
        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(0x333), uint24(100), address(usd));
        (PolicyFactory f, address vault) = _factory(path, address(asset));
        treasury.installApprovedSource(bytes32(0), address(f));
        PolicyActor(vault).setSealed(true);
        asset.mint(vault, 100e6);
        vm.startPrank(vault);
        asset.approve(address(treasury), 100e6);
        treasury.recordRevenue(address(asset), 100e6);
        vm.stopPrank();
        assertEq(_reserve(), 0);
        uint256 out = treasury.convertSourceFeesToUSDC(vault, address(asset));
        assertEq(out, 100e6);
        assertEq(_reserve(), 0.5e6);
        assertEq(asset.allowance(address(treasury), address(router)), 0);
        assertEq(treasury.pendingRevenue(vault, address(asset)), 0);
    }

    function testTwoHopPartialFillAndOutputBelowOracleFloorRevertAtomically() public {
        PolicyToken asset = new PolicyToken();
        bytes memory path = abi.encodePacked(address(asset), uint24(500), address(0x333), uint24(100), address(usd));
        (PolicyFactory f, address vault) = _factory(path, address(asset));
        treasury.installApprovedSource(bytes32(0), address(f));
        asset.mint(vault, 100e6);
        vm.startPrank(vault);
        asset.approve(address(treasury), 100e6);
        treasury.recordRevenue(address(asset), 100e6);
        vm.stopPrank();
        router.setPartial(true);
        vm.expectRevert();
        treasury.convertSourceFeesToUSDC(vault, address(asset));
        assertEq(_reserve(), 0);
        assertEq(treasury.pendingRevenue(vault, address(asset)), 100e6);
        router.setPartial(false);
        router.setOutput(1);
        vm.expectRevert();
        treasury.convertSourceFeesToUSDC(vault, address(asset));
        assertEq(asset.balanceOf(address(treasury)), 100e6);
    }

    function testModernDepositAmountAndCapRemainSourceLocalAndCooldownsStayFixed() public {
        _revenue(1000e6);
        vm.prank(address(sourceA));
        treasury.payDepositBounty(keeper, other, 1000e8);
        vm.prank(safe);
        treasury.setSourceBounty(address(sourceA), 2, 1e6, 1e6);
        vm.prank(address(sourceA));
        vm.expectRevert();
        treasury.payDepositBounty(other, keeper, 1000e8);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(address(sourceA));
        vm.expectRevert();
        treasury.payDepositBounty(other, keeper, 1000e8);
        assertEq(treasury.depositBountyDailySpent(address(sourceA)), 0.25e6);
        (uint256 amount,) = treasury.sourceBounty(address(sourceB), 2);
        assertEq(amount, 0.25e6);
    }

    function testBoundedPruningHasNoRewardAndNoDiscretionaryKeyReset() public {
        _revenue(1000e6);
        bytes32 key = keccak256("paid");
        _reward(1, key, keeper);
        uint256 previous = usd.balanceOf(keeper);
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert();
        treasury.pruneBountyWindows(keeper, 0);
        vm.expectRevert();
        treasury.pruneBountyWindows(keeper, 257);
        treasury.pruneBountyWindows(keeper, 256);
        assertEq(usd.balanceOf(keeper), previous);
        assertEq(_reward(0, key, keeper), 0);
    }

    function testFuzzBountyCapChangeCannotRefillConsumedAddressCredit(uint8 changes) public {
        _revenue(10000e6);
        assertEq(_reward(1, keccak256("start"), keeper), 0.05e6);
        uint256 n = bound(changes, 1, 40);
        vm.startPrank(safe);
        for (uint256 i; i < n; ++i) {
            if (i % 2 == 0) treasury.setGovernanceBounties(0.01e6, 0.02e6, 1e6, 0.25e6);
            else treasury.setGovernanceBounties(0.1e6, 0.2e6, 10e6, 2.5e6);
        }
        treasury.setGovernanceBounties(0.04e6, 0.05e6, 2e6, 0.5e6);
        vm.stopPrank();
        vm.warp(block.timestamp + 30);
        assertEq(_reward(1, keccak256("after"), keeper), 0);
    }
}

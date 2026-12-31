// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {NativeFeeRebateBase} from "./NativeFeeRebate.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {DepositorVoting} from "depositor/DepositorVoting.sol";
import {AaveHedgeManager} from "dn/AaveHedgeManager.sol";
import {MultiUserVault} from "dn/MultiUserVault.sol";
import {RangeStrategyEngine} from "dn/RangeStrategyEngine.sol";
import {RangeManager} from "dn/RangeManager.sol";
import {
    AggregatorV3Interface
} from "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {INonfungiblePositionManager} from "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {PauseController} from "dn/PauseController.sol";
import {IAaveV3Pool} from "dn/interfaces/IAaveV3Pool.sol";

/// @notice Economic completion: all seven HF values and explicit stress fixtures.
/// Native installation, real Uni LP and real Aave balances/debt. Voting
/// traverses its actual calendar. A pinned fork cannot publish future Chainlink
/// rounds: only round freshness is refreshed at the original fork prices. This
/// is a controlled-oracle integration scenario, not observed market history.
contract NativeHfEconomicForkTest is NativeFeeRebateBase {
    int256 private ethPrice;
    int256 private stablePrice;
    AaveHedgeManager private hedge;

    struct Position {
        uint256 collateral;
        uint256 debt;
        uint256 threshold;
        uint256 hf;
        uint256 liquidity;
    }

    function _configuration(G.Profile profile) internal override {
        super._configuration(profile);
        // Exact current WETH/USDC DN range calibration, not the wider generic
        // native-installation fixture. The constructor arguments enter the vote.
        config.strategyConfig = abi.encode(
            RangeStrategyEngine.InitialConfig(
                900,
                900,
                3600,
                900,
                28800,
                900,
                400,
                400,
                300,
                500,
                2500,
                300,
                2500,
                2000,
                2500,
                10000,
                5000,
                30,
                12500,
                1000,
                650
            )
        );
    }

    function setUp() public {
        _setUpNative(G.Profile.DN);
        _deploySuite();
        hedge = AaveHedgeManager(suite.hedge);
        (, ethPrice,,,) = AggregatorV3Interface(ETH_FEED).latestRoundData();
        (, stablePrice,,,) = AggregatorV3Interface(USDC_FEED).latestRoundData();
    }

    function _freshOriginalPrices() private {
        vm.mockCall(
            ETH_FEED,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), ethPrice, vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
        vm.mockCall(
            USDC_FEED,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), stablePrice, vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
        RangeManager(suite.rangeManager).refreshPriceCache();
    }

    function _position() private view returns (Position memory p) {
        (p.collateral, p.debt,, p.threshold,, p.hf) = hedge.pool().getUserAccountData(suite.hedge);
        uint256[] memory ids = RangeManager(suite.rangeManager).getOwnerPositions();
        if (ids.length != 0) {
            (,,,,,,, uint128 liquidity,,,,) = INonfungiblePositionManager(NPM).positions(ids[0]);
            p.liquidity = liquidity;
        }
    }

    function _voteHf(uint32 buffer) private {
        (, uint64 nextProposalAt,) = voting.parameterCooldown(suite.vault, 4);
        if (vm.getBlockTimestamp() < nextProposalAt) {
            vm.warp(nextProposalAt);
            vm.roll(vm.getBlockNumber() + 1);
            _freshOriginalPrices();
        }
        voting.processMaturities(suite.vault, 256);
        vm.prank(alice);
        uint256 id = voting.propose(suite.vault, 4, buffer, keccak256(abi.encode("native HF allocation", buffer)));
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
        (,, uint64 nextExecutionAt) = voting.parameterCooldown(suite.vault, 4);
        uint64 executableAt = voting.getProposal(id).executableAt;
        vm.warp(executableAt > nextExecutionAt ? executableAt : nextExecutionAt);
        vm.roll(vm.getBlockNumber() + 1);
        _freshOriginalPrices();
        Position memory before = _position();
        uint256 revision = RangeStrategyEngine(suite.engine).depositorConfigurationRevision();
        vm.prank(keeper);
        voting.execute(id);
        Position memory after_ = _position();
        assertEq(after_.collateral, before.collateral, "vote alone never moves collateral");
        assertEq(after_.debt, before.debt, "vote alone never borrows or repays");
        assertEq(after_.liquidity, before.liquidity, "vote alone never rewrites the LP");
        assertEq(hedge.operationalHfTargetBps(), 15000 + buffer);
        assertEq(hedge.hfRepairTriggerBps(), 14000);
        assertEq(hedge.reserveHfTargetBps(), 15000);
        assertEq(RangeStrategyEngine(suite.engine).depositorConfigurationRevision(), revision + 1);
        assertFalse(RangeStrategyEngine(suite.engine).checkpointDue(), "the vote refreshes the strategy atomically");
        assertTrue(RangeStrategyEngine(suite.engine).previewDecision().dataFresh);
    }

    function _convergeWithPublicDeposit(uint16 target) private {
        Position memory before = _position();
        _invest(alice);
        Position memory after_ = _position();
        assertGt(after_.debt, before.debt, "canonical deposit creates real additional Aave debt");
        assertGt(after_.collateral, before.collateral, "canonical deposit supplies real collateral");
        assertGt(after_.liquidity, before.liquidity, "canonical deposit adds to the pooled NFT");
        uint256 incrementTarget =
            (after_.collateral - before.collateral) * after_.threshold / (after_.debt - before.debt);
        assertApproxEqAbs(
            incrementTarget,
            target,
            100,
            "incremental allocation follows the voted target (<=0.01 HF rounding/oracle tolerance)"
        );
        uint256 goal = uint256(target) * 1e14;
        assertLe(
            _distance(after_.hf, goal),
            _distance(before.hf, goal) + 1e14,
            "funded canonical operations converge without forcing incumbent liquidation"
        );
        assertGe(after_.hf, 1.5e18);
        assertEq(hedge.hedgeTargetBps(), 10000, "DN coverage remains 100%");
        emit log_named_uint("target HF bps", target);
        emit log_named_uint("actual HF", after_.hf);
        emit log_named_uint("Aave collateral USD e8", after_.collateral);
        emit log_named_uint("Aave debt USD e8", after_.debt);
        emit log_named_uint("pooled LP liquidity", after_.liquidity);
    }

    function _distance(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a - b : b - a;
    }

    /// @dev Controlled loss-of-collateral fixture: impersonation exists only in
    /// this local test. Real Aave withdraws/balances are used, no account-data
    /// mock or synthetic debt storage. This is not a reachable protocol action.
    function _collateralShock(uint16 targetHf) private {
        Position memory p = _position();
        uint256 targetCollateral = p.debt * targetHf / p.threshold;
        uint256 removeNative = (p.collateral - targetCollateral) / 100;
        IAaveV3Pool lendingPool = hedge.pool();
        vm.prank(suite.hedge);
        lendingPool.withdraw(USDC, removeNative, address(0x57E55));
        emit log_named_uint("controlled shock HF", _position().hf);
    }

    function testRepairBelow14RemainsPublicWhenWithdrawalsPausedAndEngineUnavailable() public {
        _invest(alice);
        _collateralShock(13900);
        Position memory before = _position();
        assertLt(before.hf, 1.4e18);
        vm.prank(founder);
        PauseController(suite.pause).pauseWithdrawals();
        vm.mockCallRevert(suite.engine, abi.encodeWithSignature("previewDecision()"), bytes("engine unavailable"));
        uint256 gasBefore = gasleft();
        vm.prank(keeper);
        hedge.repairHealthFactor();
        uint256 measured = gasBefore - gasleft();
        Position memory after_ = _position();
        assertLt(after_.debt, before.debt);
        assertGt(after_.hf, before.hf);
        assertGe(after_.hf, 1.5e18);
        assertEq(hedge.hfRepairTriggerBps(), 14000);
        emit log_named_uint("measured local repair call gas (fixture warmth, no L1 data)", measured);
    }

    function testNativeAboveRepairBoundaryDoesNotForceARebalanceOrRepay() public {
        _invest(alice);
        _collateralShock(14001);
        Position memory before = _position();
        assertGe(before.hf, 1.4e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AaveHedgeManager.HedgeCheck.selector, uint8(44)));
        hedge.repairHealthFactor();
        assertEq(_position().debt, before.debt);
    }

    function testUnavailableFlashLoanFailsAtomicallyWithoutInventingLiquidity() public {
        _invest(alice);
        _collateralShock(13900);
        Position memory before = _position();
        vm.mockCallRevert(
            AAVE,
            abi.encodeWithSignature("flashLoanSimple(address,address,uint256,bytes,uint16)"),
            bytes("controlled flash liquidity outage")
        );
        vm.prank(keeper);
        vm.expectRevert();
        hedge.repairHealthFactor();
        assertEq(_position().debt, before.debt);
        assertEq(_position().collateral, before.collateral);
    }

    function testDirectPartialRepaymentSurvivesUnavailableResidualFlashLoan() public {
        _invest(alice);
        _collateralShock(13900);
        Position memory before = _position();
        // A small, explicitly supplied direct repayment cannot repair all debt.
        deal(WETH, suite.hedge, 1e14);
        vm.mockCallRevert(
            AAVE,
            abi.encodeWithSignature("flashLoanSimple(address,address,uint256,bytes,uint16)"),
            bytes("controlled flash liquidity outage")
        );
        vm.prank(keeper);
        hedge.repairHealthFactor();
        Position memory after_ = _position();
        assertLt(after_.debt, before.debt);
        assertGt(after_.hf, before.hf);
        assertEq(IERC20(WETH).balanceOf(suite.hedge), 0);
    }

    function testSevenHfTargetsDriveRealCapitalAndWithdrawals() public {
        _invest(alice);
        vm.warp(vm.getBlockTimestamp() + 901);
        vm.roll(vm.getBlockNumber() + 1);
        _freshOriginalPrices();
        _invest(bob);
        vm.warp(vm.getBlockTimestamp() + 901);
        vm.roll(vm.getBlockNumber() + 1);
        _freshOriginalPrices();
        _invest(address(0xDE903));
        Position memory first = _position();
        assertGt(first.debt, 0);
        assertGt(first.collateral, 0);
        assertGt(first.liquidity, 0);
        vm.warp(vm.getBlockTimestamp() + 7 days + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _freshOriginalPrices();
        uint32[8] memory buffers = [uint32(3000), 4000, 5000, 6000, 7000, 8000, 9000, 3000];
        for (uint256 i; i < buffers.length; ++i) {
            _voteHf(buffers[i]);
            _convergeWithPublicDeposit(uint16(15000 + buffers[i]));
            if (buffers[i] == 9000) {
                Position memory before = _position();
                vm.warp(vm.getBlockTimestamp() + 4 hours + 1);
                vm.roll(vm.getBlockNumber() + 1);
                _freshOriginalPrices();
                vm.prank(bob);
                MultiUserVault(payable(suite.vault)).withdrawPercentage(25);
                Position memory after_ = _position();
                assertLt(after_.debt, before.debt);
                assertLt(after_.collateral, before.collateral);
                assertGe(
                    after_.hf, before.hf - 1e14, "raising target cannot prevent a proportional exit below that target"
                );
            }
        }
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.setHfRepairConfig(14001, 25e8);
        vm.expectRevert(AaveHedgeManager.DepositorConfigurationInvalid.selector);
        hedge.setOperationalHfBufferBps(9000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AaveHedgeManager.HedgeCheck.selector, uint8(44)));
        hedge.repairHealthFactor();
        vm.warp(vm.getBlockTimestamp() + 4 hours + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _freshOriginalPrices();
        vm.prank(address(0xDE903));
        MultiUserVault(payable(suite.vault)).withdrawPercentage(100);
        vm.prank(bob);
        MultiUserVault(payable(suite.vault)).withdrawPercentage(100);
        vm.prank(alice);
        MultiUserVault(payable(suite.vault)).withdrawPercentage(100);
        Position memory last = _position();
        assertEq(last.debt, 0);
        assertEq(last.collateral, 0);
        assertEq(last.liquidity, 0);
        assertEq(MultiUserVault(payable(suite.vault)).totalShares(), 1_000_000);
    }
}

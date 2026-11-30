// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Vm} from "forge-std/Vm.sol";

import {PublicCalibrationCandidateTest, ICalibrationFeed} from "./PublicCalibrationCandidate.t.sol";
import {StandardVault, StandardRangeManager, StandardEngine, StandardModule, DNEngine, AaveHedgeManager} from "../test/NativeFactoryFixture.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {IRangeStrategyEngine} from "standard/interfaces/IRangeStrategyEngine.sol";
import {RangeOperations} from "standard/RangeOperations.sol";
import {IUniswapV3Pool} from "v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {INonfungiblePositionManager} from "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IAaveV3Pool} from "dn/interfaces/IAaveV3Pool.sol";

interface IAutomaticRawFeed {
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @dev Installed ONLY in disposable forks after controlled time travel.
/// Persistent code/storage, rather than vm.mockCall, makes a cost snapshot
/// reproducible in Anvil. No constructor, address or price enters production.
contract CalibrationHeartbeatFixture {
    int256 private answer;
    uint8 public decimals;
    string public description;
    function initialize(int256 a, uint8 d, string calldata s) external {
        require(answer == 0 && a > 0);
        answer = a; decimals = d; description = s;
    }
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}

/// @notice Config-driven test adapter for the received native V3 families.
/// Normal paths use real tokens/DEX/Aave. Funding, future heartbeat timestamps,
/// market trades and explicitly injected stresses are local test conditions.
/// Each measured call exports its entire pre-state; Node replays a cold actual
/// transaction and prices its exact calldata with Arbitrum NodeInterface.
abstract contract PublicAutomaticExecutionFixture is PublicCalibrationCandidateTest {
    string internal outputDirectory;
    uint256 internal capitalUsdE8;
    uint256 internal startingTimestamp;

    function setUp() public virtual override {
        super.setUp();
        outputDirectory = vm.envString("FACTORY_GAS_FIXTURE_DIR");
        capitalUsdE8 = vm.envUint("PUBLIC_CALIBRATION_CAPITAL_USD_E8");
        require(capitalUsdE8 >= config.minDepositUsdE8 && capitalUsdE8 <= config.maxDepositUsdE8, "Capital outside pool limits");
        startingTimestamp = block.timestamp;
    }

    function _manager() internal view returns (StandardRangeManager) { return StandardRangeManager(suite.rangeManager); }
    function _vault() internal view returns (StandardVault) { return StandardVault(payable(suite.vault)); }
    function _engine() internal view returns (StandardEngine) { return StandardEngine(suite.engine); }
    function _cadence() internal view returns(uint32[6] memory c) {
        (bool ok,bytes memory raw)=suite.engine.staticcall(abi.encodeWithSignature("strategyConfig()"));
        require(ok&&raw.length>=192,"Missing installed strategy cadence");c=abi.decode(raw,(uint32[6]));
    }

    function _amount(uint256 usd, bool tokenZero) internal view returns (uint256) {
        (uint128 p0, uint128 p1,,,,) = _manager().priceCache();
        return Math.mulDiv(usd, 10 ** (tokenZero ? config.decimals0 : config.decimals1), tokenZero ? p0 : p1, Math.Rounding.Up);
    }

    function _fundAndApprove(address user, bool tokenZero) internal returns (uint256 amount) {
        _manager().refreshPriceCache();
        amount = _amount(capitalUsdE8, tokenZero);
        address token = tokenZero ? t0 : t1;
        deal(token, user, amount);
        vm.deal(user, 100 ether);
        vm.startPrank(user);
        IERC20(token).transfer(user, amount); // record the funded balance in the replay overlay
        IERC20(token).approve(suite.vault, amount);
        vm.stopPrank();
    }

    function queueAutomatic(address user, bool tokenZero) external {
        require(msg.sender == address(this));
        uint256 amount = _fundAndApprove(user, tokenZero);
        vm.prank(user); _vault().deposit(tokenZero ? amount : 0, tokenZero ? 0 : amount);
    }

    function processAutomatic() external {
        require(msg.sender == address(this));
        _process(false);
    }

    function _process(bool measured) internal {
        _manager().refreshPriceCache();
        if (_engine().checkpointDue()) { vm.prank(keeper); _engine().checkpointMarketState(); }
        (bool zero, uint256 amount) = _vault().getDepositSwapParams();
        (uint256[] memory inputs, uint256[] memory outputs) = _swapArrays(zero, amount);
        bytes memory data = abi.encodeCall(StandardVault.processDepositPermissionless, (inputs, outputs, zero ? t0 : t1, zero ? t1 : t0));
        if (measured) _measured("firstMint", keeper, suite.vault, data, false);
        else { vm.prank(keeper); (bool ok, bytes memory result) = suite.vault.call(data); _requireCall(ok, result); }
    }

    function _swapArrays(bool zero, uint256 amount) internal view returns (uint256[] memory inputs, uint256[] memory outputs) {
        inputs = new uint256[](amount == 0 ? 0 : 1); outputs = new uint256[](inputs.length);
        if (amount == 0) return (inputs, outputs);
        (uint128 p0, uint128 p1,,,,) = _manager().priceCache();
        (,,,, uint24 slippage,,,) = _manager().config();
        uint256 fair = Math.mulDiv(amount, uint256(zero ? p0 : p1) * 10 ** (zero ? config.decimals1 : config.decimals0), uint256(zero ? p1 : p0) * 10 ** (zero ? config.decimals0 : config.decimals1));
        inputs[0] = amount; outputs[0] = Math.mulDiv(fair, 10000 - slippage, 10000);
    }

    function _invest(address user, bool zero) internal { this.queueAutomatic(user, zero); _process(false); assertGt(_shares(user), 0); }

    function _physicalHeartbeat(address wrapper) internal {
        address raw = ICalibrationFeed(wrapper).underlyingFeed();
        // A time-travel fixture preserves the archived answer, decimals and
        // description. Never replace an unavailable feed or its price with $1.
        (, int256 answer,,,) = IAutomaticRawFeed(raw).latestRoundData();
        uint8 decimals = IAutomaticRawFeed(raw).decimals(); string memory label = IAutomaticRawFeed(raw).description();
        vm.etch(raw, type(CalibrationHeartbeatFixture).runtimeCode);
        // Isolated address already has real feed storage. Clear only the three
        // fixture fields before installing its explicit test state.
        vm.store(raw, bytes32(uint256(0)), bytes32(0));
        vm.store(raw, bytes32(uint256(1)), bytes32(0));
        vm.store(raw, bytes32(uint256(2)), bytes32(0));
        CalibrationHeartbeatFixture(raw).initialize(answer, decimals, label);
    }

    function _fresh() internal {
        _physicalHeartbeat(config.feed0); _physicalHeartbeat(config.feed1);
        address nativeFeed = validator.chainBindings().nativeUsdFeed;
        if (nativeFeed != config.feed0 && nativeFeed != config.feed1) _physicalHeartbeat(nativeFeed);
        _manager().refreshPriceCache();
    }

    function _advance(uint256 seconds_) internal { vm.warp(vm.getBlockTimestamp() + seconds_); vm.roll(vm.getBlockNumber() + 1); _fresh(); }

    function _requireCall(bool ok, bytes memory result) internal pure {
        if (!ok) assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
    }

    function _checkJson(string memory key, address target, bytes memory data) internal returns (string memory) {
        (bool ok, bytes memory result) = target.staticcall(data); require(ok, "Snapshot check failed");
        vm.serializeAddress(key, "to", target); vm.serializeBytes(key, "data", data);
        return vm.serializeBytes(key, "result", result);
    }

    function _measured(string memory action, address from, address target, bytes memory data, bool requireFlash) internal {
        vm.deal(from, 100 ether);
        string memory stateName = string.concat(action, ".state.json");
        _exportForkOverlay(string.concat(outputDirectory, "/", stateName));
        vm.startStateDiffRecording();
        vm.recordLogs();
        vm.prank(from); (bool ok, bytes memory returned) = target.call(data); _requireCall(ok, returned);
        if (requireFlash) {
            Vm.Log[] memory logs = vm.getRecordedLogs(); bool found;
            for (uint256 i; i < logs.length; ++i) if (logs[i].emitter == config.aavePool && logs[i].topics.length > 0 && logs[i].topics[0] == keccak256("FlashLoan(address,address,address,uint256,uint8,uint256,uint16)")) found = true;
            assertTrue(found, "A real Aave flash loan must execute");
        }
        string memory key = string.concat("automatic-", action);
        vm.serializeString(key, "schema", "liquidhub.public-calibration-transaction-case.v1");
        vm.serializeString(key, "action", action); vm.serializeString(key, "stateFile", stateName);
        vm.serializeUint(key, "timestamp", vm.getBlockTimestamp()); vm.serializeUint(key, "blockNumber", vm.getBlockNumber());
        vm.serializeAddress(key, "from", from); vm.serializeAddress(key, "to", target);
        vm.serializeAddress(key, "vault", suite.vault); vm.serializeAddress(key, "rangeManager", suite.rangeManager);
        vm.serializeAddress(key, "hedge", suite.hedge); vm.serializeAddress(key, "treasury", address(treasury));
        vm.serializeBytes(key, "data", data); vm.serializeUint(key, "value", 0);
        vm.serializeBool(key, "requiresFlashLoan", requireFlash);
        vm.serializeBytes32(key, "configurationHash", keccak256(abi.encode(config)));
        vm.serializeBytes32(key, "runtimeHash", target.codehash);
        string memory metadata = vm.serializeBytes(key, "configuration", abi.encode(config));
        string memory checks = string.concat("[", _checkJson(string.concat(key,"-shares"),suite.vault,abi.encodeWithSignature("totalShares()")), ",", _checkJson(string.concat(key,"-positions"),suite.rangeManager,abi.encodeWithSignature("getOwnerPositions()")), "]");
        string memory file = string.concat(outputDirectory,"/",action,".case.json");
        vm.writeJson(metadata,file); vm.writeJson(checks,file,".checks");
    }

    function testAutomaticDeposit() public {
        uint256 amount = _fundAndApprove(alice, false);
        _measured("deposit", alice, suite.vault, abi.encodeCall(StandardVault.deposit,(0,amount)), false);
        assertEq(_vault().getPendingDepositsCount(),1);
    }

    function testAutomaticFirstMint() public {
        this.queueAutomatic(alice,false); _process(true); assertGt(_shares(alice),0);
    }

    function testAutomaticConversion() public {
        _invest(alice,false);
        // Treasury-only fee-buffer fixture, not historical LP revenue.
        address asset = t0 == USDC ? t1 : t0; uint256 index = asset == t0 ? 0 : 1;
        uint256 price; { (uint128 p0,uint128 p1,,,,)=_manager().priceCache(); price=index==0?p0:p1; }
        uint256 threshold = Math.mulDiv(config.conversionMinUsdc[index] * 100, 10 ** (index==0?config.decimals0:config.decimals1), price, Math.Rounding.Up);
        uint256 conversion = threshold * 2;
        if (conversion > config.conversionMaxInput[index]) conversion = config.conversionMaxInput[index];
        require(conversion > threshold && conversion != 0,"Conversion limits cannot produce an executable test");
        deal(asset,address(treasury),IERC20(asset).balanceOf(address(treasury))+conversion);
        vm.prank(address(treasury));IERC20(asset).transfer(address(treasury),conversion);
        _measured("conversion",keeper,address(treasury),abi.encodeWithSignature("convertFeesToUSDC(address)",asset),false);
    }

    function testAutomaticPartialWithdraw() public {
        _invest(alice,false); _advance(uint256(config.depositCooldown)+1); uint256 beforeShares=_shares(alice);
        _measured("partialWithdraw",alice,suite.vault,abi.encodeCall(StandardVault.withdrawPercentage,(50)),false);
        assertGt(_shares(alice),0); assertLt(_shares(alice),beforeShares);
    }

    function testAutomaticFullWithdraw() public {
        _invest(alice,false); _advance(uint256(config.depositCooldown)+1);
        _measured("fullWithdraw",alice,suite.vault,abi.encodeCall(StandardVault.withdrawPercentage,(100)),false);
        assertEq(_shares(alice),0);
    }

    function uniswapV3SwapCallback(int256 amount0,int256 amount1,bytes calldata) external {
        require(msg.sender==config.dexPool);
        if(amount0>0)IERC20(t0).transfer(msg.sender,uint256(amount0));
        if(amount1>0)IERC20(t1).transfer(msg.sender,uint256(amount1));
    }

    function _spotPrice0(uint160 sqrt,uint256 price1) internal view returns(uint256) {
        if(sqrt<=type(uint128).max)return Math.mulDiv(uint256(sqrt)*sqrt,price1*10**config.decimals0,(uint256(1)<<192)*10**config.decimals1);
        return Math.mulDiv(Math.mulDiv(sqrt,sqrt,uint256(1)<<64),price1*10**config.decimals0,(uint256(1)<<128)*10**config.decimals1);
    }

    function _setPrice0ToSpot() internal {
        (uint160 sqrt,,,,,,)=IUniswapV3Pool(config.dexPool).slot0();
        (,uint128 p1,,,,)=_manager().priceCache();
        address raw=ICalibrationFeed(config.feed0).underlyingFeed();uint8 d=IAutomaticRawFeed(raw).decimals();
        uint256 answer=Math.mulDiv(_spotPrice0(sqrt,p1),10**d,1e8);
        // This is an explicit coherent market-price stress, never historical
        // price evidence. Persistent state keeps transaction replay faithful.
        _physicalHeartbeat(config.feed0);vm.store(raw,bytes32(0),bytes32(answer));
    }

    function testAutomaticRebalance() public {
        _invest(alice,false);uint256 old=_manager().getOwnerPositions()[0];
        (,,,,,,int24 upper,,,,,)=INonfungiblePositionManager(NPM).positions(old);
        int24 spacing=IUniswapV3Pool(config.dexPool).tickSpacing();int24 target=upper+spacing;
        require(target<887270,"Rebalance stress exceeds tick domain");
        // The test trader funds a real canonical V3 swap, with a price limit.
        // No pool slot, liquidity, strategy decision or safety limit is forged.
        deal(t1,address(this),10**config.decimals1*1e18);
        IUniswapV3Pool(config.dexPool).swap(address(this),false,int256(10**config.decimals1*1e18),RangeOperations.getSqrtRatioAtTick(target),"");
        _setPrice0ToSpot();
        uint32[6] memory s=_cadence();
        uint256 settle=s[4];if(settle<s[2])settle=s[2];if(settle<4 hours)settle=4 hours;
        _advance(settle+1);vm.prank(keeper);_engine().checkpointMarketState();
        _advance(uint256(s[5])+1);vm.prank(keeper);IRangeStrategyEngine.Decision memory d=_engine().checkpointMarketState();
        assertTrue(d.dataFresh);assertTrue(d.action==IRangeStrategyEngine.Action.RANGE_REBALANCE||d.action==IRangeStrategyEngine.Action.RANGE_AND_HEDGE,"Expected canonical range decision");
        RangeOperations.OptimalSwapParams memory p=_manager().getOptimalSwapParams();
        (uint256[] memory inputs,uint256[] memory outputs)=_swapArrays(p.zeroForOne,p.swapNeeded?p.amountIn:0);
        _measured("rebalance",keeper,suite.rangeManager,abi.encodeCall(StandardRangeManager.rebalance,(d.decisionHash,inputs,outputs,p.zeroForOne?t0:t1,p.zeroForOne?t1:t0)),false);
        assertEq(_manager().getOwnerPositions().length,1);assertTrue(_manager().getOwnerPositions()[0]!=old);assertFalse(_vault().isRebalancing());
    }

    function _capacity() internal view returns(uint256 cap,uint256 existing) {
        (uint128 p0,uint128 p1,,,,)=_manager().priceCache();
        (,cap,existing)=marketRisk.capacity(config.dexPool,t0,t1,config.decimals0,config.decimals1,p0,p1);
    }

    function testAutomaticDepthShock() public {
        _invest(alice,false);this.queueAutomatic(bob,false);uint256 shares=_shares(alice);
        (uint256 beforeCap,)=_capacity();uint128 liquidity=IUniswapV3Pool(config.dexPool).liquidity();
        // Labelled current-depth outage. Real TWAP and the actual guard are
        // consumed; no fake admission or off-chain success flag substitutes it.
        vm.mockCall(config.dexPool,abi.encodeWithSignature("liquidity()"),abi.encode(uint128(liquidity/1_000_000)));
        vm.expectRevert();this.processAutomatic();assertEq(_shares(alice),shares);assertEq(_vault().getPendingDepositsCount(),1);
        vm.clearMockedCalls();(uint256 afterCap,)=_capacity();assertEq(afterCap,beforeCap);
        _advance(901);_process(false);assertGt(_shares(bob),0);
    }

    function testAutomaticAggregateCapacity() public {
        _invest(alice,false);this.queueAutomatic(bob,false);(uint256 cap,)=_capacity();
        // A controlled capital donation changes the real vault NAV consumed by
        // the registry's market-wide sum. This does not create a fake deposit
        // limit shared across unrelated pools or chains.
        uint256 donated=_amount(cap*3,false);deal(t1,suite.rangeManager,IERC20(t1).balanceOf(suite.rangeManager)+donated);
        (,uint256 existing)=_capacity();assertGt(existing,cap/2);
        vm.expectRevert();this.processAutomatic();assertEq(_vault().getPendingDepositsCount(),1);
    }

    function testAutomaticDepeg() public {
        _invest(alice,false);this.queueAutomatic(bob,false);address raw=ICalibrationFeed(config.feed1).underlyingFeed();
        (,int256 answer,,,) = IAutomaticRawFeed(raw).latestRoundData();
        vm.mockCall(raw,abi.encodeWithSignature("latestRoundData()"),abi.encode(uint80(1),answer*7/10,block.timestamp,block.timestamp,uint80(1)));
        vm.expectRevert();this.processAutomatic();assertEq(_vault().getPendingDepositsCount(),1);
        vm.clearMockedCalls();_advance(901);_process(false);assertGt(_shares(bob),0);
    }

    function testAutomaticStaleOracle() public {
        _invest(alice,false);this.queueAutomatic(bob,false);address raw=ICalibrationFeed(config.feed1).underlyingFeed();
        (,int256 answer,,,) = IAutomaticRawFeed(raw).latestRoundData();uint256 stale=block.timestamp-uint256(config.maxAge1)-1;
        vm.mockCall(raw,abi.encodeWithSignature("latestRoundData()"),abi.encode(uint80(1),answer,stale,stale,uint80(1)));
        _advanceWithoutFreshness(901);
        vm.expectRevert();this.processAutomatic();assertEq(_vault().getPendingDepositsCount(),1);
        vm.clearMockedCalls();_fresh();_process(false);assertGt(_shares(bob),0);
    }

    function _advanceWithoutFreshness(uint256 seconds_) internal { vm.warp(vm.getBlockTimestamp()+seconds_);vm.roll(vm.getBlockNumber()+1); }

    function testAutomaticWithdrawalRun() public {
        uint256[] memory capitals=vm.envUint("PUBLIC_CALIBRATION_CAPITAL_CASES",",");
        for(uint256 i;i<capitals.length;++i){
        uint256 snapshot=vm.snapshotState();capitalUsdE8=capitals[i];
        _invest(alice,false);_advance(901);_invest(bob,nativeProfile!=G.Profile.DN);uint256 bobShares=_shares(bob);
        _advance(uint256(config.depositCooldown)+1);
        vm.prank(alice);_vault().withdrawPercentage(100);assertEq(_shares(alice),0);assertEq(_shares(bob),bobShares);
        vm.roll(vm.getBlockNumber()+1);vm.prank(bob);_vault().withdrawPercentage(100);assertEq(_shares(bob),0);assertEq(_manager().getOwnerPositions().length,0);
        if(nativeProfile==G.Profile.DN)assertLe(AaveHedgeManager(suite.hedge).getWethDebt(),2);
        require(vm.revertToState(snapshot),"Withdrawal case reset failed");
        }
    }
}

contract PublicCalibrationExecutionTest is PublicAutomaticExecutionFixture {}

contract PublicCalibrationDnExecutionTest is PublicAutomaticExecutionFixture {
    function _hf() internal view returns(uint256 value) { (,,,,,value)=AaveHedgeManager(suite.hedge).pool().getUserAccountData(suite.hedge); }
    function _collateralShock() internal {
        AaveHedgeManager hedge=AaveHedgeManager(suite.hedge);
        (uint256 collateral,uint256 debt,,uint256 threshold,,)=hedge.pool().getUserAccountData(suite.hedge);
        (,uint128 p1,,,,)=_manager().priceCache();uint256 target=debt*13900/threshold;
        uint256 remove=Math.mulDiv(collateral-target,10**config.decimals1,p1);
        IAaveV3Pool lending=hedge.pool();
        vm.prank(suite.hedge);lending.withdraw(t1,remove,address(0x57E55));
        assertLt(_hf(),1.4e18);assertGt(_hf(),1e18);
    }

    function testAutomaticHfRepair() public {
        _invest(alice,false);_collateralShock();uint256 debt=AaveHedgeManager(suite.hedge).getWethDebt();
        _measured("repairHealthFactor",keeper,suite.hedge,abi.encodeCall(AaveHedgeManager.repairHealthFactor,()),true);
        assertLt(AaveHedgeManager(suite.hedge).getWethDebt(),debt);assertGe(_hf(),1.5e18);
        vm.prank(keeper);vm.expectRevert();AaveHedgeManager(suite.hedge).repairHealthFactor();
    }

    function testAutomaticAdjustHedge() public {
        _invest(alice,false);AaveHedgeManager hedge=AaveHedgeManager(suite.hedge);uint256 debt=hedge.getWethDebt();
        deal(t0,suite.rangeManager,IERC20(t0).balanceOf(suite.rangeManager)+debt*2);
        vm.prank(suite.rangeManager);IERC20(t0).transfer(suite.rangeManager,debt*2);
        uint32[6] memory s=_cadence();uint256 delay=s[2];
        if(delay<config.hedgeAdjustCooldown)delay=config.hedgeAdjustCooldown;if(delay<s[4])delay=s[4];
        _advance(delay+1);vm.prank(keeper);_engine().checkpointMarketState();_advance(901);vm.prank(keeper);IRangeStrategyEngine.Decision memory d=_engine().checkpointMarketState();
        assertEq(uint8(d.action),uint8(IRangeStrategyEngine.Action.HEDGE_ONLY));
        // This is the ordinary canonical adjustment, not a capped inventory-only
        // continuation: it may finish by borrowing/repaying toward the LP target.
        (,,,,,uint256 driftBefore,)=DNEngine(suite.engine).getHedgeStrategyState();
        _measured("adjustHedge",keeper,suite.hedge,abi.encodeCall(AaveHedgeManager.adjustHedge,()),false);
        (,,,,,uint256 driftAfter,)=DNEngine(suite.engine).getHedgeStrategyState();
        assertLt(driftAfter,driftBefore);assertLt(driftAfter,config.hedgeParameters[0]);
        assertEq(hedge.hedgeTargetBps(),10000);assertGe(_hf(),1.5e18);
    }

    function testAutomaticDebtInterest() public {
        _invest(alice,false);uint256 before_=AaveHedgeManager(suite.hedge).getWethDebt();assertGt(before_,0);
        _advance(7 days);uint256 after_=AaveHedgeManager(suite.hedge).getWethDebt();assertGt(after_,before_,"Real variable-debt interest must accrue");assertGt(_hf(),1.4e18);
        vm.prank(alice);_vault().withdrawPercentage(100);assertLe(AaveHedgeManager(suite.hedge).getWethDebt(),2);
    }

    function testAutomaticAaveLiquidity() public {
        _invest(alice,false);_collateralShock();AaveHedgeManager hedge=AaveHedgeManager(suite.hedge);
        (uint256 collateral,uint256 debt,,,,)=hedge.pool().getUserAccountData(suite.hedge);
        vm.mockCallRevert(config.aavePool,abi.encodeWithSignature("flashLoanSimple(address,address,uint256,bytes,uint16)"),bytes("explicit flash liquidity outage"));
        vm.prank(keeper);vm.expectRevert();hedge.repairHealthFactor();
        (uint256 afterCollateral,uint256 afterDebt,,,,)=hedge.pool().getUserAccountData(suite.hedge);assertEq(afterCollateral,collateral);assertEq(afterDebt,debt);
        vm.clearMockedCalls();vm.prank(keeper);hedge.repairHealthFactor();assertGe(_hf(),1.5e18);
    }
}

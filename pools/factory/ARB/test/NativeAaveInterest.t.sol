// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {NativeFeeRebateBase} from "./NativeFeeRebate.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {AaveHedgeManager} from "dn/AaveHedgeManager.sol";
import {IAaveV3Pool} from "dn/interfaces/IAaveV3Pool.sol";
import {RangeManager} from "dn/RangeManager.sol";
import {MultiUserVault} from "dn/MultiUserVault.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {
    AggregatorV3Interface
} from "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

interface InterestTokenWitness {
    function scaledBalanceOf(address) external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function getPreviousIndex(address) external view returns (uint256);
    function decimals() external view returns (uint8);
}

interface InterestPoolWitness {
    function getReserveNormalizedIncome(address) external view returns (uint256);
    function getReserveNormalizedVariableDebt(address) external view returns (uint256);
}

/// @notice Exports raw Aave events and endpoint getters from a local Arbitrum
/// fork. Only the initial investment and final user exit are protocol actions.
/// The intervening direct Aave calls deliberately impersonate the hedge to
/// exercise token accounting edge cases; they do not assert a public permission
/// to impersonate it. Funding and elapsed time are explicit test fixtures.
contract NativeAaveInterestForkTest is NativeFeeRebateBase {
    bytes32 private constant MINT = keccak256("Mint(address,address,uint256,uint256,uint256)");
    bytes32 private constant BURN = keccak256("Burn(address,address,uint256,uint256,uint256)");
    AaveHedgeManager private hedge;
    IAaveV3Pool private lendingPool;
    address private collateralToken;
    address private debtToken;
    int256 private originalEthPrice;
    int256 private originalStablePrice;
    string private boundaries;
    string private eventsJson;
    string private rawLogs;
    uint256 private eventCount;
    bool private smallRepayMint;
    bool private smallWithdrawalMint;

    function setUp() public {
        _setUpNative(G.Profile.DN);
        _deploySuite();
        hedge = AaveHedgeManager(suite.hedge);
        lendingPool = hedge.pool();
        collateralToken = address(hedge.aTokenUsdc());
        debtToken = address(hedge.variableDebtWeth());
        (, originalEthPrice,,,) = AggregatorV3Interface(ETH_FEED).latestRoundData();
        (, originalStablePrice,,,) = AggregatorV3Interface(USDC_FEED).latestRoundData();
    }

    function _revision(address token, bool debt) private view returns (uint256) {
        (bool ok, bytes memory data) =
            token.staticcall(abi.encodeWithSignature(debt ? "DEBT_TOKEN_REVISION()" : "ATOKEN_REVISION()"));
        require(ok && data.length == 32, "revision getter unavailable");
        return abi.decode(data, (uint256));
    }

    function _tokenState(bool debt, string memory key) private returns (string memory value) {
        address token = debt ? debtToken : collateralToken;
        InterestTokenWitness source = InterestTokenWitness(token);
        vm.serializeUint(key, "revision", _revision(token, debt));
        vm.serializeUint(key, "decimals", source.decimals());
        vm.serializeString(key, "scaledBalance", vm.toString(source.scaledBalanceOf(suite.hedge)));
        vm.serializeString(key, "balance", vm.toString(source.balanceOf(suite.hedge)));
        vm.serializeString(key, "previousIndex", vm.toString(source.getPreviousIndex(suite.hedge)));
        address implementation = address(
            uint160(uint256(vm.load(token, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)))
        );
        require(implementation.code.length != 0, "Aave implementation witness unavailable");
        vm.serializeAddress(key, "implementation", implementation);
        vm.serializeBytes32(key, "implementationCodeHash", keccak256(implementation.code));
        uint256 index = debt
            ? InterestPoolWitness(AAVE).getReserveNormalizedVariableDebt(WETH)
            : InterestPoolWitness(AAVE).getReserveNormalizedIncome(USDC);
        value = vm.serializeString(key, "normalizedIndex", vm.toString(index));
    }

    function _boundary(string memory label, uint256 sequence) private {
        string memory key = string.concat("interest-boundary-", vm.toString(sequence));
        string memory item = string.concat(
            '{"label":"',
            label,
            '","sequence":',
            vm.toString(sequence),
            ',"timestamp":',
            vm.toString(vm.getBlockTimestamp()),
            ',"collateral":',
            _tokenState(false, string.concat(key, "-collateral")),
            ',"debt":',
            _tokenState(true, string.concat(key, "-debt")),
            "}"
        );
        boundaries = string.concat(boundaries, bytes(boundaries).length == 0 ? "" : ",", item);
    }

    function _collect(uint256 sequence) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory item = logs[i];
            string memory rawKey = string.concat("interest-raw-", vm.toString(sequence), "-", vm.toString(i));
            vm.serializeUint(rawKey, "sequence", sequence);
            vm.serializeUint(rawKey, "logIndex", i);
            vm.serializeAddress(rawKey, "address", item.emitter);
            string[] memory topics = new string[](item.topics.length);
            for (uint256 j; j < topics.length; ++j) {
                topics[j] = vm.toString(item.topics[j]);
            }
            vm.serializeString(rawKey, "topics", topics);
            string memory raw = vm.serializeString(rawKey, "data", vm.toString(item.data));
            rawLogs = string.concat(rawLogs, bytes(rawLogs).length == 0 ? "" : ",", raw);
            bool debt = item.emitter == debtToken;
            if ((!debt && item.emitter != collateralToken) || item.topics.length != 3) continue;
            bool mint = item.topics[0] == MINT;
            if (!mint && item.topics[0] != BURN) continue;
            address account = address(uint160(uint256(item.topics[mint ? 2 : 1])));
            if (account != suite.hedge) continue;
            (uint256 value, uint256 increase, uint256 index) = abi.decode(item.data, (uint256, uint256, uint256));
            if (sequence == 4 && debt && mint) smallRepayMint = true;
            if (sequence == 5 && !debt && mint) smallWithdrawalMint = true;
            string memory key = string.concat("interest-event-", vm.toString(eventCount++));
            vm.serializeUint(key, "sequence", sequence);
            vm.serializeString(key, "token", debt ? "debt" : "collateral");
            vm.serializeString(key, "kind", mint ? "Mint" : "Burn");
            vm.serializeString(key, "value", vm.toString(value));
            vm.serializeString(key, "balanceIncrease", vm.toString(increase));
            vm.serializeString(key, "index", vm.toString(index));
            string memory row = vm.serializeUint(key, "logIndex", i);
            eventsJson = string.concat(eventsJson, bytes(eventsJson).length == 0 ? "" : ",", row);
        }
    }

    function _freshPrices() private {
        vm.mockCall(
            ETH_FEED,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), originalEthPrice, vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
        vm.mockCall(
            USDC_FEED,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), originalStablePrice, vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
        RangeManager(suite.rangeManager).refreshPriceCache();
    }

    function testRealAaveEventsReconcileInterestAcrossFlowsAndFinalExit() public {
        _boundary("empty", 0);
        vm.recordLogs();
        _invest(alice);
        _collect(1);
        _boundary("invested", 1);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        _boundary("idle-interest", 2);

        // Genuine reserve operations, using fixture authority only. These also
        // put supply, withdrawal, borrowing and repayment in the same timestamp.
        deal(USDC, address(this), 200e6);
        IERC20(USDC).approve(AAVE, type(uint256).max);
        vm.recordLogs();
        lendingPool.supply(USDC, 100e6, suite.hedge, 0);
        vm.prank(suite.hedge);
        lendingPool.borrow(WETH, 1e15, 2, 0, suite.hedge);
        vm.prank(suite.hedge);
        lendingPool.withdraw(USDC, 1e6, suite.hedge);
        vm.prank(suite.hedge);
        lendingPool.repay(WETH, 1e12, 2, suite.hedge);
        _collect(3);
        _boundary("multiple-flows", 3);

        vm.warp(vm.getBlockTimestamp() + 3 days);
        deal(WETH, address(this), 1e18);
        IERC20(WETH).approve(AAVE, type(uint256).max);
        vm.recordLogs();
        lendingPool.repay(WETH, 1000, 2, suite.hedge);
        _collect(4);
        _boundary("repay-smaller-than-interest", 4);
        assertTrue(smallRepayMint, "a small repayment must exercise the real Mint branch");
        vm.recordLogs();
        vm.prank(suite.hedge);
        lendingPool.withdraw(USDC, 1, suite.hedge);
        _collect(5);
        _boundary("withdraw-smaller-than-interest", 5);
        assertTrue(smallWithdrawalMint, "a small withdrawal must exercise the real Mint branch");

        vm.warp(vm.getBlockTimestamp() + 1 days);
        lendingPool.supply(USDC, 10e6, address(this), 0);
        vm.recordLogs();
        IERC20(collateralToken).transfer(suite.hedge, 5e6);
        vm.prank(suite.hedge);
        IERC20(collateralToken).transfer(bob, 1e6);
        _collect(6);
        _boundary("atoken-transfers", 6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 1);
        _boundary("idle-before-exit", 7);
        _freshPrices();
        vm.recordLogs();
        vm.prank(alice);
        MultiUserVault(payable(suite.vault)).withdrawPercentage(100);
        _collect(8);
        _boundary("full-user-exit", 8);
        assertEq(IERC20(collateralToken).balanceOf(suite.hedge), 0, "all collateral settled");
        assertEq(IERC20(debtToken).balanceOf(suite.hedge), 0, "all variable debt repaid");
        assertGt(eventCount, 8, "raw real Aave event coverage");

        vm.serializeAddress("aave-interest-identity", "vault", suite.vault);
        vm.serializeAddress("aave-interest-identity", "rangeManager", suite.rangeManager);
        vm.serializeAddress("aave-interest-identity", "hedge", suite.hedge);
        vm.serializeAddress("aave-interest-identity", "pool", AAVE);
        vm.serializeAddress("aave-interest-identity", "collateral", USDC);
        vm.serializeAddress("aave-interest-identity", "borrow", WETH);
        vm.serializeAddress("aave-interest-identity", "aToken", collateralToken);
        string memory identity = vm.serializeAddress("aave-interest-identity", "variableDebtToken", debtToken);
        string memory fixture = string.concat(
            '{"schema":"liquidhub.aave-interest.native-fixture.v1","chainId":42161,',
            '"fork":{"blockNumber":501800198,"blockHash":"',
            vm.toString(vm.envOr("AAVE_INTEREST_FORK_HASH", bytes32(0))),
            '"},"scope":"local fork; controlled time, fixture funding and direct hedge impersonation between native investment and native user exit",',
            '"identity":',
            identity,
            ',"boundaries":[',
            boundaries,
            '],"events":[',
            eventsJson,
            '],"rawLogs":[',
            rawLogs,
            "]}"
        );
        console2.log("AAVE_INTEREST_FIXTURE:", fixture);
    }
}

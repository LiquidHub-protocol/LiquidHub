// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IRiskNativeHedge, MinimumHedgeLiquidity} from "./MinimumHedgeLiquidity.sol";

interface IHedgeQueueVault {
    function hedgeManager() external view returns (address);
    function rangeManager() external view returns (address);
    function pendingDepositTotals() external view returns (uint256, uint256);
    function getPendingDepositsCount() external view returns (uint256);
}
interface IHedgeQueueRange {
    function oracleFeeds() external view returns (address, address);
}
interface IHedgeQueueFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @dev DN accepts settlement tokens only. Bound each queued hedge by its entire
/// deposit, valued at the same sealed USD feeds used when the vault opens it.
/// Supply accounting is constant time. Borrow reads aggregate identical feeds
/// across all markets and consult only groups with outstanding tickets for this debt.
abstract contract HedgeQueueAccounting {
    struct ActiveGroups {
        bytes32[] keys;
        mapping(bytes32 => uint256) indexPlusOne;
    }

    struct Totals { uint256 amount; uint256 count; }
    struct Queue { bytes32 group; Totals last; }
    struct PriceGroup {
        address collateral;
        address debt;
        address feed0;
        address feed1;
        uint256 unit0;
        uint256 unit1;
        Totals pending;
    }
    struct Book {
        mapping(address => Queue) queues;
        mapping(address => Totals) pendingSupply;
        mapping(bytes32 => PriceGroup) groups;
        mapping(address => ActiveGroups) activeDebtGroups;
    }
    function _hedgeQueueBook() internal view virtual returns (Book storage);
    error InvalidHedgeQueue();

    function _isQueueSource(address vault) internal view virtual returns (bool);

    /// @notice Anyone can reconcile a registered DN source after a refund or emergency exit.
    function syncHedgeQueue(address vault) external {
        if (!_isQueueSource(vault)) revert InvalidHedgeQueue();
        IHedgeQueueVault source = IHedgeQueueVault(vault);
        (uint256 pending0, uint256 amount) = source.pendingDepositTotals();
        uint256 count = source.getPendingDepositsCount();
        if (pending0 != 0 || (count == 0) != (amount == 0)) revert InvalidHedgeQueue();
        Queue storage q = _hedgeQueueBook().queues[vault];
        if (amount == q.last.amount && count == q.last.count) return;
        if (q.group == 0) q.group = _bind(source);
        PriceGroup storage group = _hedgeQueueBook().groups[q.group];
        Totals storage supply = _hedgeQueueBook().pendingSupply[group.collateral];
        supply.amount = supply.amount - q.last.amount + amount;
        supply.count = supply.count - q.last.count + count;
        group.pending.amount = group.pending.amount - q.last.amount + amount;
        group.pending.count = group.pending.count - q.last.count + count;
        q.last = Totals(amount, count);
        ActiveGroups storage active = _hedgeQueueBook().activeDebtGroups[group.debt];
        uint256 index = active.indexPlusOne[q.group];
        if (group.pending.count != 0 && index == 0) {
            active.keys.push(q.group);
            active.indexPlusOne[q.group] = active.keys.length;
        } else if (group.pending.count == 0 && index != 0) {
            bytes32 last = active.keys[active.keys.length - 1];
            active.keys[index - 1] = last;
            active.indexPlusOne[last] = index;
            active.keys.pop();
            delete active.indexPlusOne[q.group];
        }
    }

    function _bind(IHedgeQueueVault vault) private returns (bytes32 key) {
        IRiskNativeHedge hedge = IRiskNativeHedge(vault.hedgeManager());
        address collateral = hedge.aTokenUsdc();
        address debt = hedge.variableDebtWeth();
        (address feed0, address feed1) = IHedgeQueueRange(vault.rangeManager()).oracleFeeds();
        key = keccak256(abi.encode(collateral, debt, feed0, feed1));
        PriceGroup storage group = _hedgeQueueBook().groups[key];
        if (group.debt == address(0)) {
            if (collateral == address(0) || debt == address(0) || feed0 == address(0) || feed1 == address(0))
                revert InvalidHedgeQueue();
            group.collateral = collateral;
            group.debt = debt;
            group.feed0 = feed0;
            group.feed1 = feed1;
            group.unit0 = 10 ** uint256(IERC20Metadata(hedge.weth()).decimals());
            group.unit1 = 10 ** uint256(IERC20Metadata(hedge.usdc()).decimals());
        }
    }

    function minimumHedgeAvailable(address gate, address installedHedge, uint256 usd8, uint256 p0, uint256 p1)
        external view returns (bool)
    {
        IRiskNativeHedge hedge = IRiskNativeHedge(installedHedge);
        Totals memory supply = _hedgeQueueBook().pendingSupply[hedge.aTokenUsdc()];
        MinimumHedgeLiquidity.QueueRoom memory queue;
        queue.supply = supply.amount;
        queue.supplies = supply.count;
        bytes32[] storage groups = _hedgeQueueBook().activeDebtGroups[hedge.variableDebtWeth()].keys;
        uint256 length = groups.length;
        // Limit only the cost of the governance witness; queue writes and exits stay available.
        if (length > 64) return false;
        for (uint256 i; i < length; ++i) {
            PriceGroup storage g = _hedgeQueueBook().groups[groups[i]];
            uint256 value = Math.mulDiv(g.pending.amount, _price(g.feed1), g.unit1, Math.Rounding.Up);
            queue.borrow += Math.mulDiv(value, g.unit0, _price(g.feed0), Math.Rounding.Up);
            queue.borrows += g.pending.count;
        }
        return MinimumHedgeLiquidity.available(gate, installedHedge, usd8, p0, p1, queue);
    }

    function _price(address feed) private view returns (uint256) {
        (uint80 round, int256 answer,, uint256 updated, uint80 answered) = IHedgeQueueFeed(feed).latestRoundData();
        // The narrowest age permitted by the native vault is one hour. Using it
        // here also covers a later Safe tightening on any pool sharing the feed.
        if (answer <= 0 || updated == 0 || updated > block.timestamp || block.timestamp - updated > 1 hours
            || answered < round) revert InvalidHedgeQueue();
        return uint256(answer);
    }
}

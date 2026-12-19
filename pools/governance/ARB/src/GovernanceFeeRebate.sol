// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {PoolAuthorTerms} from "./PoolAuthorTerms.sol";
import {GovernanceTypes as G} from "./GovernanceTypes.sol";

/// @dev Required future governance API: immutable, complete historical membership.
/// Both boundaries are inclusive; the answer is final only after endBlock.
/// An address must have been active strictly BEFORE startBlock and must not
/// have changed membership during [startBlock, endBlock]. No retroactive edits.
interface IHistoricalTechnicalGovernance {
    function eligibleThroughoutPeriod(address account, uint64 startBlock, uint64 endBlock, uint64 startTime, uint64 endTime) external view returns (bool);
}

interface IRebateRevenueRecipient {
    function recordRevenue(address token, uint256 amount) external;
}

interface IFeeSourceTreasury {
    function sourceOf(address actor) external view returns (address);
    function company() external view returns (address);
}

interface IRebatePoolRate {
    function commissionRate() external view returns (uint256);
    function syncFeesForDeposits() external;
}

/// @notice Funded commission rebates for complete eligible collection periods.
/// @dev The one pooled position compounds gross fees less its own normal rate.
/// An escrow funded ONLY by that pool's commission keeps the maximum rebate and
/// passes the rest to the existing revenue recipient. No principal enters here.
/// Public bounded settlement releases either user rebates or unused company
/// commission. Historical membership is read at settlement, never trusted to UI.
contract GovernanceFeeRebate is ReentrancyGuard {
    using SafeERC20 for IERC20;

    address public constant BURNED_SHARES = address(0xdead);
    uint256 public constant REBATE_BPS = G.MEMBER_REBATE_BPS;
    uint16 private authorRateBps = G.MIN_POOL_AUTHOR_BPS;
    event AuthorRateChanged(uint16 previousBps, uint16 newBps);
    error AuthorRateSafeOnly();
    error InvalidAuthorRate();
    uint256 public constant KEEPER_INTERVAL = 1 days;
    address public immutable poolAuthor;
    address public authorKeeper;
    address public pendingAuthorKeeper;
    event AuthorKeeperNominated(address indexed nominee);
    event AuthorKeeperChanged(address indexed previousKeeper, address indexed nextKeeper);
    address private immutable installer;
    uint64 public lastKeeperProof;
    uint256 public authorCredit0;
    uint256 public authorCredit1;
    uint256 public authorPaid0;
    uint256 public authorPaid1;
    bool private confirming;
    event KeeperConfirmed(address indexed keeper, uint64 observedAt);
    event AuthorCredited(address indexed author, uint256 amount0, uint256 amount1);
    event AuthorPaid(address indexed author, address indexed token, uint256 amount);
    uint256 public constant MIN_NORMAL_BPS = G.MIN_POOL_COMMISSION_BPS;
    uint256 public constant MAX_NORMAL_BPS = G.MAX_POOL_COMMISSION_BPS;
    uint256 public immutable NORMAL_BPS;
    uint256 public immutable MEMBER_BPS;
    uint256 public constant MAX_LOTS = 32;
    // Covers cold membership, snapshots and binary lookups in long histories.
    // The native scale harness bounds the history read below 200k; keep a
    // finite stipend and copy only one word even if a dependency misbehaves.
    uint256 private constant GOVERNANCE_GAS = 250_000;

    address public immutable pool;
    address public immutable feeCollector;
    address public immutable governance;
    address public immutable treasury;
    IERC20 public immutable token0;
    IERC20 public immutable token1;

    struct ShareCheckpoint {
        uint256 firstLot;
        uint256 shares;
    }

    struct Lot {
        uint64 startBlock;
        uint64 endBlock;
        uint64 startTime;
        uint64 endTime;
        uint256 shares;
        uint256 reserve0;
        uint256 reserve1;
        uint256 resolvedShares;
        uint256 allocated0;
        uint256 allocated1;
    }

    uint64 public boundaryTimestamp;
    uint64 public boundaryBlock;
    uint256 public lotCount;
    uint256 public totalShares;
    uint256 public pendingCommission0;
    uint256 public pendingCommission1;
    // Includes unresolved lots AND credited but unpaid claims.
    uint256 public reserved0;
    uint256 public reserved1;
    uint256 public totalClaimable0;
    uint256 public totalClaimable1;
    mapping(uint256 => Lot) public lots;
    mapping(address => uint256) public shares;
    mapping(address => ShareCheckpoint[]) private _shareHistory;
    mapping(address => uint256) public nextLot;
    mapping(address => uint256) public claimable0;
    mapping(address => uint256) public claimable1;

    error PoolOnly();
    error CollectorOnly();
    error InvalidConfiguration();
    error InvalidFunding();
    error UnsupportedToken();
    error InvalidBatch();
    event LotRecorded(uint256 indexed lot, uint64 startBlock, uint64 endBlock, uint256 reserve0, uint256 reserve1);
    event AccountSettled(address indexed account, uint256 indexed lot, bool eligible, uint256 amount0, uint256 amount1);
    event GovernanceUnavailable(address indexed account, uint256 indexed lot);
    event Claimed(address indexed account, uint256 amount0, uint256 amount1);

    modifier onlyPool() {
        if (msg.sender != pool) revert PoolOnly();
        _;
    }

    constructor(
        address pool_,
        address collector_,
        address governance_,
        address treasury_,
        IERC20 token0_,
        IERC20 token1_,
        uint256 normalBps_,
        address author_,
        address keeper_
    ) {
        if (
            pool_ == address(0) || collector_ == address(0) || governance_.code.length == 0
                || treasury_.code.length == 0 || address(token0_) == address(token1_)
                || address(token0_).code.length == 0 || address(token1_).code.length == 0
                || normalBps_ < MIN_NORMAL_BPS || normalBps_ > MAX_NORMAL_BPS
            || (author_ == address(0)) != (keeper_ == address(0))
        ) revert InvalidConfiguration();
        // Deployment binds the rate from this pool’s TAUX_PRELEV_BPS.
        // A fixture can create the escrow inside its Vault constructor, before
        // its runtime code exists. Every fee hook rechecks the binding below.
        if (pool_.code.length != 0 && IRebatePoolRate(pool_).commissionRate() != normalBps_) {
            revert InvalidConfiguration();
        }
        NORMAL_BPS = normalBps_;
        MEMBER_BPS = normalBps_ > REBATE_BPS ? normalBps_ - REBATE_BPS : 0;
        pool = pool_;
        feeCollector = collector_;
        poolAuthor = author_;
        authorKeeper = keeper_;
        installer = msg.sender;
        governance = governance_;
        treasury = treasury_;
        token0 = token0_;
        token1 = token1_;
        boundaryBlock = uint64(block.number);
        boundaryTimestamp = uint64(block.timestamp);
    }

    /// Factory calls once, atomically with the final readiness check.
    function startAuthorCoverage() external {
        if (msg.sender != installer || poolAuthor == address(0) || lastKeeperProof != 0) revert InvalidConfiguration();
        _confirm();
    }

    function authorCovered() public view returns (bool) {
        return lastKeeperProof != 0 && block.timestamp < uint256(lastKeeperProof) + PoolAuthorTerms.COVERAGE;
    }

    /// Current share of gross collected LP fees, expressed in basis points.
    function AUTHOR_BPS() external view returns (uint256) { return authorRateBps; }

    /// The installed Treasury binds company() to the chain's founding Safe at sealing.
    function authorRateSafe() public view returns (address) {
        return IFeeSourceTreasury(treasury).company();
    }

    function setAuthorRateBps(uint16 newBps) external {
        if (msg.sender != authorRateSafe()) revert AuthorRateSafeOnly();
        if (newBps < G.MIN_POOL_AUTHOR_BPS || newBps > G.MAX_POOL_AUTHOR_BPS) revert InvalidAuthorRate();
        if (lastKeeperProof == 0 || confirming) revert InvalidConfiguration();
        uint16 previousBps = authorRateBps;
        if (newBps == previousBps) return;
        // Collection calls back into recordRevenue/recordFees at the previous rate.
        confirming = true;
        IRebatePoolRate(pool).syncFeesForDeposits();
        confirming = false;
        authorRateBps = newBps;
        emit AuthorRateChanged(previousBps, newBps);
    }

    /// Nomination alone changes neither the revenue destination nor the service clock.
    function nominateAuthorKeeper(address candidate) external {
        if (msg.sender != poolAuthor || confirming) revert InvalidConfiguration();
        pendingAuthorKeeper = candidate;
        emit AuthorKeeperNominated(candidate);
    }

    function acceptAuthorKeeper() external {
        if (msg.sender != pendingAuthorKeeper || lastKeeperProof == 0 || confirming) revert InvalidConfiguration();
        emit AuthorKeeperChanged(authorKeeper, msg.sender);
        delete pendingAuthorKeeper;
        authorKeeper = msg.sender;
        _confirmAfterCollection();
    }

    /// A late confirmation must collect with the expired beneficiary first.
    /// sync calls back into recordRevenue/recordFees, so this entry has its own guard.
    function confirmKeeper() external {
        if (msg.sender != authorKeeper || lastKeeperProof == 0 || confirming) revert InvalidConfiguration();
        _confirmAfterCollection();
    }

    function _confirmAfterCollection() private {
        if (!authorCovered()) {
            confirming = true;
            IRebatePoolRate(pool).syncFeesForDeposits();
            confirming = false;
        }
        _confirm();
    }

    /// Pool actors report completed work even when its bounty budget is empty.
    /// After expiry the explicit keeper confirmation must sweep the LP fees first.
    function recordKeeperWork(address operator) external {
        if (operator != authorKeeper || !authorCovered() || confirming) return;
        if (IFeeSourceTreasury(treasury).sourceOf(msg.sender) != pool) revert InvalidConfiguration();
        _confirm();
    }

    function _confirm() private {
        lastKeeperProof = uint64(block.timestamp);
        emit KeeperConfirmed(authorKeeper, lastKeeperProof);
    }

    function claimAuthor(address token) external nonReentrant {
        uint256 amount;
        if (token == address(token0)) {
            amount = authorCredit0;
            authorCredit0 = 0;
            authorPaid0 += amount;
        } else if (token == address(token1)) {
            amount = authorCredit1;
            authorCredit1 = 0;
            authorPaid1 += amount;
        } else revert UnsupportedToken();
        if (amount != 0) {
            IERC20(token).safeTransfer(poolAuthor, amount);
            emit AuthorPaid(poolAuthor, token, amount);
        }
    }

    /// @dev Exact existing RangeOperations/AutonomousRevenueLib recipient ABI.
    function recordRevenue(address token, uint256 amount) external nonReentrant {
        if (msg.sender != feeCollector) revert CollectorOnly();
        if (token != address(token0) && token != address(token1)) revert UnsupportedToken();
        IERC20 asset = IERC20(token);
        uint256 beforeBalance = asset.balanceOf(address(this));
        asset.safeTransferFrom(msg.sender, address(this), amount);
        if (asset.balanceOf(address(this)) - beforeBalance != amount) revert InvalidFunding();
        if (token == address(token0)) pendingCommission0 += amount;
        else pendingCommission1 += amount;
    }

    /// @dev Mandatory integration hook BEFORE every share change. The pool must
    /// first crystallize outstanding fees, as its normal deposit/withdraw does.
    function setShares(address account, uint256 newShares) external onlyPool {
        totalShares = totalShares - shares[account] + newShares;
        shares[account] = newShares;
        uint256 firstLot = lotCount + 1;
        ShareCheckpoint[] storage history = _shareHistory[account];
        if (history.length != 0 && history[history.length - 1].firstLot == firstLot) {
            history[history.length - 1].shares = newShares;
        } else {
            history.push(ShareCheckpoint(firstLot, newShares));
        }
        // Preserve old unpaid rights on full withdrawal and later redeposit.
        if (nextLot[account] == 0) nextLot[account] = firstLot;
    }

    function recordFees(uint256 gross0, uint256 gross1, uint256 commission0, uint256 commission1)
        external
        onlyPool
        nonReentrant
    {
        if (IRebatePoolRate(pool).commissionRate() != NORMAL_BPS) revert InvalidConfiguration();
        if (
            commission0 != Math.mulDiv(gross0, NORMAL_BPS, 10_000)
                || commission1 != Math.mulDiv(gross1, NORMAL_BPS, 10_000) || pendingCommission0 != commission0
                || pendingCommission1 != commission1
        ) revert InvalidFunding();
        pendingCommission0 = 0;
        pendingCommission1 = 0;
        uint64 start = boundaryBlock;
        uint64 startTime = boundaryTimestamp;
        boundaryBlock = uint64(block.number);
        boundaryTimestamp = uint64(block.timestamp);
        if (gross0 == 0 && gross1 == 0) return;
        uint256 treasury0 = commission0;
        uint256 treasury1 = commission1;
        if (authorCovered()) {
            uint256 author0 = Math.mulDiv(gross0, authorRateBps, 10_000);
            uint256 author1 = Math.mulDiv(gross1, authorRateBps, 10_000);
            authorCredit0 += author0;
            authorCredit1 += author1;
            treasury0 -= author0;
            treasury1 -= author1;
            emit AuthorCredited(poolAuthor, author0, author1);
        }
        if (totalShares == 0) {
            _sendTreasury(treasury0, treasury1);
            return;
        }
        // Difference of rounded fees bounds the provision and gives an exact
        // member-rate rounded fee for a single eligible holder, even at 0 bps.
        uint256 rebate0 = commission0 - Math.mulDiv(gross0, MEMBER_BPS, 10_000);
        uint256 rebate1 = commission1 - Math.mulDiv(gross1, MEMBER_BPS, 10_000);
        if (rebate0 == 0 && rebate1 == 0) {
            _sendTreasury(treasury0, treasury1);
            return;
        }
        lots[++lotCount] = Lot(start, boundaryBlock, startTime, boundaryTimestamp, totalShares, rebate0, rebate1, 0, 0, 0);
        reserved0 += rebate0;
        reserved1 += rebate1;
        _sendTreasury(treasury0 - rebate0, treasury1 - rebate1);
        emit LotRecorded(lotCount, start, boundaryBlock, rebate0, rebate1);
    }

    function sharesAt(address account, uint256 lot) public view returns (uint256) {
        ShareCheckpoint[] storage history = _shareHistory[account];
        uint256 low;
        uint256 high = history.length;
        while (low < high) {
            uint256 mid = (low + high) / 2;
            if (history[mid].firstLot <= lot) low = mid + 1;
            else high = mid;
        }
        return low == 0 ? 0 : history[low - 1].shares;
    }

    /// @return known False for an immature lot or unavailable/malformed history.
    /// @return bps Rate for this completed interval, not a spot membership badge.
    function effectiveRate(address account, uint256 lot) public view returns (bool known, uint256 bps) {
        if (lot == 0 || lot > lotCount || block.number <= lots[lot].endBlock) return (false, NORMAL_BPS);
        (bool available, bool eligible) = _eligible(account, lots[lot]);
        return (available, eligible ? MEMBER_BPS : NORMAL_BPS);
    }

    /// @notice Anyone can settle for an account, including nonmembers and exited
    /// users. No free beneficiary, company approval or all-holder iteration.
    /// History failure preserves the cursor and its funded rights for a retry.
    function settle(address account, uint256 maxLots) external nonReentrant returns (uint256 processed) {
        if (maxLots == 0 || maxLots > MAX_LOTS) revert InvalidBatch();
        uint256 cursor = nextLot[account];
        if (cursor == 0) cursor = 1;
        uint256 release0;
        uint256 release1;
        while (cursor <= lotCount && processed < maxLots) {
            Lot storage lot = lots[cursor];
            if (block.number <= lot.endBlock) break;
            uint256 weight = sharesAt(account, cursor);
            if (weight != 0) {
                (bool available, bool eligible) = _eligible(account, lot);
                if (!available) {
                    emit GovernanceUnavailable(account, cursor);
                    break;
                }
                uint256 part0 = Math.mulDiv(lot.reserve0, weight, lot.shares);
                uint256 part1 = Math.mulDiv(lot.reserve1, weight, lot.shares);
                lot.resolvedShares += weight;
                lot.allocated0 += part0;
                lot.allocated1 += part1;
                if (eligible) {
                    claimable0[account] += part0;
                    claimable1[account] += part1;
                    totalClaimable0 += part0;
                    totalClaimable1 += part1;
                } else {
                    release0 += part0;
                    release1 += part1;
                }
                // Once all historical shares are resolved, only rounding dust
                // remains; no legitimate claim can be swept or expire.
                if (lot.resolvedShares == lot.shares) {
                    release0 += lot.reserve0 - lot.allocated0;
                    release1 += lot.reserve1 - lot.allocated1;
                }
                emit AccountSettled(account, cursor, eligible, part0, part1);
            }
            ++cursor;
            ++processed;
        }
        nextLot[account] = cursor;
        reserved0 -= release0;
        reserved1 -= release1;
        _sendTreasury(release0, release1);
    }

    /// @notice Public payment to its fixed owner. Even a keeper cannot redirect it.
    function claimFor(address account) external nonReentrant {
        uint256 amount0 = claimable0[account];
        uint256 amount1 = claimable1[account];
        claimable0[account] = 0;
        claimable1[account] = 0;
        totalClaimable0 -= amount0;
        totalClaimable1 -= amount1;
        reserved0 -= amount0;
        reserved1 -= amount1;
        if (amount0 != 0) token0.safeTransfer(account, amount0);
        if (amount1 != 0) token1.safeTransfer(account, amount1);
        emit Claimed(account, amount0, amount1);
    }

    function _eligible(address account, Lot storage lot) private view returns (bool available, bool eligible) {
        // Permanent anti-inflation shares have no holder or premium rights.
        // Anyone can settle their funded fraction back to the existing Treasury.
        if (account == BURNED_SHARES) return (true, false);
        bytes memory input =
            abi.encodeCall(IHistoricalTechnicalGovernance.eligibleThroughoutPeriod, (account, lot.startBlock, lot.endBlock, lot.startTime, lot.endTime));
        address target = governance;
        uint256 gasLimit = GOVERNANCE_GAS;
        uint256 value;
        uint256 returned;
        // Bound copied return data as well as gas. Unknown != nonmember.
        assembly ("memory-safe") {
            let output := mload(0x40)
            mstore(output, 0)
            available := staticcall(gasLimit, target, add(input, 32), mload(input), output, 32)
            returned := returndatasize()
            value := mload(output)
        }
        available = available && returned == 32 && value <= 1;
        eligible = available && value == 1;
    }

    function _sendTreasury(uint256 amount0, uint256 amount1) private {
        if (amount0 != 0) {
            token0.safeApprove(treasury, amount0);
            IRebateRevenueRecipient(treasury).recordRevenue(address(token0), amount0);
            token0.safeApprove(treasury, 0);
        }
        if (amount1 != 0) {
            token1.safeApprove(treasury, amount1);
            IRebateRevenueRecipient(treasury).recordRevenue(address(token1), amount1);
            token1.safeApprove(treasury, 0);
        }
    }
}

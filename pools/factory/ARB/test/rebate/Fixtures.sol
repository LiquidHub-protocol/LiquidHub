// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {INonfungiblePositionManager} from "v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import {RangeOperations as StandardOperations} from "standard/RangeOperations.sol";
import {RangeOperations as DnOperations} from "dn/RangeOperations.sol";
import {GovernanceFeeRebate, IHistoricalTechnicalGovernance} from "liquidhub-governance/GovernanceFeeRebate.sol";

contract RebateToken is ERC20 {
    uint8 private immutable _precision;
    address public rejectedRecipient;
    address public callback;
    address public callbackAccount;
    bool public callbackBlocked;

    constructor(string memory symbol_, uint8 precision_) ERC20(symbol_, symbol_) {
        _precision = precision_;
    }

    function decimals() public view override returns (uint8) {
        return _precision;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function rejectRecipientForTest(address to) external {
        rejectedRecipient = to;
    }

    function setCallbackForTest(address target, address account) external {
        callback = target;
        callbackAccount = account;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(to != rejectedRecipient, "recipient rejects token");
        if (callback != address(0) && msg.sender == callback) {
            (bool ok,) = callback.call(abi.encodeCall(GovernanceFeeRebate.claimFor, (callbackAccount)));
            callbackBlocked = !ok;
        }
        return super.transfer(to, amount);
    }
}

/// @dev TEST FIXTURE, not a governance implementation. Controller injects the
/// results of assumed valid admissions/votes. No real admission/quorum logic.
contract MembershipHistoryFixture is IHistoricalTechnicalGovernance {
    struct Checkpoint {
        uint64 blockNumber;
        bool active;
    }
    address public immutable controller = msg.sender;
    uint256 public constant MISSED_VOTES_LIMIT = 3;
    mapping(address => Checkpoint[]) private _history;
    mapping(address => uint256) public missedVotes;
    mapping(address => bool) public active;
    uint8 public failureMode;

    modifier onlyController() {
        require(msg.sender == controller, "test controller");
        _;
    }

    function setMemberForTest(address account, bool value) external onlyController {
        _set(account, value);
    }

    function finalizedParticipationForTest(address account, bool participated) external onlyController {
        if (participated || !active[account]) return;
        if (++missedVotes[account] >= MISSED_VOTES_LIMIT) _set(account, false);
    }

    function setFailureModeForTest(uint8 mode) external onlyController {
        failureMode = mode;
    }

    function _set(address account, bool value) private {
        if (active[account] == value) return;
        active[account] = value;
        // Append even in the same block: exclusion/readmission must not erase a gap.
        _history[account].push(Checkpoint(uint64(block.number), value));
    }

    function eligibleThroughoutPeriod(address account,uint64 from,uint64 to,uint64,uint64) external view returns(bool){return _eligibleThroughout(account,from,to);}
    function eligibleThroughout(address account,uint64 from,uint64 to) external view returns(bool){return _eligibleThroughout(account,from,to);}
    function _eligibleThroughout(address account, uint64 from, uint64 to) private view returns (bool) {
        if (failureMode == 1) revert("governance unavailable");
        if (failureMode == 2) {
            assembly ("memory-safe") {
                mstore(0, 2)
                return(0, 32)
            }
        }
        if (failureMode == 3) {
            assembly ("memory-safe") { return(0, 0) }
        }
        if (failureMode == 4) {
            assembly ("memory-safe") { for {} 1 {} {} }
        }
        if (failureMode == 5) {
            // Malicious return-data expansion must not expand caller memory.
            assembly { return(0, 131072) }
        }
        require(block.number > to && from <= to, "history not final");
        Checkpoint[] storage history = _history[account];
        uint256 low;
        uint256 high = history.length;
        while (low < high) {
            uint256 mid = (low + high) / 2;
            if (history[mid].blockNumber < from) low = mid + 1;
            else high = mid;
        }
        if (low == 0 || !history[low - 1].active) return false;
        return low == history.length || history[low].blockNumber > to;
    }
}

/// @dev TEST revenue sink. Models only USDC 5% bounty reservation and company
/// withdrawal, not production conversion/bridge/bounty-admissibility logic.
contract RevenueTreasuryFixture is ReentrancyGuard {
    using SafeERC20 for IERC20;
    address public immutable company;
    IERC20 public immutable usdc;
    address private immutable _installer = msg.sender;
    address public source;
    uint256 public bountyReserve;

    constructor(address company_, IERC20 usdc_) {
        company = company_;
        usdc = usdc_;
    }

    function installSourceForTest(address source_) external {
        require(msg.sender == _installer && source == address(0), "install once");
        source = source_;
    }

    function recordRevenue(address token, uint256 amount) external nonReentrant {
        require(msg.sender == source, "source only");
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        if (token == address(usdc)) bountyReserve += amount * 500 / 10_000;
    }

    function available(IERC20 token) public view returns (uint256) {
        return token.balanceOf(address(this)) - (address(token) == address(usdc) ? bountyReserve : 0);
    }

    function withdrawCompany(IERC20 token, uint256 amount) external nonReentrant {
        require(msg.sender == company, "company only");
        require(amount <= available(token), "bounty reserve protected");
        token.safeTransfer(company, amount);
    }
}

contract PositionManagerFixture {
    RebateToken public immutable token0;
    RebateToken public immutable token1;
    uint256 public pending0;
    uint256 public pending1;

    constructor(RebateToken a, RebateToken b) {
        token0 = a;
        token1 = b;
    }

    function accrueFeesForTest(uint256 a, uint256 b) external {
        pending0 += a;
        pending1 += b;
    }

    function collect(INonfungiblePositionManager.CollectParams calldata params)
        external
        returns (uint256 a, uint256 b)
    {
        a = pending0;
        b = pending1;
        pending0 = 0;
        pending1 = 0;
        if (a != 0) token0.mint(params.recipient, a);
        if (b != 0) token1.mint(params.recipient, b);
    }
}

/// @dev TEST shared-position model, not a fork of MultiUserVault. Each call
/// executes the REAL Standard or DN RangeOperations.collectFeesForVaultCore.
/// Mock $1 token prices normalize 18/6 decimals; no hedge/oracle/FIFO simulation.
contract PooledVaultFixture is ReentrancyGuard {
    using SafeERC20 for IERC20;
    uint256 public immutable commissionRate;
    bool public immutable dn;
    RebateToken public immutable token0;
    RebateToken public immutable token1;
    PositionManagerFixture public immutable positionManager;
    GovernanceFeeRebate public immutable rebate;
    RevenueTreasuryFixture public immutable treasury;
    uint256 public totalShares;
    mapping(address => uint256) public shares;
    uint256 public accFeePerShare0;
    uint256 public accFeePerShare1;

    constructor(
        bool dn_,
        MembershipHistoryFixture governance,
        RebateToken a,
        RebateToken b,
        address company,
        uint256 normalBps
    ) {
        commissionRate = normalBps;
        dn = dn_;
        token0 = a;
        token1 = b;
        positionManager = new PositionManagerFixture(a, b);
        treasury = new RevenueTreasuryFixture(company, b);
        rebate = new GovernanceFeeRebate(
            address(this), address(this), address(governance), address(treasury), a, b, normalBps, address(0), address(0)
        );
        treasury.installSourceForTest(address(rebate));
    }

    function feeRecipient() external view returns(address){return address(rebate);}

    function nav() public view returns (uint256) {
        return token0.balanceOf(address(this)) + token1.balanceOf(address(this)) * 1e12;
    }

    function deposit(uint256 amount0, uint256 amount1) external nonReentrant returns (uint256 minted) {
        _collect();
        uint256 beforeValue = nav();
        uint256 value = amount0 + amount1 * 1e12;
        minted = totalShares == 0 ? value : Math.mulDiv(value, totalShares, beforeValue);
        require(minted != 0, "zero shares");
        if (amount0 != 0) IERC20(address(token0)).safeTransferFrom(msg.sender, address(this), amount0);
        if (amount1 != 0) IERC20(address(token1)).safeTransferFrom(msg.sender, address(this), amount1);
        shares[msg.sender] += minted;
        totalShares += minted;
        rebate.setShares(msg.sender, shares[msg.sender]);
    }

    function withdraw(uint256 amount) external nonReentrant {
        _collect();
        _withdraw(amount);
    }

    function exitAfterCheckpointForTest(uint256 amount) external nonReentrant {
        // Isolates emergency ACCOUNTING ONLY after fees have already been closed.
        require(positionManager.pending0() == 0 && positionManager.pending1() == 0, "close fees first");
        _withdraw(amount);
    }

    function _withdraw(uint256 amount) private {
        require(amount != 0 && amount <= shares[msg.sender], "shares");
        uint256 a = Math.mulDiv(token0.balanceOf(address(this)), amount, totalShares);
        uint256 b = Math.mulDiv(token1.balanceOf(address(this)), amount, totalShares);
        shares[msg.sender] -= amount;
        totalShares -= amount;
        rebate.setShares(msg.sender, shares[msg.sender]);
        if (a != 0) IERC20(address(token0)).safeTransfer(msg.sender, a);
        if (b != 0) IERC20(address(token1)).safeTransfer(msg.sender, b);
    }

    function collect() external nonReentrant {
        _collect();
    }

    function _collect() private {
        (uint256 a, uint256 b) = dn
            ? DnOperations.collectFeesForVaultCore(
                1,
                address(token0),
                address(token1),
                address(this),
                address(rebate),
                address(this),
                INonfungiblePositionManager(address(positionManager))
            )
            : StandardOperations.collectFeesForVaultCore(
                1,
                address(token0),
                address(token1),
                address(this),
                address(rebate),
                address(this),
                INonfungiblePositionManager(address(positionManager))
            );
        if (a == 0 && b == 0) rebate.recordFees(0, 0, 0, 0);
    }

    function recordFeesCollected(uint256 gross0, uint256 gross1, uint256 commission0, uint256 commission1) external {
        require(msg.sender == address(this), "self only");
        rebate.recordFees(gross0, gross1, commission0, commission1);
        if (totalShares != 0) {
            accFeePerShare0 += Math.mulDiv(gross0 - commission0, 1e36, totalShares);
            accFeePerShare1 += Math.mulDiv(gross1 - commission1, 1e36, totalShares);
        }
    }
}

/// @dev Distinct accounting and collector addresses, matching the real Vault/RM
/// split. Test installation is one-shot; neither runtime role can rebind escrow.
contract SeparatedAccountingVaultFixture {
    address public immutable controller = msg.sender;
    uint256 public immutable commissionRate;
    address public collector;
    GovernanceFeeRebate public rebate;

    constructor(uint256 normalBps) {
        commissionRate = normalBps;
    }

    function installForTest(address collector_, GovernanceFeeRebate rebate_) external {
        require(msg.sender == controller && collector == address(0), "install once");
        require(rebate_.pool() == address(this) && rebate_.feeCollector() == collector_, "bindings");
        require(rebate_.NORMAL_BPS() == commissionRate, "rate binding");
        collector = collector_;
        rebate = rebate_;
    }

    function setSharesForTest(address account, uint256 amount) external {
        require(msg.sender == controller, "controller");
        rebate.setShares(account, amount);
    }

    function recordFeesCollected(uint256 a, uint256 b, uint256 c, uint256 d) external {
        require(msg.sender == collector, "collector callback");
        rebate.recordFees(a, b, c, d);
    }
}

contract SeparatedRangeManagerFixture is ReentrancyGuard {
    bool public immutable dn;
    SeparatedAccountingVaultFixture public immutable vault;
    PositionManagerFixture public immutable manager;
    RebateToken public immutable token0;
    RebateToken public immutable token1;

    constructor(
        bool dn_,
        SeparatedAccountingVaultFixture vault_,
        PositionManagerFixture manager_,
        RebateToken a,
        RebateToken b
    ) {
        dn = dn_;
        vault = vault_;
        manager = manager_;
        token0 = a;
        token1 = b;
    }

    function collect() external nonReentrant {
        address recipient = address(vault.rebate());
        if (dn) {
            DnOperations.collectFeesForVaultCore(
                1,
                address(token0),
                address(token1),
                address(this),
                recipient,
                address(vault),
                INonfungiblePositionManager(address(manager))
            );
        } else {
            StandardOperations.collectFeesForVaultCore(
                1,
                address(token0),
                address(token1),
                address(this),
                recipient,
                address(vault),
                INonfungiblePositionManager(address(manager))
            );
        }
    }
}

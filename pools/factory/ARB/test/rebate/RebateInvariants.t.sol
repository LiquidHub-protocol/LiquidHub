// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {GovernanceFeeRebate} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {RebateToken, MembershipHistoryFixture, PooledVaultFixture, RevenueTreasuryFixture} from "./Fixtures.sol";

contract RebateHandler is Test {
    address public constant COMPANY = address(0xC0);
    address[4] public actors = [address(0xA11CE), address(0xB0B), address(0xCA401), address(0xDAD)];
    MembershipHistoryFixture public governance;
    RebateToken public weth;
    RebateToken public usdc;
    PooledVaultFixture public vault;
    GovernanceFeeRebate public rebate;
    RevenueTreasuryFixture public treasury;
    uint256 public immutable normalBps;
    uint256 public immutable memberBps;

    // Independent eager reference: eligibility transitions and share weights
    // captured by the handler at each collection, never read from rebate storage.
    mapping(address => bool) public modelActive;
    mapping(address => bool) public modelEligibleInterval;
    mapping(address => uint256) public modelLastChange;
    mapping(address => uint256) public modelMisses;
    mapping(address => uint256) public expected0;
    mapping(address => uint256) public expected1;
    mapping(address => uint256) public paid0;
    mapping(address => uint256) public paid1;

    constructor(bool dn, uint256 rate) {
        normalBps = rate;
        memberBps = rate > 200 ? rate - 200 : 0;
        vm.roll(100);
        governance = new MembershipHistoryFixture();
        weth = new RebateToken("WETH-invariant", 18);
        usdc = new RebateToken("USDC-invariant", 6);
        for (uint256 i; i < 2; ++i) {
            governance.setMemberForTest(actors[i], true);
            modelActive[actors[i]] = true;
            modelLastChange[actors[i]] = vm.getBlockNumber();
        }
        vm.roll(101);
        vault = new PooledVaultFixture(dn, governance, weth, usdc, COMPANY, rate);
        rebate = vault.rebate();
        treasury = vault.treasury();
        for (uint256 i; i < 4; ++i) {
            _deposit(actors[i], 100e6);
        }
        _resetEligibility();
    }

    function _resetEligibility() private {
        for (uint256 i; i < 4; ++i) {
            address a = actors[i];
            modelEligibleInterval[a] = modelActive[a] && modelLastChange[a] < vm.getBlockNumber();
        }
    }

    function _deposit(address account, uint256 amount) private {
        usdc.mint(account, amount);
        vm.startPrank(account);
        usdc.approve(address(vault), amount);
        vault.deposit(0, amount);
        vm.stopPrank();
    }

    function deposit(uint8 actor, uint64 raw) external {
        vm.roll(vm.getBlockNumber() + 1);
        _deposit(actors[actor % 4], bound(raw, 1e6, 1000e6));
        _resetEligibility(); // implicit zero-fee collection also closes an interval
    }

    function withdraw(uint8 actor, uint96 raw) external {
        vm.roll(vm.getBlockNumber() + 1);
        address a = actors[actor % 4];
        uint256 balance = vault.shares(a);
        if (balance == 0) return;
        vm.prank(a);
        vault.withdraw(bound(raw, 1, balance));
        _resetEligibility();
    }

    function fees(uint96 raw0, uint64 raw1) external {
        vm.roll(vm.getBlockNumber() + 1);
        uint256 total = vault.totalShares();
        if (total == 0) return;
        uint256 a = bound(raw0, 0, 100e18);
        uint256 b = bound(raw1, 0, 1000e6);
        uint256 max0 = a * normalBps / 10_000 - a * memberBps / 10_000;
        uint256 max1 = b * normalBps / 10_000 - b * memberBps / 10_000;
        for (uint256 i; i < 4; ++i) {
            address user = actors[i];
            if (modelEligibleInterval[user]) {
                expected0[user] += Math.mulDiv(max0, vault.shares(user), total);
                expected1[user] += Math.mulDiv(max1, vault.shares(user), total);
            }
        }
        vault.positionManager().accrueFeesForTest(a, b);
        vault.collect();
        _resetEligibility();
    }

    function changeMembership(uint8 actor) external {
        vm.roll(vm.getBlockNumber() + 1);
        address a = actors[actor % 4];
        modelActive[a] = !modelActive[a];
        modelLastChange[a] = vm.getBlockNumber();
        modelEligibleInterval[a] = false;
        governance.setMemberForTest(a, modelActive[a]);
    }

    function finalizedVote(uint8 actor, bool participated) external {
        vm.roll(vm.getBlockNumber() + 1);
        address a = actors[actor % 4];
        if (modelActive[a] && !participated && ++modelMisses[a] >= 3) {
            modelActive[a] = false;
            modelLastChange[a] = vm.getBlockNumber();
            modelEligibleInterval[a] = false;
        }
        governance.finalizedParticipationForTest(a, participated);
    }

    function historyFailure(bool fail) external {
        vm.roll(vm.getBlockNumber() + 1);
        governance.setFailureModeForTest(fail ? 1 : 0);
    }

    function settle(uint8 actor, uint8 batch) external {
        vm.roll(vm.getBlockNumber() + 1);
        rebate.settle(actors[actor % 4], bound(batch, 1, 32));
    }

    function claim(uint8 actor) external {
        vm.roll(vm.getBlockNumber() + 1);
        _claim(actors[actor % 4]);
    }

    function _claim(address a) private {
        uint256 before0 = weth.balanceOf(a);
        uint256 before1 = usdc.balanceOf(a);
        rebate.claimFor(a);
        paid0[a] += weth.balanceOf(a) - before0;
        paid1[a] += usdc.balanceOf(a) - before1;
    }

    function companyWithdraw() external {
        vm.roll(vm.getBlockNumber() + 1);
        vm.startPrank(COMPANY);
        treasury.withdrawCompany(weth, treasury.available(weth));
        treasury.withdrawCompany(usdc, treasury.available(usdc));
        vm.stopPrank();
    }

    function flushForFinalReferenceCheck() external {
        vm.roll(vm.getBlockNumber() + 1);
        governance.setFailureModeForTest(0);
        for (uint256 i; i < 4; ++i) {
            address a = actors[i];
            while (rebate.nextLot(a) <= rebate.lotCount()) {
                uint256 processed = rebate.settle(a, 32);
                require(processed != 0, "unresolved mature history");
            }
            _claim(a);
        }
    }
}

abstract contract RebateInvariantBase is Test {
    RebateHandler internal handler;
    function dnMode() internal pure virtual returns (bool);

    function normalRate() internal pure virtual returns (uint256) {
        return 1000;
    }

    function setUp() public {
        handler = new RebateHandler(dnMode(), normalRate());
        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = RebateHandler.deposit.selector;
        selectors[1] = RebateHandler.withdraw.selector;
        selectors[2] = RebateHandler.fees.selector;
        selectors[3] = RebateHandler.changeMembership.selector;
        selectors[4] = RebateHandler.finalizedVote.selector;
        selectors[5] = RebateHandler.historyFailure.selector;
        selectors[6] = RebateHandler.settle.selector;
        selectors[7] = RebateHandler.claim.selector;
        selectors[8] = RebateHandler.companyWithdraw.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function invariantAssetsLiabilitiesSharesAndReferenceEntitlements() public view {
        GovernanceFeeRebate rebate = handler.rebate();
        PooledVaultFixture vault = handler.vault();
        RebateToken weth = handler.weth();
        RebateToken usdc = handler.usdc();
        RevenueTreasuryFixture treasury = handler.treasury();
        assertEq(weth.balanceOf(address(rebate)), rebate.reserved0() + rebate.pendingCommission0());
        assertEq(usdc.balanceOf(address(rebate)), rebate.reserved1() + rebate.pendingCommission1());
        assertGe(rebate.reserved0(), rebate.totalClaimable0());
        assertGe(rebate.reserved1(), rebate.totalClaimable1());
        assertGe(usdc.balanceOf(address(treasury)), treasury.bountyReserve());
        uint256 sumShares;
        uint256 all0 = weth.balanceOf(address(vault)) + weth.balanceOf(address(rebate))
            + weth.balanceOf(address(treasury)) + weth.balanceOf(handler.COMPANY());
        uint256 all1 = usdc.balanceOf(address(vault)) + usdc.balanceOf(address(rebate))
            + usdc.balanceOf(address(treasury)) + usdc.balanceOf(handler.COMPANY());
        for (uint256 i; i < 4; ++i) {
            address a = handler.actors(i);
            all0 += weth.balanceOf(a);
            all1 += usdc.balanceOf(a);
            sumShares += vault.shares(a);
            assertEq(vault.shares(a), rebate.shares(a));
            assertLe(handler.paid0(a) + rebate.claimable0(a), handler.expected0(a));
            assertLe(handler.paid1(a) + rebate.claimable1(a), handler.expected1(a));
        }
        assertEq(all0, weth.totalSupply(), "all fee assets conserved");
        assertEq(all1, usdc.totalSupply(), "all principal and fee assets conserved");
        assertEq(sumShares, vault.totalShares());
        assertEq(sumShares, rebate.totalShares());
    }

    function afterInvariant() public {
        handler.flushForFinalReferenceCheck();
        for (uint256 i; i < 4; ++i) {
            address a = handler.actors(i);
            assertEq(handler.paid0(a), handler.expected0(a), "eager reference token0");
            assertEq(handler.paid1(a), handler.expected1(a), "eager reference token1");
        }
        assertEq(handler.rebate().reserved0(), 0, "all resolved: no phantom liability token0");
        assertEq(handler.rebate().reserved1(), 0, "all resolved: no phantom liability token1");
    }
}

contract StandardRebateInvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return false;
    }
}

contract DnRebateInvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return true;
    }
}

contract StandardRebateRate1100InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return false;
    }

    function normalRate() internal pure override returns (uint256) {
        return 1100;
    }
}

contract StandardRebateRate1200InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return false;
    }

    function normalRate() internal pure override returns (uint256) {
        return 1200;
    }
}

contract StandardRebateRate1500InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return false;
    }

    function normalRate() internal pure override returns (uint256) {
        return 1500;
    }
}

contract StandardRebateRate1000InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return false;
    }

    function normalRate() internal pure override returns (uint256) {
        return 1000;
    }
}

contract StandardRebateRate2000InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return false;
    }

    function normalRate() internal pure override returns (uint256) {
        return 2000;
    }
}

contract DnRebateRate1100InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return true;
    }

    function normalRate() internal pure override returns (uint256) {
        return 1100;
    }
}

contract DnRebateRate1200InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return true;
    }

    function normalRate() internal pure override returns (uint256) {
        return 1200;
    }
}

contract DnRebateRate1500InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return true;
    }

    function normalRate() internal pure override returns (uint256) {
        return 1500;
    }
}

contract DnRebateRate1000InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return true;
    }

    function normalRate() internal pure override returns (uint256) {
        return 1000;
    }
}

contract DnRebateRate2000InvariantTest is RebateInvariantBase {
    function dnMode() internal pure override returns (bool) {
        return true;
    }

    function normalRate() internal pure override returns (uint256) {
        return 2000;
    }
}

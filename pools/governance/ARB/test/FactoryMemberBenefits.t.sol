// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {CatalogueFixture} from "./Catalogue.t.sol";
import {PositionSourceMock} from "./Governance.t.sol";
import {GovernanceTypes as G} from "../src/GovernanceTypes.sol";
import {GovernanceExposureJournal} from "../src/GovernanceExposureJournal.sol";
import {GovernanceFeeRebate} from "../src/GovernanceFeeRebate.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

contract BenefitsTokenFixture is ERC20 {
    constructor(string memory symbol_) ERC20(symbol_, symbol_) {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract BenefitsTreasuryFixture {
    function recordRevenue(address token, uint256 amount) external {
        require(IERC20(token).transferFrom(msg.sender, address(this), amount));
    }
}

/// @dev Isolated position/NAV and token fixtures, not a DEX or hedge simulation.
/// Catalogue, Governor, Membership, ExposureJournal and fee escrow are real code.
contract BenefitsSourceFixture is PositionSourceMock {
    uint256 public immutable commissionRate;
    GovernanceFeeRebate public immutable rebate;
    BenefitsTokenFixture public immutable feeAsset;
    BenefitsTokenFixture public immutable otherAsset;
    BenefitsTreasuryFixture public immutable treasury;

    constructor(GovernanceExposureJournal j, address governor, uint256 normalBps) PositionSourceMock(j) {
        commissionRate = normalBps;
        feeAsset = new BenefitsTokenFixture("FEE");
        otherAsset = new BenefitsTokenFixture("OTHER");
        treasury = new BenefitsTreasuryFixture();
        rebate = new GovernanceFeeRebate(address(this), address(this), governor, address(treasury), otherAsset, feeAsset, normalBps, address(0), address(0));
    }

    function investAndRecord(address wallet, uint256 usdE8) external {
        rebate.recordFees(0, 0, 0, 0);
        this.invest(wallet, usdE8);
        rebate.setShares(wallet, balance[wallet]);
    }

    function withdrawAndRecord(address wallet, uint256 usdE8) external {
        rebate.recordFees(0, 0, 0, 0);
        this.withdraw(wallet, usdE8);
        rebate.setShares(wallet, balance[wallet]);
    }

    function collect(uint256 gross) external {
        uint256 commission = gross * commissionRate / 10_000;
        feeAsset.mint(address(this), commission);
        feeAsset.approve(address(rebate), commission);
        rebate.recordRevenue(address(feeAsset), commission);
        rebate.recordFees(0, gross, 0, commission);
    }
}

/// @notice Offline integration through an explicitly mocked external factory
/// and registry. The real post-activation Governor path must register the new
/// source; no privileged manual addSource, injected membership or DB is used.
contract FactoryMemberBenefitsTest is CatalogueFixture {
    address private constant OUTSIDER = address(0xDAD);

    function _received(G.Profile profile) internal returns (BenefitsSourceFixture next) {
        bytes32 id = keccak256(abi.encode("new factory pool", profile));
        bytes32 modelId = keccak256(abi.encode("model", profile));
        _prepareModel(modelId, profile);
        _authorize(id, modelId, 500);
        next = new BenefitsSourceFixture(journal, address(gov), 1000);
        assertFalse(journal.isSource(address(next)));
        vm.expectRevert();
        next.investAndRecord(carol, 500e8);
        factory.reserve(id, bytes32("new suite"), address(next));
        factory.activate(id, address(next), bytes32("installationhash"));
        uint256 before = journal.sourceCount();
        // This fixture exercises membership and rebates with a mock source,
        // not a deployable Treasury suite. The real-suite tests execute the
        // independent economic guard; here only that guard call is mocked.
        vm.mockCall(address(catalogue.admissionRegistry().treasuryInstallationGuard()),
            abi.encodeWithSignature("assertAuthorizedPool(address,address,address,address,address,address,address,address,bytes32)"),
            bytes(""));
        vm.prank(OUTSIDER);
        gov.finalizeApprovedInstallation(id, address(next), address(next), address(0), bytes32("UNISWAP_V3"), 1);
        assertTrue(journal.isSource(address(next)));
        assertEq(journal.sourceCount(), before + 1);
        assertTrue(gov.installationFinalized(address(next)));
        vm.expectRevert();
        gov.finalizeApprovedInstallation(id, address(next), address(next), address(0), bytes32("UNISWAP_V3"), 1);
    }

    function _qualifyFromNewSource(BenefitsSourceFixture next) internal {
        next.investAndRecord(carol, 500e8);
        assertEq(journal.walletSourceCount(carol), 1);
        assertEq(journal.walletSourceAt(carol, 0), address(next));
        assertEq(source.balance(carol), 0);
        vm.prank(OUTSIDER); members.observe(carol);
        assertFalse(members.qualified(carol));
        _advance(7 days);
        vm.prank(OUTSIDER); members.observe(carol);
        assertFalse(members.qualified(carol));
        _advance(7 days);
        vm.prank(OUTSIDER); members.observe(carol);
        assertTrue(members.qualified(carol));
        (uint256 value, bool valid,,) = journal.snapshot(carol);
        assertTrue(valid); assertEq(value, 500e8);
        // Financial qualification is not automatic admission to the college.
        assertEq(gov.memberSeat(carol), 0);
    }

    function testFactoryBenefitsExposedQualifiesWithoutAnyBootstrapPoolInvestment() public {
        _qualifyFromNewSource(_received(G.Profile.EXPOSED));
    }
    function testFactoryBenefitsDnQualifiesWithoutAnyBootstrapPoolInvestment() public {
        _qualifyFromNewSource(_received(G.Profile.DN));
    }
    function testFactoryBenefitsStableQualifiesWithoutAnyBootstrapPoolInvestment() public {
        _qualifyFromNewSource(_received(G.Profile.STABLE));
    }

    function testFactoryBenefitsAggregateOldAndNewPositionsAndTrackWithdrawal() public {
        BenefitsSourceFixture next = _received(G.Profile.STABLE);
        source.invest(carol, 200e8); next.investAndRecord(carol, 300e8);
        vm.prank(OUTSIDER); members.observe(carol);
        (uint256 value, bool valid,,) = journal.snapshot(carol);
        assertTrue(valid); assertEq(value, 500e8); assertEq(journal.walletSourceCount(carol), 2);
        next.withdrawAndRecord(carol, 300e8);
        journal.refresh(carol);
        (value, valid,,) = journal.snapshot(carol);
        assertTrue(valid); assertEq(value, 200e8);
    }

    function _rebateForExistingMember(G.Profile profile) internal {
        BenefitsSourceFixture next = _received(profile);
        next.investAndRecord(alice, 500e8);
        next.investAndRecord(OUTSIDER, 500e8);
        uint256 principal = next.nav();
        _advance(1);
        vm.prank(OUTSIDER); next.collect(100e6);
        _advance(1);
        GovernanceFeeRebate r = next.rebate();
        assertEq(r.NORMAL_BPS(), 1000); assertEq(r.MEMBER_BPS(), 800);
        (bool known, uint256 effective) = r.effectiveRate(alice, 1);
        assertTrue(known); assertEq(effective, 800);
        (known, effective) = r.effectiveRate(OUTSIDER, 1);
        assertTrue(known); assertEq(effective, 1000);
        vm.prank(OUTSIDER); r.settle(alice, 32);
        vm.prank(OUTSIDER); r.settle(OUTSIDER, 32);
        assertEq(r.claimable1(alice), 1e6);
        assertEq(r.claimable1(OUTSIDER), 0);
        assertEq(next.feeAsset().balanceOf(address(next.treasury())), 9e6);
        vm.prank(alice); members.resign();
        assertFalse(gov.isEligibleMember(alice));
        vm.prank(OUTSIDER); r.claimFor(alice);
        assertEq(next.feeAsset().balanceOf(alice), 1e6, "old funded rights survive loss of membership");
        _advance(1); next.collect(0); _advance(1); next.collect(100e6); _advance(1);
        (known, effective) = r.effectiveRate(alice, 2);
        assertTrue(known); assertEq(effective, 1000);
        r.settle(alice, 32); r.settle(OUTSIDER, 32);
        assertEq(r.claimable1(alice), 0);
        assertEq(next.nav(), principal, "rebates do not consume pooled principal");
        assertEq(next.feeAsset().balanceOf(OUTSIDER), 0, "public settlement cannot redirect a member claim");
    }

    function testFactoryBenefitsExposedRebateTracksRealMembership() public { _rebateForExistingMember(G.Profile.EXPOSED); }
    function testFactoryBenefitsDnRebateTracksRealMembership() public { _rebateForExistingMember(G.Profile.DN); }
    function testFactoryBenefitsStableRebateTracksRealMembership() public { _rebateForExistingMember(G.Profile.STABLE); }

    function testFactoryBenefitsNewApplicantAndFinancialExclusionUseRealMembership() public {
        BenefitsSourceFixture next = _received(G.Profile.EXPOSED);
        _qualifyFromNewSource(next);
        next.collect(100e6); _advance(1);
        next.rebate().settle(carol, 32);
        assertEq(next.rebate().claimable1(carol), 0);
        vm.prank(carol); uint256 application = members.submitApplication(bytes32("motivated public application"));
        members.observe(carol); members.queueAdmission(application);
        vm.prank(OUTSIDER); members.processAdmissions(32);
        assertTrue(gov.isEligibleMember(carol));
        _advance(1); next.collect(0); _advance(1); next.collect(100e6); _advance(1);
        next.rebate().settle(carol, 32);
        assertEq(next.rebate().claimable1(carol), 2e6);
        assertEq(next.rebate().totalShares(), next.totalShares());
        next.withdrawAndRecord(carol, 500e8);
        _advance(7 days - 1);
        assertTrue(gov.isEligibleMember(carol), "the full seven-day tolerance remains available");
        _advance(1);
        assertFalse(gov.isEligibleMember(carol), "new-pool withdrawals count without a DB update");
        vm.prank(OUTSIDER); members.observe(carol);
        vm.prank(OUTSIDER); next.rebate().claimFor(carol);
        assertEq(next.feeAsset().balanceOf(carol), 2e6, "exclusion preserves previously funded rights");
        next.investAndRecord(carol, 500e8);
        assertFalse(gov.isEligibleMember(carol), "a new deposit does not bypass readmission");
        _advance(1); next.collect(0); _advance(1); next.collect(100e6); _advance(1);
        (bool known, uint256 effective) = next.rebate().effectiveRate(carol, next.rebate().lotCount());
        assertTrue(known); assertEq(effective, 1000);
        next.rebate().settle(carol, 32);
        assertEq(next.rebate().claimable1(carol), 0);
    }
}

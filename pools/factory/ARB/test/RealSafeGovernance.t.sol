// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard}from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";

import {ObjectivePoolSafety} from "liquidhub-governance/ObjectivePoolSafety.sol";
import {LPPrincipalWitness} from "liquidhub-governance/LPPrincipalWitness.sol";
import {IObjectivePoolSafety} from "liquidhub-governance/interfaces/IObjectivePoolSafety.sol";
import {
    Test,
    TechnicalGovernance,
    GovernanceMembership,
    GovernanceExposureJournal,
    PoolCatalogue,
    LiquidHubVaultRegistry,
    DepositorVoting,
    BootstrapQualificationFixture,
    ApprovedPoolFactory,
    IGovernanceExposureJournal,
    IGovernanceLifecycleRegistry,
    IPoolCatalogue,
    IGovernanceBountyRecipient
} from "./NativeFactoryFixture.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";

interface IDeployedSafeFactory {
    function createProxyWithNonce(address singleton, bytes calldata initializer, uint256 saltNonce)
        external
        returns (address proxy);
}

interface IDeployedSafe {
    function setup(
        address[] calldata owners,
        uint256 threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    ) external;
    function getTransactionHash(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 transactionNonce
    ) external view returns (bytes32);
    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes calldata signatures
    ) external payable returns (bool success);
    function VERSION() external view returns (string memory);
    function masterCopy() external view returns (address);
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
    function nonce() external view returns (uint256);
}

/// @notice Local fork proof against the actual Safe1.3.0 factory and singleton
/// deployed on Arbitrum. These contracts are never mocked or etched. The sole
/// synthetic input is a labelled bootstrap qualification source; this test does
/// not claim to prove fourteen days of real portfolio history or pool economics.
contract RealSafeGovernanceForkTest is Test {
    address private constant SAFE_FACTORY = 0xa6B71E26C5e0845f74c812102Ca7114b6a896AB2;
    address private constant SAFE_SINGLETON = 0xd9Db270c1B5E3Bd161E8c8503c55cEABeE709552;
    address private constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address private constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    uint256 private constant OWNER_KEY_A = 0xA11001;
    uint256 private constant OWNER_KEY_B = 0xA11002;
    uint256 private constant OWNER_KEY_C = 0xA11003;
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);
    address private constant FOUNDER_VOTING_WALLET = address(0xF001);
    IDeployedSafe private safe;
    TechnicalGovernance private gov;
    GovernanceMembership private members;
    GovernanceExposureJournal private journal;
    BootstrapQualificationFixture private source;
    PoolCatalogue private catalogue;

    function setUp() public {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "Safe fork requires AUDIT_FORK_RPC");
            vm.skip(true);
        }
        vm.createSelectFork(rpc, 501800198);
        vm.setEvmVersion("cancun");
        assertEq(SAFE_FACTORY.codehash, 0x337d7f54be11b6ed55fef7b667ea5488db53db8320a05d1146aa4bd169a39a9b);
        assertEq(SAFE_SINGLETON.codehash, 0xbba688fbdb21ad2bb58bc320638b43d94e7d100f6f3ebaab0a4e4de6304b1c2e);
        address[] memory owners = new address[](3);
        owners[0] = vm.addr(OWNER_KEY_A);
        owners[1] = vm.addr(OWNER_KEY_B);
        owners[2] = vm.addr(OWNER_KEY_C);
        safe = IDeployedSafe(
            IDeployedSafeFactory(SAFE_FACTORY)
                .createProxyWithNonce(
                    SAFE_SINGLETON,
                    abi.encodeCall(
                        IDeployedSafe.setup,
                        (owners, 2, address(0), bytes(""), address(0), address(0), 0, payable(address(0)))
                    ),
                    20261022
                )
        );
        assertEq(safe.VERSION(), "1.3.0");
        assertEq(safe.masterCopy(), SAFE_SINGLETON);
        assertEq(safe.getThreshold(), 2);
        assertEq(safe.getOwners().length, 3);
        uint256 forkTimestamp = vm.getBlockTimestamp();
        vm.warp(forkTimestamp - 14 days);
        journal = new GovernanceExposureJournal(address(this));
        catalogue = new PoolCatalogue(address(safe), address(this),new GovernanceTreasuryInstallationGuard());
        members = new GovernanceMembership(FOUNDER_VOTING_WALLET, address(safe), address(this), IGovernanceExposureJournal(address(journal)));
        address[] memory nominees = new address[](2);
        nominees[0] = ALICE;
        nominees[1] = BOB;
        gov = new TechnicalGovernance(
            address(safe),
            address(this),
            IGovernanceExposureJournal(address(journal)),
            IPoolCatalogue(address(catalogue)),
            members,
            nominees
        );
        members.configureGovernance(address(gov));
        catalogue.configureGovernance(address(gov));
        journal.configureCatalogue(IPoolCatalogue(address(catalogue)));
        LiquidHubVaultRegistry registry = new LiquidHubVaultRegistry(address(this));
        registry.transferOwnership(address(gov));
        vm.prank(address(gov));
        registry.acceptOwnership();
        DepositorVoting voting = new DepositorVoting(address(registry));
        gov.configureSafetyVerifier(IObjectivePoolSafety(address(new ObjectivePoolSafety(address(gov),new LPPrincipalWitness()))));
        gov.configureProtocol(
            IGovernanceLifecycleRegistry(address(registry)), address(voting), IGovernanceBountyRecipient(address(0))
        );
        source =
            new BootstrapQualificationFixture(WETH, USDC, address(gov), address(registry), address(voting), journal);
        gov.registerBootstrapVault(
            address(source),
            address(source),
            address(0),
            bytes32("SAFE_QUALIFICATION_FIXTURE"),
            0,
            bytes32("UNISWAP_V3"),
            1
        );
        source.invest(ALICE, 600e8);
        source.invest(BOB, 600e8);
        for (uint256 i; i < 3; ++i) {
            if (i != 0) _advance(7 days);
            members.observe(ALICE);
            members.observe(BOB);
        }
        vm.prank(ALICE);
        gov.claimBootstrapSeat();
        vm.prank(BOB);
        gov.claimBootstrapSeat();
        journal.sealInstallation();
        catalogue.sealInstallation();
        gov.sealInstallation();
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _advance(uint256 seconds_) private {
        vm.warp(vm.getBlockTimestamp() + seconds_);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _signature(uint256 key, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _safeCall(address target, bytes memory data, bool enoughSignatures) private returns (bool) {
        return _safeCall(target, data, enoughSignatures, bytes(""));
    }

    function _safeCall(address target, bytes memory data, bool enoughSignatures, bytes memory expectedRevert)
        private
        returns (bool)
    {
        bytes32 digest = safe.getTransactionHash(target, 0, data, 0, 0, 0, 0, address(0), address(0), safe.nonce());
        bytes memory signatures = _signature(OWNER_KEY_A, digest);
        if (enoughSignatures) {
            bytes memory second = _signature(OWNER_KEY_B, digest);
            signatures = vm.addr(OWNER_KEY_A) < vm.addr(OWNER_KEY_B)
                ? bytes.concat(signatures, second)
                : bytes.concat(second, signatures);
        }
        // Set the expectation only after hash/nonce reads: it must observe the
        // actual execTransaction, never a preceding successful Safe view call.
        if (expectedRevert.length != 0) vm.expectRevert(expectedRevert);
        return safe.execTransaction(target, 0, data, 0, 0, 0, 0, address(0), payable(address(0)), signatures);
    }

    function _open(uint256 salt) private returns (uint256 id) {
        uint256 next = gov.nextTechnicalOpening(2);
        if (next > vm.getBlockTimestamp()) _advance(next - vm.getBlockTimestamp());
        vm.prank(ALICE);
        id = gov.propose(G.Action.Orientation, abi.encode(bytes32(salt)), keccak256(abi.encode(salt)));
        vm.prank(BOB);
        gov.support(id);
        assertEq(gov.openNextTechnical(), id);
    }

    function _outsidersAdopt(uint256 id) private {
        vm.prank(ALICE);
        gov.castVote(id, 1);
        vm.prank(BOB);
        gov.castVote(id, 1);
        vm.warp(gov.proposal(id).end);
        vm.roll(vm.getBlockNumber() + 1);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
        _advance(48 hours);
        vm.prank(address(0xC011EC7));
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
    }

    function testFounderWalletVotesAndRealSafeCannotVoteOrVetoExternalMajority() public {
        assertEq(gov.founder(), address(safe));
        assertEq(gov.memberSeat(address(safe)), 0);
        assertEq(gov.memberSeat(FOUNDER_VOTING_WALLET), 1);
        assertEq(gov.activeMemberCount(), 3);
        uint256 id = _open(1);
        bytes memory vote = abi.encodeCall(gov.castVote, (id, uint8(2)));
        _safeCall(address(gov), vote, false, bytes("GS020"));
        assertEq(safe.nonce(), 0);
        _safeCall(address(gov), vote, true, bytes("GS013"));
        assertEq(safe.nonce(), 0);
        vm.prank(FOUNDER_VOTING_WALLET);
        gov.castVote(id, 2);
        assertEq(gov.proposal(id).no, 1);
        vm.prank(FOUNDER_VOTING_WALLET);
        vm.expectRevert();
        gov.castVote(id, 2);
        assertEq(gov.proposal(id).no, 1);
        // Owners never acquire additional seats simply by controlling the Safe.
        assertEq(gov.memberSeat(vm.addr(OWNER_KEY_A)), 0);
        assertEq(gov.memberSeat(vm.addr(OWNER_KEY_B)), 0);
        assertEq(gov.memberSeat(vm.addr(OWNER_KEY_C)), 0);
        _outsidersAdopt(id);
        assertEq(gov.proposal(id).yes, 2);
        assertEq(gov.proposal(id).no, 1);
    }

    function testFounderVotingWalletExemptFromFinancialAndAttendanceExclusion() public {
        assertEq(source.balances(FOUNDER_VOTING_WALLET), 0);
        assertTrue(members.financialExempt(1));
        for (uint256 i; i < 5; ++i) {
            _outsidersAdopt(_open(i + 10));
        }
        assertEq(gov.missedVotesForSeat(1), 0);
        assertFalse(members.observe(FOUNDER_VOTING_WALLET));
        assertTrue(gov.isEligibleMember(FOUNDER_VOTING_WALLET));
        assertEq(gov.memberSeat(FOUNDER_VOTING_WALLET), 1);
        assertEq(gov.memberSeat(address(safe)), 0);
        assertEq(gov.activeMemberCount(), 3);
        vm.prank(FOUNDER_VOTING_WALLET);
        vm.expectRevert(GovernanceMembership.InvalidSeat.selector);
        members.resign();
        assertTrue(gov.isEligibleMember(FOUNDER_VOTING_WALLET));
    }

    function testRealSafeCanRotateItsOwnVotingWalletWithoutGainingAVote() public {
        address replacement = address(0xF002);
        bytes memory rotation = abi.encodeCall(members.rotateFounderWallet, (replacement));
        vm.prank(FOUNDER_VOTING_WALLET);
        vm.expectRevert(GovernanceMembership.FounderSafeOnly.selector);
        members.rotateFounderWallet(replacement);
        _safeCall(address(members), rotation, false, bytes("GS020"));
        assertEq(gov.memberSeat(FOUNDER_VOTING_WALLET), 1);
        assertTrue(_safeCall(address(members), rotation, true));
        assertEq(gov.memberSeat(FOUNDER_VOTING_WALLET), 0);
        assertEq(gov.memberSeat(replacement), 1);
        assertEq(gov.memberSeat(address(safe)), 0);
        assertEq(members.seatCount(), 3);
    }

    function testRealSafeTogglesAddressBallotsOnlyAtEligibleThreshold() public {
        bytes memory enable = abi.encodeCall(catalogue.setDependencyVoting, (true));
        bytes memory disable = abi.encodeCall(catalogue.setDependencyVoting, (false));
        assertEq(catalogue.dependencyVotingEpoch(), 0);
        _safeCall(address(catalogue), enable, true, bytes("GS013")); // Only three eligible seats.
        uint256[98] memory applications;
        for (uint256 i; i < applications.length; ++i) {
            address candidate = address(uint160(0xA0000 + i));
            source.invest(candidate, 600e8);
            members.observe(candidate);
            vm.prank(candidate);
            applications[i] = members.submitApplication(keccak256(abi.encode(candidate)));
        }
        for (uint256 observation; observation < 2; ++observation) {
            _advance(7 days);
            members.observe(ALICE);
            members.observe(BOB);
            for (uint256 i; i < applications.length; ++i) members.observe(address(uint160(0xA0000 + i)));
        }
        for (uint256 i; i < applications.length - 1; ++i) {
            members.queueAdmission(applications[i]);
            members.openAdmission(applications[i]);
        }
        assertEq(gov.activeMemberCount(), 100);
        assertTrue(members.hasBindingElectorate());
        assertEq(catalogue.dependencyVotingEpoch(), 0);
        _safeCall(address(catalogue), enable, false, bytes("GS020"));
        assertTrue(_safeCall(address(catalogue), enable, true));
        assertEq(catalogue.dependencyVotingEpoch(), 1);
        assertTrue(_safeCall(address(catalogue), disable, true));
        assertEq(catalogue.dependencyVotingEpoch(), 2);

        // Leave one early vacancy and admit the already qualified replacement.
        uint256 departed = gov.memberSeat(BOB);
        vm.prank(BOB); members.resign();
        members.queueAdmission(applications[97]);
        members.openAdmission(applications[97]);
        assertEq(gov.activeMemberCount(),100);
        assertTrue(members.hasBindingElectorate());
        _safeCall(address(catalogue),enable,true,bytes("GS013"));

        uint256[100] memory ids;
        uint256 used;
        for (uint256 i=1; i<=101; ++i) if (i!=departed) ids[used++]=i;
        bytes memory witnessed=abi.encodeCall(catalogue.enableDependencyVotingWithSeats,(ids));
        _safeCall(address(catalogue),witnessed,false,bytes("GS020"));
        assertTrue(_safeCall(address(catalogue),witnessed,true));
        vm.prank(ALICE); members.resign();
        assertTrue(_safeCall(address(catalogue),disable,true));
        assertEq(catalogue.dependencyVotingEpoch(),4);
    }

    function testRealSafeAloneCanPublishFactoryWithoutCollegeVote() public {
        ApprovedPoolFactory received = new ApprovedPoolFactory(address(gov), address(safe), IPoolCatalogue(address(catalogue)));
        bytes memory publication = abi.encodeCall(catalogue.publishFactory, (address(received)));
        vm.prank(ALICE);
        vm.expectRevert();
        catalogue.publishFactory(address(received));
        vm.prank(address(gov));
        vm.expectRevert();
        catalogue.publishFactory(address(received));
        _safeCall(address(catalogue), publication, false, bytes("GS020"));
        assertTrue(_safeCall(address(catalogue), publication, true));
        (,, bool published, bool admitted, bool retired) = catalogue.factories(address(received));
        assertTrue(published && admitted && !retired);
        assertEq(gov.proposalCount(), 0);
    }
}

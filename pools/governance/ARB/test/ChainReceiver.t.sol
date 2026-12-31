// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {GovernanceChainGateway} from "../src/GovernanceChainGateway.sol";
import {
    GovernanceChainReceiver, GovernanceCCIPMessage, IGovernanceCCIPReceiver, IGovernanceCCIPReceiverV2
} from "../src/GovernanceChainReceiver.sol";

contract CCIPRouterFixture {
    uint64 public sentSelector;
    bytes public sentData;
    uint256 public sentFee;
    bool public supported = true;

    function isChainSupported(uint64) external view returns (bool) { return supported; }
    function setSupported(bool enabled) external { supported = enabled; }
    function getFee(uint64, GovernanceCCIPMessage.Outbound calldata) external pure returns (uint256) {
        return 0.001 ether;
    }
    function ccipSend(uint64 selector, GovernanceCCIPMessage.Outbound calldata message)
        external payable returns (bytes32)
    {
        sentSelector = selector;
        sentData = message.data;
        sentFee = msg.value;
        return keccak256(abi.encode(selector, message.data));
    }
    function deliver(address receiver, GovernanceCCIPMessage.Inbound memory message) external {
        IGovernanceCCIPReceiver(receiver).ccipReceive(message);
    }
}

contract ReceiverGatewayFixture {
    bytes32 public lastReceipt;
    bytes32 public lastSafety;
    bytes32 public lastStarted;

    function dispatch(address receiver, bytes calldata envelope) external payable {
        GovernanceChainReceiver(receiver).dispatch{value: msg.value}(envelope, msg.sender);
    }
    function deliverReceipt(bytes32 digest, GovernanceChainGateway.Receipt calldata, bytes calldata) external {
        lastReceipt = digest;
    }
    function reportRemoteSafety(bytes32 poolId, uint64, bytes32, bytes calldata) external {
        lastSafety = poolId;
    }
    function markCompanyRemotePoolStarted(bytes32 poolId, bytes calldata) external {
        lastStarted = poolId;
    }
}

contract ChainReceiverTest is Test {
    uint64 private constant BASE_SELECTOR = 15971525489660198786;
    address private constant BASE_ENDPOINT = address(0xBEEF);
    address private constant BASE_INCIDENT_EMITTER = address(0xCAFE);
    ReceiverGatewayFixture private gateway;
    CCIPRouterFixture private router;
    GovernanceChainReceiver private receiver;

    function setUp() public {
        vm.chainId(42161);
        gateway = new ReceiverGatewayFixture();
        CCIPRouterFixture implementation = new CCIPRouterFixture();
        address officialRouter = 0x141fa059441E0ca23ce184B6A78bafD2A517DdE8;
        vm.etch(officialRouter, address(implementation).code);
        router = CCIPRouterFixture(officialRouter);
        router.setSupported(true);
        receiver = new GovernanceChainReceiver(
            address(gateway), address(router), 8453, BASE_SELECTOR, BASE_ENDPOINT, BASE_INCIDENT_EMITTER
        );
    }

    function _message(bytes32 id, uint8 kind, bytes32 subject, bytes32 value, uint64 revision, uint8 reason)
        private pure returns (GovernanceCCIPMessage.Inbound memory message)
    {
        message.messageId = id;
        message.sourceChainSelector = BASE_SELECTOR;
        message.sender = abi.encode(kind == 2 || kind == 6 ? BASE_INCIDENT_EMITTER : BASE_ENDPOINT);
        message.data = abi.encode(kind, subject, value, revision, reason, uint256(8453));
        message.destTokenAmounts = new GovernanceCCIPMessage.TokenAmount[](0);
    }

    function testRouterSourceSenderAndTokenChecks() public {
        GovernanceCCIPMessage.Inbound memory m = _message(bytes32("one"), 0, bytes32("digest"), bytes32("receipt"), 0, 0);
        vm.expectRevert(); receiver.ccipReceive(m);
        m.sourceChainSelector++;
        vm.expectRevert(); router.deliver(address(receiver), m);
        m.sourceChainSelector = BASE_SELECTOR;
        m.sender = abi.encode(address(0xBAD));
        vm.expectRevert(); router.deliver(address(receiver), m);
        m.sender = abi.encode(BASE_ENDPOINT);
        m.destTokenAmounts = new GovernanceCCIPMessage.TokenAmount[](1);
        vm.expectRevert(); router.deliver(address(receiver), m);
        m.destTokenAmounts = new GovernanceCCIPMessage.TokenAmount[](0);
        router.deliver(address(receiver), m);
        vm.expectRevert(); router.deliver(address(receiver), m);
    }

    function testCommandAndIncidentSenderAuthoritiesAreDistinct() public {
        assertEq(receiver.remoteEndpoint(), BASE_ENDPOINT);
        assertEq(receiver.remoteIncidentEmitter(), BASE_INCIDENT_EMITTER);
        vm.expectRevert();
        new GovernanceChainReceiver(address(gateway), address(router), 8453, BASE_SELECTOR,
            BASE_ENDPOINT, address(0));
        GovernanceCCIPMessage.Inbound memory command =
            _message(bytes32("command"), 0, bytes32("digest"), bytes32("receipt"), 0, 0);
        command.sender = abi.encode(BASE_INCIDENT_EMITTER);
        vm.expectRevert(); router.deliver(address(receiver), command);
        command.sender = abi.encode(BASE_ENDPOINT);
        router.deliver(address(receiver), command);

        GovernanceCCIPMessage.Inbound memory incident =
            _message(bytes32("incident"), 2, bytes32("pool"), bytes32("fault"), uint64(block.timestamp), 2);
        incident.sender = abi.encode(BASE_ENDPOINT);
        vm.expectRevert(); router.deliver(address(receiver), incident);
        incident.sender = abi.encode(BASE_INCIDENT_EMITTER);
        router.deliver(address(receiver), incident);
        assertTrue(receiver.verifyObjectiveIncident(bytes32("pool"), 2, bytes32("fault")));
        assertEq(receiver.currentObjectiveIncident(bytes32("pool"), 2), bytes32("fault"));

        GovernanceCCIPMessage.Inbound memory cleared =
            _message(bytes32("clear"), 6, bytes32("pool"), bytes32("fault"), uint64(block.timestamp + 1), 2);
        vm.warp(block.timestamp + 1);
        cleared.sender = abi.encode(BASE_ENDPOINT);
        vm.expectRevert(); router.deliver(address(receiver), cleared);
        cleared.sender = abi.encode(BASE_INCIDENT_EMITTER);
        router.deliver(address(receiver), cleared);
        assertFalse(receiver.verifyObjectiveIncident(bytes32("pool"), 2, bytes32("fault")));
        assertEq(receiver.currentObjectiveIncident(bytes32("pool"), 2), bytes32(0));
    }

    function testTypedProofsCannotCrossPurposeAndPublicRelayWorks() public {
        bytes32 digest = bytes32("digest");
        bytes32 hash = bytes32("receipt");
        bytes32 poolId = bytes32("pool");
        bytes32 id = bytes32("receipt-message");
        router.deliver(address(receiver), _message(id, 0, digest, hash, 0, 0));
        assertTrue(receiver.verifyReceipt(digest, hash, abi.encode(id)));
        assertFalse(receiver.verifyReceipt(poolId, hash, abi.encode(id)));
        assertFalse(receiver.verifySafety(digest, 0, hash, abi.encode(id)));
        assertFalse(receiver.verifyPoolRecovery(poolId, hash, abi.encode(id)));
        assertFalse(receiver.verifyInstallationRecovery(digest, hash, abi.encode(id)));
        GovernanceChainGateway.Receipt memory receipt = GovernanceChainGateway.Receipt(0, address(1), 0, 0, 0, 0);
        receiver.applyReceipt(digest, receipt, abi.encode(id));
        assertEq(gateway.lastReceipt(), digest);
        bytes32 safetyId = bytes32("safety-message");
        router.deliver(address(receiver), _message(safetyId, 1, poolId, bytes32("evidence"), 3, 0));
        assertTrue(receiver.verifySafety(poolId, 3, bytes32("evidence"), abi.encode(safetyId)));
        receiver.applySafety(poolId, 3, bytes32("evidence"), abi.encode(safetyId));
        assertEq(gateway.lastSafety(), poolId);
        bytes32 incidentId = bytes32("incident-message");
        router.deliver(address(receiver), _message(incidentId, 2, poolId, bytes32("fault"), 0, 1));
        assertTrue(receiver.verifyObjectiveIncident(poolId, 1, bytes32("fault")));
        assertFalse(receiver.verifyObjectiveIncident(poolId, 2, bytes32("fault")));
        bytes32 recoveryId = bytes32("recovery-message");
        router.deliver(address(receiver), _message(recoveryId, 4, poolId, bytes32("state"), 0, 0));
        assertTrue(receiver.verifyReceiverRecovery(0,poolId,bytes32("state"),address(0xBEEF),abi.encode(recoveryId)));
        assertFalse(receiver.verifyReceiverRecovery(1,poolId,bytes32("state"),address(0xBEEF),abi.encode(recoveryId)));
        assertFalse(receiver.verifyReceiverRecovery(0,poolId,bytes32("state"),address(0),abi.encode(recoveryId)));
        assertTrue(receiver.verifyPoolRecovery(poolId, bytes32("state"), abi.encode(recoveryId)));
        assertFalse(receiver.verifyPoolRecovery(poolId, bytes32("changed"), abi.encode(recoveryId)));
        bytes32 installRecoveryId = bytes32("installation-recovery-message");
        router.deliver(address(receiver), _message(installRecoveryId, 5, digest, bytes32("install-state"), 0, 0));
        assertTrue(receiver.verifyReceiverRecovery(1,digest,bytes32("install-state"),address(0xBEEF),abi.encode(installRecoveryId)));
        assertTrue(receiver.verifyInstallationRecovery(digest, bytes32("install-state"), abi.encode(installRecoveryId)));
        assertFalse(receiver.verifyPoolRecovery(digest, bytes32("install-state"), abi.encode(installRecoveryId)));
    }

    function testReversibleIncidentsExpireAndSourceClearanceCannotBeReplayed() public {
        bytes32 poolId = bytes32("pool");
        bytes32 fault = bytes32("hedge-stalled");
        uint64 observed = uint64(block.timestamp);
        router.deliver(address(receiver), _message(bytes32("incident-a"), 2, poolId, fault, observed, 2));
        assertTrue(receiver.verifyObjectiveIncident(poolId, 2, fault));
        assertEq(receiver.currentObjectiveIncident(poolId, 2), fault);
        vm.warp(vm.getBlockTimestamp() + 6 hours + 1);
        assertFalse(receiver.verifyObjectiveIncident(poolId, 2, fault));
        assertEq(receiver.currentObjectiveIncident(poolId, 2), bytes32(0));
        assertFalse(receiver.verifyObjectiveClearance(poolId,2,fault));
        vm.expectRevert();
        router.deliver(address(receiver), _message(bytes32("late-replay"), 2, poolId, fault, observed, 2));

        uint64 refreshed = uint64(vm.getBlockTimestamp());
        router.deliver(address(receiver), _message(bytes32("incident-b"), 2, poolId, fault, refreshed, 2));
        assertTrue(receiver.verifyObjectiveIncident(poolId, 2, fault));
        vm.warp(uint256(refreshed) + 1);
        router.deliver(address(receiver), _message(bytes32("clear"), 6, poolId, fault, uint64(vm.getBlockTimestamp()), 2));
        assertTrue(receiver.verifyObjectiveClearance(poolId,2,fault));
        assertFalse(receiver.verifyObjectiveIncident(poolId, 2, fault));
        vm.expectRevert();
        router.deliver(address(receiver), _message(bytes32("out-of-order"), 2, poolId, fault, refreshed, 2));
        assertFalse(receiver.verifyObjectiveIncident(poolId, 2, fault));
    }

    function testCCIPRecurrenceRequiresExactRecoveryThenFreshDistinctEvidence() public {
        bytes32 pool = bytes32("pool");
        bytes32 previous = bytes32("first");
        bytes32 current = bytes32("second");
        uint64 start = uint64(vm.getBlockTimestamp());
        router.deliver(address(receiver), _message("first proof", 2, pool, previous, start, 2));
        vm.warp(uint256(start) + 10 days + 3);
        uint64 recovery = start + 10 days + 1;
        assertFalse(receiver.verifiedRecurrence(pool, 2, previous, current, start));
        router.deliver(address(receiver), _message("clear", 6, pool, previous, recovery, 2));
        router.deliver(address(receiver), _message("second proof", 2, pool, current, recovery + 1, 2));
        assertTrue(receiver.verifiedRecurrence(pool, 2, previous, current, start));
        assertFalse(receiver.verifiedRecurrence(pool, 2, previous, current, recovery));
        assertFalse(receiver.verifiedRecurrence(pool, 2, previous, previous, start));
        assertFalse(receiver.verifiedRecurrence(pool, 3, previous, current, start));
        assertFalse(receiver.verifiedRecurrence("other", 2, previous, current, start));
        vm.warp(uint256(recovery) + 6 hours + 2);
        assertFalse(receiver.verifiedRecurrence(pool, 2, previous, current, start));
    }

    function testCCIPRecurrenceRejectsOverlappingEvidenceEvenAfterRefresh() public {
        bytes32 pool = bytes32("pool");
        uint64 start = uint64(vm.getBlockTimestamp());
        vm.warp(uint256(start) + 4);
        router.deliver(address(receiver), _message("first proof", 2, pool, "first", start, 2));
        router.deliver(address(receiver), _message("second proof", 2, pool, "second", start + 1, 2));
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "second", start));
        router.deliver(address(receiver), _message("recovery", 6, pool, "first", start + 2, 2));
        router.deliver(address(receiver), _message("refresh", 2, pool, "second", start + 3, 2));
        assertTrue(receiver.verifyObjectiveIncident(pool, 2, "second"));
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "second", start));
    }

    function testHistoricalPrincipalIncidentIsNotExpiredByReversiblePolicy() public {
        bytes32 poolId = bytes32("pool");
        bytes32 evidence = bytes32("principal-drain");
        router.deliver(address(receiver), _message(bytes32("principal"), 2, poolId, evidence, 0, 1));
        vm.warp(block.timestamp + 365 days);
        assertTrue(receiver.verifyObjectiveIncident(poolId, 1, evidence));
        assertEq(receiver.currentObjectiveIncident(poolId, 1), evidence);
        vm.expectRevert();
        router.deliver(address(receiver), _message(bytes32("bad-clear"), 6, poolId, evidence, uint64(block.timestamp), 1));
        router.deliver(address(receiver), _message("new", 2, poolId, "other", uint64(vm.getBlockTimestamp()), 1));
        assertFalse(receiver.verifiedRecurrence(poolId, 1, evidence, "other", 0));
    }

    function testReversiblePrincipalSecurityIncidentExpiresAndCanBeCleared() public {
        bytes32 poolId = bytes32("pool");
        bytes32 evidence = bytes32("code-drift");
        uint64 observed = uint64(block.timestamp);
        router.deliver(address(receiver), _message(bytes32("fault"), 2, poolId, evidence, observed, 1));
        assertTrue(receiver.verifyObjectiveIncident(poolId, 1, evidence));
        assertEq(receiver.currentObjectiveIncident(poolId, 1), evidence);
        vm.warp(vm.getBlockTimestamp() + 1);
        router.deliver(address(receiver), _message(bytes32("recovered"), 6, poolId, evidence, uint64(vm.getBlockTimestamp()), 1));
        assertFalse(receiver.verifyObjectiveIncident(poolId, 1, evidence));
        assertEq(receiver.currentObjectiveIncident(poolId, 1), bytes32(0));
        vm.expectRevert();
        router.deliver(address(receiver), _message(bytes32("stale"), 2, poolId, evidence, observed, 1));
        vm.warp(vm.getBlockTimestamp() + 1);
        router.deliver(address(receiver), _message(bytes32("new"), 2, poolId, evidence, uint64(vm.getBlockTimestamp()), 1));
        vm.warp(vm.getBlockTimestamp() + 6 hours + 1);
        assertFalse(receiver.verifyObjectiveIncident(poolId, 1, evidence));
    }

    function testReversibleProofNeedsFreshSourceMessagesThroughVoteAndExecutionDelay() public {
        bytes32 poolId = bytes32("pool");
        bytes32 fault = bytes32("commissions-stalled");
        for (uint256 step; step < 10 days / 4 hours; ++step) {
            uint64 observed = uint64(vm.getBlockTimestamp());
            router.deliver(address(receiver), _message(bytes32(step + 1), 2, poolId, fault, observed, 3));
            assertTrue(receiver.verifyObjectiveIncident(poolId, 3, fault));
            vm.warp(vm.getBlockTimestamp() + 4 hours);
        }
        assertTrue(receiver.verifyObjectiveIncident(poolId, 3, fault));
        vm.warp(vm.getBlockTimestamp() + 2 hours + 1);
        assertFalse(receiver.verifyObjectiveIncident(poolId, 3, fault));
    }

    function testDispatchQuotesExactFeeAndUsesBaseSelector() public {
        bytes memory envelope = abi.encode(bytes32("command"));
        assertEq(receiver.quoteDispatch(envelope), 0.001 ether);
        vm.expectRevert(); receiver.dispatch{value: 0.001 ether}(envelope, address(this));
        vm.expectRevert(); gateway.dispatch{value: 0.002 ether}(address(receiver), envelope);
        gateway.dispatch{value: 0.001 ether}(address(receiver), envelope);
        assertEq(router.sentSelector(), BASE_SELECTOR);
        assertEq(router.sentData(), envelope);
        assertEq(router.sentFee(), 0.001 ether);
        router.setSupported(false);
        vm.expectRevert(); receiver.quoteDispatch(envelope);
    }

    function testSupportsCcipV2AndFullFinality() public view {
        assertTrue(receiver.supportsInterface(type(IGovernanceCCIPReceiver).interfaceId));
        assertTrue(receiver.supportsInterface(type(IGovernanceCCIPReceiverV2).interfaceId));
        (,,, bytes4 finality) = receiver.getCCVsAndFinalityConfig(BASE_SELECTOR, "");
        assertEq(finality, bytes4(0));
    }

    function testAnotherEvmChainCanBindItsOwnSelectorAndEndpoint() public {
        uint64 ethereumSelector = 5009297550715157269;
        address ethereumEndpoint = address(0xE771);
        GovernanceChainReceiver ethereumReceiver =
            new GovernanceChainReceiver(address(gateway), address(router), 1, ethereumSelector,
                ethereumEndpoint, address(0xE772));
        assertEq(ethereumReceiver.remoteChainId(), 1);
        assertEq(ethereumReceiver.remoteSelector(), ethereumSelector);

        bytes32 messageId = bytes32("ethereum-message");
        bytes32 digest = bytes32("ethereum-digest");
        bytes32 receipt = bytes32("ethereum-receipt");
        GovernanceCCIPMessage.Inbound memory message = _message(messageId, 0, digest, receipt, 0, 0);
        message.sourceChainSelector = ethereumSelector;
        message.sender = abi.encode(ethereumEndpoint);
        message.data = abi.encode(uint8(0), digest, receipt, uint64(0), uint8(0), uint256(1));
        router.deliver(address(ethereumReceiver), message);
        assertTrue(ethereumReceiver.verifyReceipt(digest, receipt, abi.encode(messageId)));
        vm.expectRevert();
        router.deliver(address(receiver), message);

        message.messageId = bytes32("wrong-source");
        message.sourceChainSelector = BASE_SELECTOR;
        vm.expectRevert();
        router.deliver(address(ethereumReceiver), message);

        gateway.dispatch{value: 0.001 ether}(address(ethereumReceiver), abi.encode(bytes32("future-command")));
        assertEq(router.sentSelector(), ethereumSelector);
    }
}

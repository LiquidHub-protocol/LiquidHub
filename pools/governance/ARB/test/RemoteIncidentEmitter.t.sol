// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {GovernanceRemoteIncidentEmitter} from "../src/GovernanceRemoteIncidentEmitter.sol";
import {GovernanceChainReceiver, GovernanceCCIPMessage} from "../src/GovernanceChainReceiver.sol";

contract RemoteSafetyFixture {
    uint16 public constant interfaceVersion = 1;
    bool public active = true;
    bool public healthy = true;
    bool public principal;
    function set(bool active_, bool healthy_) external { active = active_; healthy = healthy_; }
    function setPrincipal(bool principal_) external { principal = principal_; }
    function isPrincipalDrain(address, bytes32) external view returns (bool) { return principal; }
    function assertEvidence(address vault, uint8 reason, bytes32 evidence) external view {
        require(vault.code.length != 0 && reason <= 3 && evidence != 0 && active, "not proven");
    }
    function assertCleared(address vault, uint8 reason, bytes32 evidence) external view {
        require(vault.code.length != 0 && reason >= 1 && reason <= 3 && evidence != 0 && !active && healthy,
            "not positively cleared");
    }
}

contract RemoteRouterFixture {
    uint64 public selector;
    bytes public data;
    bytes public receiver;
    bytes public extraArgs;
    uint256 public fee;
    function isChainSupported(uint64) external pure returns (bool) { return true; }
    function getFee(uint64, GovernanceCCIPMessage.Outbound calldata) external pure returns (uint256) { return 0.001 ether; }
    function ccipSend(uint64 selector_, GovernanceCCIPMessage.Outbound calldata message)
        external payable returns (bytes32)
    {
        selector = selector_; data = message.data; receiver = message.receiver;
        extraArgs = message.extraArgs; fee = msg.value;
        return keccak256(abi.encode(selector_, message.data));
    }
    function deliver(address destination, GovernanceCCIPMessage.Inbound memory message) external {
        GovernanceChainReceiver(destination).ccipReceive(message);
    }
}

contract RemoteIncidentEmitterTest is Test {
    uint64 private constant BASE_SELECTOR = 15971525489660198786;
    uint64 private constant ARBITRUM_SELECTOR = 4949039107694359620;
    address private constant BASE_ROUTER = 0x881e3A65B4d4a04dD529061dd0071cf975F58bCD;
    address private constant ARB_ROUTER = 0x141fa059441E0ca23ce184B6A78bafD2A517DdE8;
    address private safe;
    address private vault;
    RemoteSafetyFixture private safety;
    GovernanceRemoteIncidentEmitter private emitter;
    GovernanceChainReceiver private destination;
    RemoteRouterFixture private baseRouter;
    RemoteRouterFixture private arbRouter;
    bytes32 private constant INSTANCE = bytes32("instance");
    bytes32 private constant EVIDENCE = bytes32("verified incident");

    function setUp() public {
        vm.warp(100 days);
        vm.chainId(8453);
        RemoteRouterFixture implementation = new RemoteRouterFixture();
        vm.etch(BASE_ROUTER, address(implementation).code);
        baseRouter = RemoteRouterFixture(BASE_ROUTER);
        safe = address(new RemoteSafetyFixture());
        vault = address(new RemoteSafetyFixture());
        safety = new RemoteSafetyFixture();
        emitter = new GovernanceRemoteIncidentEmitter(safe, address(safety));
        vm.chainId(42161);
        implementation = new RemoteRouterFixture();
        vm.etch(ARB_ROUTER, address(implementation).code);
        arbRouter = RemoteRouterFixture(ARB_ROUTER);
        destination = new GovernanceChainReceiver(address(new RemoteSafetyFixture()), ARB_ROUTER, 8453,
            BASE_SELECTOR, address(0xC0DE), address(emitter));
        vm.chainId(8453);
        vm.prank(safe);
        emitter.bindReceiver(address(destination));
    }

    function _deliver(bytes32 messageId) internal {
        GovernanceCCIPMessage.Inbound memory message;
        message.messageId = messageId;
        message.sourceChainSelector = BASE_SELECTOR;
        message.sender = abi.encode(address(emitter));
        message.data = baseRouter.data();
        message.destTokenAmounts = new GovernanceCCIPMessage.TokenAmount[](0);
        vm.chainId(42161);
        arbRouter.deliver(address(destination), message);
    }

    function testRealEndpointIncidentAndPositiveClearanceRoundTrip() public {
        uint256 quote = emitter.quoteIncident(vault, INSTANCE, 2, EVIDENCE, false);
        assertEq(quote, 0.001 ether);
        vm.deal(address(this), 1 ether);
        bytes32 id = emitter.relayIncident{value: quote}(vault, INSTANCE, 2, EVIDENCE, false);
        assertEq(baseRouter.selector(), ARBITRUM_SELECTOR);
        assertEq(baseRouter.receiver(), abi.encode(address(destination)));
        assertEq(baseRouter.fee(), quote);
        assertEq(baseRouter.extraArgs(), abi.encodePacked(bytes4(0xa69dd4aa), uint32(350_000), bytes4(0), bytes7(0)));
        _deliver(id);
        bytes32 poolId = emitter.canonicalPoolId(vault, INSTANCE);
        assertTrue(destination.verifyObjectiveIncident(poolId, 2, EVIDENCE));

        vm.chainId(8453);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(); emitter.relayIncident{value: quote}(vault, INSTANCE, 2, EVIDENCE, true);
        safety.set(false, true);
        bytes32 clearId = emitter.relayIncident{value: quote}(vault, INSTANCE, 2, EVIDENCE, true);
        _deliver(clearId);
        assertFalse(destination.verifyObjectiveIncident(poolId, 2, EVIDENCE));
    }

    function testNoInventedFaultNoArbitraryBindingAndNoReplay() public {
        vm.prank(address(0xBAD)); vm.expectRevert(); emitter.bindReceiver(address(0xBAD));
        vm.prank(safe); vm.expectRevert(); emitter.bindReceiver(address(0xBAD));
        vm.expectRevert(); emitter.relayIncident(vault, INSTANCE, 2, EVIDENCE, true);
        vm.expectRevert(); emitter.relayIncident(vault, INSTANCE, 1, EVIDENCE, true);
        vm.expectRevert(); emitter.relayIncident(vault, INSTANCE, 2, EVIDENCE, false);
        vm.deal(address(this), 1 ether);
        emitter.relayIncident{value: 0.001 ether}(vault, INSTANCE, 2, EVIDENCE, false);
        vm.expectRevert(); emitter.relayIncident{value: 0.001 ether}(vault, INSTANCE, 2, EVIDENCE, false);
        safety.set(false, true);
        vm.expectRevert(); emitter.relayIncident{value: 0.001 ether}(vault, INSTANCE, 2, EVIDENCE, false);
    }

    function testHistoricalPrincipalCannotBeCleared() public {
        safety.setPrincipal(true);
        vm.deal(address(this), 1 ether);
        bytes32 id = emitter.relayIncident{value: 0.001 ether}(vault, INSTANCE, 1, EVIDENCE, false);
        _deliver(id);
        bytes32 poolId = emitter.canonicalPoolId(vault, INSTANCE);
        vm.warp(block.timestamp + 365 days);
        assertTrue(destination.verifyObjectiveIncident(poolId, 1, EVIDENCE));
        vm.chainId(8453);
        safety.set(false, true);
        vm.expectRevert(); emitter.relayIncident{value: 0.001 ether}(vault, INSTANCE, 1, EVIDENCE, true);
    }
}

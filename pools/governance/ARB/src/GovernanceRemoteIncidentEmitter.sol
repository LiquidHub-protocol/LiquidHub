// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceCCIPMessage, IGovernanceCCIPRouter} from "./GovernanceChainReceiver.sol";
import {IObjectivePoolSafety} from "./interfaces/IObjectivePoolSafety.sol";

/// @notice Base-side, permissionless relay of objectively verified pool incidents.
/// @dev This is an incident emitter, not an installation or governance-command
/// executor. It never moves tokens or grants an Arbitrum decision on its own.
contract GovernanceRemoteIncidentEmitter {
    address public constant BASE_ROUTER = 0x881e3A65B4d4a04dD529061dd0071cf975F58bCD;
    uint64 public constant ARBITRUM_SELECTOR = 4949039107694359620;
    bytes4 private constant EXTRA_ARGS_V3_TAG = 0xa69dd4aa;
    uint32 private constant RECEIVE_GAS = 350_000;
    uint8 private constant INCIDENT = 2;
    uint8 private constant CLEARED = 6;

    address public immutable founderSafe;
    IObjectivePoolSafety public immutable objectiveSafety;
    address public receiver;
    mapping(bytes32 => uint64) public lastSentAt;

    error Unauthorized();
    error InvalidIncident();
    error InvalidFee();
    event ReceiverBound(address indexed receiver);
    event IncidentRelayed(bytes32 indexed messageId, bytes32 indexed poolId, uint8 indexed reason, bytes32 evidence, bool cleared);

    constructor(address founderSafe_, address objectiveSafety_) {
        if (block.chainid != 8453 || BASE_ROUTER.code.length == 0 || founderSafe_.code.length == 0
            || objectiveSafety_.code.length == 0) revert Unauthorized();
        founderSafe = founderSafe_;
        objectiveSafety = IObjectivePoolSafety(objectiveSafety_);
    }

    /// @notice Bind once after the Arbitrum receiver is deployed. No address
    /// rotation is possible; a new endpoint and an authenticated pool cutover
    /// are required if this binding is ever compromised.
    function bindReceiver(address receiver_) external {
        if (msg.sender != founderSafe || receiver != address(0) || receiver_ == address(0)) revert Unauthorized();
        receiver = receiver_;
        emit ReceiverBound(receiver_);
    }

    function canonicalPoolId(address vault, bytes32 instanceId) public pure returns (bytes32) {
        return keccak256(abi.encode(uint256(8453), vault, instanceId));
    }

    function quoteIncident(address vault, bytes32 instanceId, uint8 reason, bytes32 evidence, bool cleared)
        external view returns (uint256)
    {
        bool historical = _assertSource(vault, instanceId, reason, evidence, cleared);
        return IGovernanceCCIPRouter(BASE_ROUTER).getFee(
            ARBITRUM_SELECTOR,
            _outbound(_payload(canonicalPoolId(vault, instanceId), reason, evidence, cleared, historical, uint64(block.timestamp)))
        );
    }

    /// @notice Anyone can relay a positive source-chain proof and pay its CCIP
    /// fee. The immutable verifier, not the caller or the Safe, decides whether
    /// the incident is real. Principal-LP drain evidence cannot be cleared.
    function relayIncident(address vault, bytes32 instanceId, uint8 reason, bytes32 evidence, bool cleared)
        external payable returns (bytes32 messageId)
    {
        bool historical = _assertSource(vault, instanceId, reason, evidence, cleared);
        bytes32 poolId = canonicalPoolId(vault, instanceId);
        bytes32 key = keccak256(abi.encode(poolId, reason));
        if (block.timestamp <= lastSentAt[key]) revert InvalidIncident();
        if (!IGovernanceCCIPRouter(BASE_ROUTER).isChainSupported(ARBITRUM_SELECTOR)) revert Unauthorized();
        GovernanceCCIPMessage.Outbound memory outbound =
            _outbound(_payload(poolId, reason, evidence, cleared, historical, uint64(block.timestamp)));
        uint256 fee = IGovernanceCCIPRouter(BASE_ROUTER).getFee(ARBITRUM_SELECTOR, outbound);
        if (msg.value != fee) revert InvalidFee();
        lastSentAt[key] = uint64(block.timestamp);
        messageId = IGovernanceCCIPRouter(BASE_ROUTER).ccipSend{value: fee}(ARBITRUM_SELECTOR, outbound);
        emit IncidentRelayed(messageId, poolId, reason, evidence, cleared);
    }

    function _assertSource(address vault, bytes32 instanceId, uint8 reason, bytes32 evidence, bool cleared)
        private view returns (bool historical)
    {
        if (receiver == address(0) || vault.code.length == 0 || instanceId == bytes32(0)
            || evidence == bytes32(0) || reason < 1 || reason > 3
            || objectiveSafety.interfaceVersion() != 1) revert InvalidIncident();
        historical = reason == 1 && objectiveSafety.isPrincipalDrain(vault, evidence);
        if (cleared && historical) revert InvalidIncident();
        if (cleared) objectiveSafety.assertCleared(vault, reason, evidence);
        else objectiveSafety.assertEvidence(vault, reason, evidence);
    }

    function _payload(bytes32 poolId, uint8 reason, bytes32 evidence, bool cleared, bool historical, uint64 timestamp)
        private pure returns (bytes memory)
    {
        uint64 revision = historical ? 0 : timestamp;
        return abi.encode(cleared ? CLEARED : INCIDENT, poolId, evidence, revision, reason, uint256(8453));
    }

    function _outbound(bytes memory payload) private view returns (GovernanceCCIPMessage.Outbound memory message) {
        message.receiver = abi.encode(receiver);
        message.data = payload;
        message.tokenAmounts = new GovernanceCCIPMessage.TokenAmount[](0);
        message.feeToken = address(0);
        // Chainlink CCIP 2.0 ExtraArgsCodec._getBasicEncodedExtraArgsV3.
        message.extraArgs = abi.encodePacked(EXTRA_ARGS_V3_TAG, RECEIVE_GAS, bytes4(0), bytes7(0));
    }
}

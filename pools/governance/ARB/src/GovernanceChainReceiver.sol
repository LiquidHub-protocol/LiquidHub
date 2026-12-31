// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceChainGateway} from "./GovernanceChainGateway.sol";

/// @dev ABI-compatible data-only subset of Chainlink CCIP v2 Client.sol.
/// The router implementation and its chain selectors must be checked against
/// the official CCIP directory at the time of deployment.
library GovernanceCCIPMessage {
    struct TokenAmount { address token; uint256 amount; }
    struct Inbound {
        bytes32 messageId;
        uint64 sourceChainSelector;
        bytes sender;
        bytes data;
        TokenAmount[] destTokenAmounts;
    }
    struct Outbound {
        bytes receiver;
        bytes data;
        TokenAmount[] tokenAmounts;
        address feeToken;
        bytes extraArgs;
    }
}

interface IGovernanceCCIPRouter {
    function isChainSupported(uint64 destinationChainSelector) external view returns (bool);
    function getFee(uint64 destinationChainSelector, GovernanceCCIPMessage.Outbound calldata message)
        external view returns (uint256);
    function ccipSend(uint64 destinationChainSelector, GovernanceCCIPMessage.Outbound calldata message)
        external payable returns (bytes32);
}

interface IGovernanceCCIPReceiver {
    function ccipReceive(GovernanceCCIPMessage.Inbound calldata message) external;
}

interface IGovernanceCCIPReceiverV2 is IGovernanceCCIPReceiver {
    function getCCVsAndFinalityConfig(uint64, bytes calldata)
        external view returns (address[] memory, address[] memory, uint8, bytes4);
}

/// @notice Immutable Arbitrum-side CCIP adapter for one remote EVM chain.
/// @dev Its remote endpoint must independently authenticate source-chain
/// Registry, vault, Treasury, Safe and command state. This contract cannot
/// substitute for that endpoint or make an unverified chain usable.
contract GovernanceChainReceiver is IGovernanceCCIPReceiverV2 {
    uint8 private constant RECEIPT = 0;
    uint8 private constant SAFETY = 1;
    uint8 private constant OBJECTIVE_INCIDENT = 2;
    uint8 private constant COMPANY_INSTALLATION = 3;
    uint8 private constant RECOVERY = 4;
    uint8 private constant INSTALLATION_RECOVERY = 5;
    uint8 private constant OBJECTIVE_INCIDENT_CLEARED = 6;
    uint64 public constant REVERSIBLE_INCIDENT_TTL = 6 hours;
    bytes4 private constant EXTRA_ARGS_V3_TAG = 0xa69dd4aa;
    uint32 private constant REMOTE_EXECUTION_GAS = 500_000;
    address public constant CCIP_ARBITRUM_ROUTER = 0x141fa059441E0ca23ce184B6A78bafD2A517DdE8;
    uint64 public constant BASE_SELECTOR = 15971525489660198786;

    address public immutable gateway;
    address public immutable router;
    address public immutable remoteEndpoint;
    address public immutable remoteIncidentEmitter;
    uint256 public immutable remoteChainId;
    uint64 public immutable remoteSelector;
    mapping(bytes32 => bytes32) public receivedMessage;
    mapping(bytes32 => bool) public objectiveIncident;
    mapping(bytes32 => uint64) private _clearedAt;
    mapping(bytes32 => uint64) public incidentObservedAt;
    mapping(bytes32 => uint64) public incidentValidUntil;
    mapping(bytes32 => bytes32) public activeIncidentEvidence;
    mapping(bytes32 => bytes32) public permanentIncidentEvidence;
    mapping(bytes32 => uint64) private _firstObservedAt;

    error Unauthorized();
    error InvalidMessage();
    error InvalidFee();
    event MessageReceived(bytes32 indexed messageId, uint8 indexed kind, bytes32 indexed subject);
    event MessageDispatched(bytes32 indexed messageId, uint64 indexed chainSelector);

    constructor(
        address gateway_, address router_, uint256 remoteChainId_, uint64 remoteSelector_,
        address remoteEndpoint_, address remoteIncidentEmitter_
    ) {
        if (block.chainid != 42161 || gateway_.code.length == 0 || router_ != CCIP_ARBITRUM_ROUTER
            || router_.code.length == 0
            || remoteChainId_ == 0 || remoteChainId_ == block.chainid || remoteSelector_ == 0
            || remoteEndpoint_ == address(0) || remoteIncidentEmitter_ == address(0)
            || (remoteChainId_ == 8453 && remoteSelector_ != BASE_SELECTOR)) revert Unauthorized();
        gateway = gateway_;
        router = router_;
        remoteChainId = remoteChainId_;
        remoteSelector = remoteSelector_;
        remoteEndpoint = remoteEndpoint_;
        remoteIncidentEmitter = remoteIncidentEmitter_;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IGovernanceCCIPReceiver).interfaceId
            || interfaceId == type(IGovernanceCCIPReceiverV2).interfaceId || interfaceId == 0x01ffc9a7;
    }

    /// @notice Use CCIP's default verifier and require full source finality.
    function getCCVsAndFinalityConfig(uint64, bytes calldata)
        external pure returns (address[] memory, address[] memory, uint8, bytes4)
    {
        return (new address[](0), new address[](0), 0, bytes4(0));
    }

    /// @notice Only the CCIP router may anchor a message from the immutable
    /// remote endpoint. No token transfer is accepted by this control plane.
    function ccipReceive(GovernanceCCIPMessage.Inbound calldata message) external {
        if (msg.sender != router || message.sourceChainSelector != remoteSelector
            || message.sender.length != 32
            || message.destTokenAmounts.length != 0 || message.messageId == bytes32(0)
            || receivedMessage[message.messageId] != bytes32(0) || message.data.length != 192) revert InvalidMessage();
        (uint8 kind, bytes32 subject, bytes32 value, uint64 revision, uint8 reason, uint256 chain) =
            abi.decode(message.data, (uint8, bytes32, bytes32, uint64, uint8, uint256));
        if (kind > OBJECTIVE_INCIDENT_CLEARED || subject == bytes32(0) || value == bytes32(0) || chain != remoteChainId
            || (kind == OBJECTIVE_INCIDENT && (reason < 1 || reason > 3))
            || (kind == OBJECTIVE_INCIDENT_CLEARED && (reason < 1 || reason > 3))
            || (kind != OBJECTIVE_INCIDENT && kind != OBJECTIVE_INCIDENT_CLEARED && reason != 0)) revert InvalidMessage();
        address expectedSender = kind == OBJECTIVE_INCIDENT || kind == OBJECTIVE_INCIDENT_CLEARED
            ? remoteIncidentEmitter : remoteEndpoint;
        if (abi.decode(message.sender, (address)) != expectedSender) revert InvalidMessage();
        if ((kind == OBJECTIVE_INCIDENT && (reason != 1 || revision != 0)) || kind == OBJECTIVE_INCIDENT_CLEARED) {
            // The authenticated source endpoint must put its block timestamp
            // in revision. Old or out-of-order messages cannot revive a fault.
            bytes32 incidentKey = keccak256(abi.encode(subject, reason));
            bytes32 proofKey = keccak256(abi.encode(subject, reason, value));
            if (kind == OBJECTIVE_INCIDENT_CLEARED && reason == 1 && objectiveIncident[proofKey]) revert InvalidMessage();
            if (revision == 0 || revision <= incidentObservedAt[incidentKey]
                || revision > block.timestamp || block.timestamp - revision > REVERSIBLE_INCIDENT_TTL) {
                revert InvalidMessage();
            }
            incidentObservedAt[incidentKey] = revision;
            if (kind == OBJECTIVE_INCIDENT) {
                delete _clearedAt[proofKey];
                if (_firstObservedAt[proofKey] == 0) _firstObservedAt[proofKey] = revision;
                activeIncidentEvidence[incidentKey] = value;
                incidentValidUntil[incidentKey] = revision + REVERSIBLE_INCIDENT_TTL;
            } else {
                _clearedAt[proofKey] = revision;
                if(activeIncidentEvidence[incidentKey]==value){
                    delete activeIncidentEvidence[incidentKey];
                    delete incidentValidUntil[incidentKey];
                }
            }
        }
        bytes32 commitment = _commitment(kind, subject, value, revision, reason);
        receivedMessage[message.messageId] = commitment;
        if (kind == OBJECTIVE_INCIDENT && reason == 1 && revision == 0) {
            objectiveIncident[keccak256(abi.encode(subject, reason, value))] = true;
            permanentIncidentEvidence[subject] = value;
        }
        emit MessageReceived(message.messageId, kind, subject);
    }

    function _outbound(bytes memory envelope) private view returns (GovernanceCCIPMessage.Outbound memory message) {
        message.receiver = abi.encode(remoteEndpoint);
        message.data = envelope;
        message.tokenAmounts = new GovernanceCCIPMessage.TokenAmount[](0);
        message.feeToken = address(0);
        // CCIP v2 ExtraArgsV3: default verifiers, full finality and no tokens.
        message.extraArgs = abi.encodePacked(EXTRA_ARGS_V3_TAG, REMOTE_EXECUTION_GAS, bytes4(0), bytes7(0));
    }

    function quoteDispatch(bytes calldata envelope) external view returns (uint256) {
        if (!IGovernanceCCIPRouter(router).isChainSupported(remoteSelector)) revert Unauthorized();
        return IGovernanceCCIPRouter(router).getFee(remoteSelector, _outbound(envelope));
    }

    function dispatch(bytes calldata envelope, address feePayer) external payable {
        if (msg.sender != gateway || feePayer == address(0) || envelope.length == 0
            || !IGovernanceCCIPRouter(router).isChainSupported(remoteSelector)) revert Unauthorized();
        GovernanceCCIPMessage.Outbound memory message = _outbound(envelope);
        uint256 fee = IGovernanceCCIPRouter(router).getFee(remoteSelector, message);
        if (msg.value != fee) revert InvalidFee();
        bytes32 messageId = IGovernanceCCIPRouter(router).ccipSend{value: fee}(remoteSelector, message);
        emit MessageDispatched(messageId, remoteSelector);
    }

    function verifyReceipt(bytes32 digest, bytes32 receiptHash, bytes calldata proof) external view returns (bool) {
        return _proven(proof, _commitment(RECEIPT, digest, receiptHash, 0, 0));
    }

    function verifySafety(bytes32 poolId, uint64 revision, bytes32 evidence, bytes calldata proof)
        external view returns (bool)
    {
        return _proven(proof, _commitment(SAFETY, poolId, evidence, revision, 0));
    }

    function verifyObjectiveIncident(bytes32 poolId, uint8 reason, bytes32 evidence) external view returns (bool) {
        if (reason < 1 || reason > 3) return false;
        if (reason == 1 && objectiveIncident[keccak256(abi.encode(poolId, reason, evidence))]) return true;
        bytes32 key = keccak256(abi.encode(poolId, reason));
        return activeIncidentEvidence[key] == evidence && block.timestamp <= incidentValidUntil[key];
    }

    function verifyObjectiveClearance(bytes32 pool,uint8 reason,bytes32 evidence) external view returns(bool){
        bytes32 key=keccak256(abi.encode(pool,reason,evidence));
        return _clearedAt[key]!=0&&!objectiveIncident[key];
    }

    /// @notice An authenticated recovery must precede the first source observation
    /// of the new fault. Refreshes and unrelated clearances cannot move that date.
    function verifiedRecurrence(bytes32 pool, uint8 reason, bytes32 previous, bytes32 current, uint64 afterTime)
        external view returns (bool)
    {
        if (previous == current || previous == 0 || current == 0 || pool == 0) return false;
        bytes32 oldKey = keccak256(abi.encode(pool, reason, previous));
        bytes32 newKey = keccak256(abi.encode(pool, reason, current));
        uint64 recovery = _clearedAt[oldKey];
        bytes32 subject = keccak256(abi.encode(pool, reason));
        // Historical principal drains use revision zero and cannot prove chronology.
        return !objectiveIncident[oldKey] && !objectiveIncident[newKey]
            && recovery > afterTime && _firstObservedAt[newKey] > recovery
            && activeIncidentEvidence[subject] == current && block.timestamp <= incidentValidUntil[subject];
    }

    function currentObjectiveIncident(bytes32 poolId,uint8 reason) external view returns(bytes32) {
        if(reason<1||reason>3)return bytes32(0);
        if(reason==1&&permanentIncidentEvidence[poolId]!=bytes32(0))return permanentIncidentEvidence[poolId];
        bytes32 key=keccak256(abi.encode(poolId,reason));
        return block.timestamp<=incidentValidUntil[key]?activeIncidentEvidence[key]:bytes32(0);
    }

    function verifyCompanyInstallation(uint256 chain, address vault, bytes32 modelId, bytes32 installationHash,
        bytes calldata proof) external view returns (bool)
    {
        if (chain != remoteChainId || vault == address(0) || modelId == bytes32(0) || installationHash == bytes32(0)) return false;
        bytes32 subject = keccak256(abi.encode(chain, vault, modelId, installationHash));
        return _proven(proof, _commitment(COMPANY_INSTALLATION, subject, installationHash, 0, 0));
    }

    function recoveryProofVersion() external pure returns(bytes32) {return keccak256("LIQUIDHUB_RECEIVER_RECOVERY_V2");}
    /// @notice In the manual lane this is a separately pinned CCIP endpoint.
    /// The authenticated source sends the Gateway hash, which includes the
    /// replacement address and runtime. Deliver this message to the anchor.
    function verifyReceiverRecovery(uint8 kind,bytes32 subject,bytes32 stateHash,address replacement,bytes calldata proof) external view returns(bool) {
        if(kind>1||replacement==address(0)||stateHash==0)return false;
        return _proven(proof,_commitment(kind==0?RECOVERY:INSTALLATION_RECOVERY,subject,stateHash,0,0));
    }
    function verifyPoolRecovery(bytes32 poolId, bytes32 gatewayStateHash, bytes calldata proof)
        external view returns (bool)
    {
        return _proven(proof, _commitment(RECOVERY, poolId, gatewayStateHash, 0, 0));
    }

    function verifyInstallationRecovery(bytes32 digest, bytes32 gatewayStateHash, bytes calldata proof)
        external view returns (bool)
    {
        return _proven(proof, _commitment(INSTALLATION_RECOVERY, digest, gatewayStateHash, 0, 0));
    }

    function applyReceipt(bytes32 digest, GovernanceChainGateway.Receipt calldata receipt, bytes calldata proof) external {
        GovernanceChainGateway(gateway).deliverReceipt(digest, receipt, proof);
    }

    function applySafety(bytes32 poolId, uint64 revision, bytes32 evidence, bytes calldata proof) external {
        GovernanceChainGateway(gateway).reportRemoteSafety(poolId, revision, evidence, proof);
    }

    function applyCompanyStart(bytes32 poolId, bytes calldata proof) external {
        GovernanceChainGateway(gateway).markCompanyRemotePoolStarted(poolId, proof);
    }

    function _proven(bytes calldata proof, bytes32 expected) private view returns (bool) {
        return proof.length == 32 && receivedMessage[abi.decode(proof, (bytes32))] == expected;
    }

    function _commitment(uint8 kind, bytes32 subject, bytes32 value, uint64 revision, uint8 reason)
        private view returns (bytes32)
    {
        return keccak256(abi.encode(block.chainid, address(this), remoteChainId, remoteSelector,
            remoteEndpoint, remoteIncidentEmitter,
            kind, subject, value, revision, reason));
    }
}

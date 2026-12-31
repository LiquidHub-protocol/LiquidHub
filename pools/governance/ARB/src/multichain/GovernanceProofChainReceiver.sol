// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {FinalizedStateProofVerifier}from "../FinalizedStateProofVerifier.sol";
import {GovernanceChainGateway as Gateway}from "../GovernanceChainGateway.sol";
import {RemoteNetworkTypes as N}from "./RemoteNetworkTypes.sol";

interface IIrrevocableReceiptRoots {
    function irrevocableReceiptRoot(uint256 chain, bytes32 network, bytes32 blockHash) external view returns (bool);
}

/// @notice Arbitrum endpoint for independently finalized source-chain MPT
/// receipts. Dispatch is a public announcement; the caller pays the target
/// execution/proof transaction, without a private relay or company signature.
contract GovernanceProofChainReceiver {
    address public immutable gateway;
    uint256 public immutable remoteChainId;
    bytes32 public immutable remoteNetwork;
    address public immutable remoteEndpoint;
    bytes32 public immutable endpointCodeHash;
    FinalizedStateProofVerifier public immutable verifier;
    uint64 public constant REVERSIBLE_INCIDENT_TTL = 10 days;
    struct Proof{FinalizedStateProofVerifier.State state;bytes[]storageProof;uint8 status;}
    struct Incident{bytes32 blockHash;uint64 observedAt;bool permanent;}
    struct Clearance{bytes32 blockHash;uint64 clearedAt;}
    mapping(bytes32=>Incident)public incidents;
    mapping(bytes32=>Clearance)public incidentClearances;
    mapping(bytes32=>bytes32)public latestObjectiveIncident;
    mapping(bytes32=>uint64)private _firstObservedAt;
    error Unauthorized();error InvalidProof();
    event DispatchAnnounced(bytes32 indexed digest,uint256 indexed target,address indexed executor);
    event IncidentProved(bytes32 indexed pool,uint8 indexed reason,bytes32 evidence,uint64 observedAt);
    event IncidentCleared(bytes32 indexed pool,uint8 indexed reason,bytes32 evidence,uint64 clearedAt);
    constructor(address gateway_,uint256 chain,bytes32 network,address endpoint,bytes32 codeHash,FinalizedStateProofVerifier verifier_){
        if(block.chainid!=42161||gateway_.code.length==0||chain==0||chain==block.chainid||network==0
            ||endpoint==address(0)||codeHash==0||address(verifier_).code.length==0)revert Unauthorized();
        gateway=gateway_;remoteChainId=chain;remoteNetwork=network;remoteEndpoint=endpoint;endpointCodeHash=codeHash;verifier=verifier_;
    }
    function quoteDispatch(bytes calldata)external pure returns(uint256){return 0;}
    function dispatch(bytes calldata envelope,address executor)external payable{
        if(msg.sender!=gateway||msg.value!=0||executor==address(0))revert Unauthorized();
        Gateway.Envelope memory e=abi.decode(envelope,(Gateway.Envelope));
        if(e.sourceChainId!=42161||e.targetChainId!=remoteChainId)revert Unauthorized();
        emit DispatchAnnounced(keccak256(abi.encode(gateway,e)),remoteChainId,executor);
    }
    function _read(bytes32 key,Proof memory p)private view returns(bytes32 value,uint64 checkpointTime){
        FinalizedStateProofVerifier.State memory s=p.state;
        if(s.chainId!=remoteChainId||s.network!=remoteNetwork||s.account!=remoteEndpoint||s.codeHash!=endpointCodeHash)revert InvalidProof();
        (uint256 actual,uint64 timestamp)=verifier.storageValue(s,keccak256(abi.encode(key,uint256(0))),p.storageProof);
        return(bytes32(actual),timestamp);
    }
    function _receiptFinality(Proof memory p)private view returns(bool){
        return IIrrevocableReceiptRoots(address(verifier.roots())).irrevocableReceiptRoot(
            remoteChainId,remoteNetwork,p.state.blockHash);
    }
    function verifyReceipt(bytes32 digest,bytes32 receiptHash,bytes calldata raw)external view returns(bool){
        Proof memory p=abi.decode(raw,(Proof));
        // A later root revocation cannot undo a Gateway/Registry lifecycle
        // effect. Incident proofs remain revocation-aware; receipts fail closed.
        if(!_receiptFinality(p))return false;
        (bytes32 value,)=_read(N.receiptKey(digest,p.status),p);return value!=0&&value==receiptHash;
    }
    function applyReceipt(bytes32 digest,Gateway.Receipt calldata receipt,bytes calldata proof)external{
        Gateway(gateway).deliverReceipt(digest,receipt,proof);
    }
    function verifySafety(bytes32 pool,uint64 revision,bytes32 evidence,bytes calldata raw)external view returns(bool){
        Proof memory p=abi.decode(raw,(Proof));if(!_receiptFinality(p))return false;
        (bytes32 value,)=_read(keccak256(abi.encode("SAFETY_V1",pool,revision)),p);return value!=0&&value==evidence;
    }
    function applySafety(bytes32 pool,uint64 revision,bytes32 evidence,bytes calldata proof)external{Gateway(gateway).reportRemoteSafety(pool,revision,evidence,proof);}
    function applyCompanyStart(bytes32 pool,bytes calldata proof)external{Gateway(gateway).markCompanyRemotePoolStarted(pool,proof);}
    function submitIncident(bytes32 pool,uint8 reason,bytes32 evidence,uint64 observedAt,bool permanent,Proof calldata p)external returns(bool){
        if(reason<1||reason>3||evidence==0||observedAt==0||observedAt>block.timestamp||(permanent&&reason!=1))revert InvalidProof();
        (bytes32 value,uint64 checkpointTime)=_read(keccak256(abi.encode("INCIDENT_V1",pool,reason,evidence,observedAt)),p);
        if(value!=keccak256(abi.encode(observedAt,permanent))||checkpointTime<observedAt||block.timestamp-checkpointTime>10 days
            ||(!permanent&&block.timestamp-observedAt>REVERSIBLE_INCIDENT_TTL))revert InvalidProof();
        bytes32 key=keccak256(abi.encode(pool,reason,evidence));Incident storage old=incidents[key];
        if(!permanent&&observedAt<=_activeClearanceAt(key))revert InvalidProof();
        if(observedAt<=old.observedAt)return false;old.blockHash=p.state.blockHash;old.observedAt=observedAt;old.permanent=permanent;
        if(_firstObservedAt[key]==0)_firstObservedAt[key]=observedAt;
        latestObjectiveIncident[keccak256(abi.encode(pool,reason))]=evidence;
        emit IncidentProved(pool,reason,evidence,observedAt);return true;
    }
    function submitIncidentClearance(bytes32 pool,uint8 reason,bytes32 evidence,uint64 clearedAt,Proof calldata p)external returns(bool){
        if(reason<1||reason>3||evidence==0||clearedAt==0||clearedAt>block.timestamp)revert InvalidProof();
        (bytes32 value,uint64 checkpointTime)=_read(keccak256(abi.encode("INCIDENT_CLEAR_V1",pool,reason,evidence,clearedAt)),p);
        if(value!=keccak256(abi.encode(clearedAt))||checkpointTime<clearedAt||block.timestamp-checkpointTime>10 days)revert InvalidProof();
        bytes32 key=keccak256(abi.encode(pool,reason,evidence));
        if(clearedAt<=_activeClearanceAt(key))return false;
        incidentClearances[key]=Clearance(p.state.blockHash,clearedAt);
        // Keep the last proof discoverable. The gateway filters it through
        // verifyObjectiveIncident; if this clearance root is revoked later,
        // the still-valid source incident becomes discoverable again.
        emit IncidentCleared(pool,reason,evidence,clearedAt);return true;
    }
    function _activeClearanceAt(bytes32 key)private view returns(uint64){
        Clearance storage c=incidentClearances[key];if(c.clearedAt==0)return 0;
        (bytes32 root,)=verifier.roots().finalizedStateRoot(remoteChainId,remoteNetwork,c.blockHash);
        return root==0?0:c.clearedAt;
    }
    function verifyObjectiveIncident(bytes32 pool,uint8 reason,bytes32 evidence)external view returns(bool){
        return _verifiedIncident(keccak256(abi.encode(pool,reason,evidence)));
    }
    function _verifiedIncident(bytes32 key)private view returns(bool){
        Incident storage i=incidents[key];
        if(i.observedAt==0||(!i.permanent&&i.observedAt<=_activeClearanceAt(key))
            ||(!i.permanent&&block.timestamp-i.observedAt>REVERSIBLE_INCIDENT_TTL))return false;
        (bytes32 root,)=verifier.roots().finalizedStateRoot(remoteChainId,remoteNetwork,i.blockHash);
        // Reversible faults are always checked again by the source coordinator
        // before applying a retirement. A finalized past fault alone cannot
        // close a pool that has since recovered.
        return root!=0;
    }
    function verifyObjectiveClearance(bytes32 pool,uint8 reason,bytes32 evidence) external view returns(bool){
        return _verifiedClearance(keccak256(abi.encode(pool,reason,evidence)));
    }
    function _verifiedClearance(bytes32 key)private view returns(bool){
        Incident storage i=incidents[key];
        Clearance storage c=incidentClearances[key];
        return !i.permanent && c.clearedAt!=0 && c.clearedAt>=i.observedAt && _activeClearanceAt(key)!=0
            && IIrrevocableReceiptRoots(address(verifier.roots())).irrevocableReceiptRoot(remoteChainId,remoteNetwork,c.blockHash);
    }
    /// @notice The old fault must have an irrevocable source clearance. A renewed
    /// proof of an incident already observed before recovery cannot start a new episode.
    function verifiedRecurrence(bytes32 pool, uint8 reason, bytes32 previous, bytes32 current, uint64 afterTime)
        external view returns (bool)
    {
        if (previous == current || previous == 0 || current == 0 || pool == 0) return false;
        bytes32 oldKey = keccak256(abi.encode(pool, reason, previous));
        bytes32 newKey = keccak256(abi.encode(pool, reason, current));
        uint64 recovery = incidentClearances[oldKey].clearedAt;
        return recovery > afterTime && _firstObservedAt[newKey] > recovery
            && _verifiedClearance(oldKey) && _verifiedIncident(newKey);
    }
    function currentObjectiveIncident(bytes32 pool,uint8 reason)external view returns(bytes32){
        return latestObjectiveIncident[keccak256(abi.encode(pool,reason))];
    }
    function verifyCompanyInstallation(uint256 chain,address vault,bytes32 model,bytes32 hash,bytes calldata raw)external view returns(bool){
        if(chain!=remoteChainId||vault==address(0)||model==0||hash==0)return false;
        Proof memory p=abi.decode(raw,(Proof));if(!_receiptFinality(p))return false;
        (bytes32 value,)=_read(keccak256(abi.encode("COMPANY_INSTALLATION",chain,vault,model,hash)),p);return value==hash;
    }
    function recoveryProofVersion() external pure returns(bytes32) {return keccak256("LIQUIDHUB_RECEIVER_RECOVERY_V2");}
    /// @notice The separately recorded source endpoint authenticates the
    /// exact replacement. The candidate receiver is never invoked for proof.
    function verifyReceiverRecovery(uint8 kind,bytes32 subject,bytes32 stateHash,address replacement,bytes calldata raw) external view returns(bool) {
        if(kind>1||replacement==address(0)||stateHash==0)return false;
        Proof memory p=abi.decode(raw,(Proof));if(!_receiptFinality(p))return false;
        bytes32 key=kind==0?keccak256(abi.encode("POOL_RECOVERY_V1",subject,stateHash,replacement))
            :keccak256(abi.encode("INSTALLATION_RECOVERY_V1",subject,stateHash,replacement));
        (bytes32 value,)=_read(key,p);return value==stateHash;
    }
    function verifyPoolRecovery(bytes32 pool,bytes32 stateHash,bytes calldata raw)external view returns(bool){
        Proof memory p=abi.decode(raw,(Proof));if(!_receiptFinality(p))return false;
        (bytes32 value,)=_read(keccak256(abi.encode("POOL_RECOVERY_V1",pool,stateHash,address(this))),p);return value==stateHash;
    }
    function verifyInstallationRecovery(bytes32 digest,bytes32 stateHash,bytes calldata raw)external view returns(bool){
        Proof memory p=abi.decode(raw,(Proof));if(!_receiptFinality(p))return false;
        (bytes32 value,)=_read(keccak256(abi.encode("INSTALLATION_RECOVERY_V1",digest,stateHash,address(this))),p);return value==stateHash;
    }
}

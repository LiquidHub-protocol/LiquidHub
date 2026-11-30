// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {RLPReader} from "../vendor/optimism/rlp/RLPReader.sol";
import {MerkleTrie} from "../vendor/optimism/trie/MerkleTrie.sol";
import {WitnessRLP, WitnessAbsence} from "./ObjectiveWitnessRLP.sol";

/// @dev This authority must be an independently received finality/light-client
/// integration. A candidate endpoint or an operator-supplied root is forbidden.
interface ICanonicalFinalizedRoots {
    function finalizedStateRoot(uint256 chainId, bytes32 network, bytes32 blockHash)
        external view returns (bytes32 root, uint64 timestamp);
}

interface IStateProofAdmission {
    function founder() external view returns (address);
    function chains(uint256) external view returns (address, address, bytes32, address, bytes32);
}

interface IStateProofRootStore {
    function admissions() external view returns (address);
    function policyIndex(uint256) external view returns (uint64);
}

/// @dev A future proof format retains the public proof ABI while validating
/// against the same independently received root store. The Safe pins one exact
/// implementation and domain before the chain can be admitted.
interface IStateProofAdapterIdentity {
    function proofAdapterVersion() external view returns (bytes32);
    function sourceChainId() external view returns (uint256);
    function sourceNetwork() external view returns (bytes32);
    function rootStore() external view returns (address);
}

/// @notice Bounded EIP-1186 account/storage verification against independently
/// finalized roots. A CCIP sender identity is not a substitute for this proof.
contract FinalizedStateProofVerifier {
    ICanonicalFinalizedRoots public immutable roots;
    bytes32 public immutable rootsCodeHash;
    uint256 public constant MAX_BYTES = 131072;
    bytes32 public constant ADAPTER_VERSION = keccak256("LIQUIDHUB_STATE_PROOF_ADAPTER_V1");
    struct Adapter { address verifier; bytes32 codeHash; bytes32 network; }
    mapping(uint256 => Adapter) public adapters;
    error InvalidProof();
    event ProofAdapterPinned(uint256 indexed chainId, bytes32 indexed network, address indexed verifier, bytes32 codeHash);
    struct State {
        uint256 chainId;
        bytes32 network;
        bytes32 blockHash;
        address account;
        bytes32 codeHash;
        bytes[] accountProof;
    }
    constructor(ICanonicalFinalizedRoots roots_) {
        require(address(roots_).code.length != 0);
        roots = roots_;
        rootsCodeHash = address(roots_).codehash;
    }

    /// @notice Only the founding Safe can add a proof format for a newly
    /// registered remote chain. Existing chains cannot rotate proof authority.
    function pinAdapter(uint256 chainId, bytes32 network, address verifier, bytes32 codeHash) external {
        if (chainId == 0 || chainId == block.chainid || network == 0 || verifier == address(0)
            || verifier == address(this) || verifier.code.length == 0 || verifier.codehash != codeHash
            || adapters[chainId].verifier != address(0)
            || IStateProofRootStore(address(roots)).policyIndex(chainId) != 0
            || address(roots).codehash != rootsCodeHash) revert InvalidProof();
        IStateProofAdmission admission = IStateProofAdmission(IStateProofRootStore(address(roots)).admissions());
        (address safe,, bytes32 received, address registeredVerifier,) = admission.chains(chainId);
        if (msg.sender != admission.founder() || safe == address(0) || received != network
            || registeredVerifier != address(this)
            || IStateProofAdapterIdentity(verifier).proofAdapterVersion() != ADAPTER_VERSION
            || IStateProofAdapterIdentity(verifier).sourceChainId() != chainId
            || IStateProofAdapterIdentity(verifier).sourceNetwork() != network
            || IStateProofAdapterIdentity(verifier).rootStore() != address(roots)) revert InvalidProof();
        adapters[chainId] = Adapter(verifier, codeHash, network);
        emit ProofAdapterPinned(chainId, network, verifier, codeHash);
    }

    function _adapter(State calldata s) private view returns (address verifier) {
        Adapter memory pinned = adapters[s.chainId];
        verifier = pinned.verifier;
        if (verifier != address(0) && (pinned.network != s.network || verifier.codehash != pinned.codeHash))
            revert InvalidProof();
    }

    function _assertCanonical(State calldata s, uint64 reportedAt) private view {
        if (address(roots).codehash != rootsCodeHash) revert InvalidProof();
        (bytes32 root, uint64 finalizedAt) = roots.finalizedStateRoot(s.chainId, s.network, s.blockHash);
        if (root == 0 || finalizedAt == 0 || finalizedAt > block.timestamp || finalizedAt != reportedAt) revert InvalidProof();
    }

    function account(State calldata s) public view returns (bytes32 storageRoot, uint64 timestamp) {
        if (s.chainId == 0 || s.network == 0 || s.blockHash == 0 || s.account == address(0)
            || s.codeHash == 0 || s.accountProof.length == 0 || address(roots).codehash != rootsCodeHash) revert InvalidProof();
        address adapter = _adapter(s);
        if (adapter != address(0)) {
            _bound(s.accountProof);
            (storageRoot, timestamp) = FinalizedStateProofVerifier(adapter).account(s);
            _assertCanonical(s, timestamp);
            return (storageRoot, timestamp);
        }
        (bytes32 root, uint64 finalizedTimestamp) = roots.finalizedStateRoot(s.chainId, s.network, s.blockHash);
        if (root == 0 || finalizedTimestamp == 0 || finalizedTimestamp > block.timestamp) revert InvalidProof();
        _bound(s.accountProof);
        bytes memory raw = MerkleTrie.get(abi.encodePacked(keccak256(abi.encodePacked(s.account))), s.accountProof, root);
        RLPReader.RLPItem[] memory a = RLPReader.readList(raw);
        if (a.length != 4 || bytes32(WitnessRLP.word(a[3])) != s.codeHash) revert InvalidProof();
        return (bytes32(WitnessRLP.word(a[2])), finalizedTimestamp);
    }

    function storageValue(State calldata s, bytes32 slot, bytes[] calldata proof)
        external view returns (uint256 value, uint64 timestamp)
    {
        address adapter = _adapter(s);
        if (adapter != address(0)) {
            if (s.chainId == 0 || s.network == 0 || s.blockHash == 0 || s.account == address(0)
                || s.codeHash == 0 || s.accountProof.length == 0) revert InvalidProof();
            _bound(s.accountProof);
            _bound(proof);
            (value, timestamp) = FinalizedStateProofVerifier(adapter).storageValue(s, slot, proof);
            _assertCanonical(s, timestamp);
            return (value, timestamp);
        }
        (bytes32 root, uint64 finalizedTimestamp) = account(s);
        return (_storageValueFromRoot(root,slot,proof),finalizedTimestamp);
    }

    /// @notice Check dependency and model holds against the source time certified by the proof.
    /// Value 1 is indefinite. Any other nonzero value is a source-chain expiry.
    /// Native MPT subjects share the account proof across every storage slot.
    function installationHoldsClear(State calldata s,bytes32[] calldata slots,bytes[][] calldata proofs) external view returns(bool) {
        return _storageFlagsClear(s,slots,proofs,true);
    }

    /// @notice Strict zero check for callers proving ordinary storage flags.
    function allStorageSlotsZero(State calldata s,bytes32[] calldata slots,bytes[][] calldata proofs) external view returns(bool) {
        return _storageFlagsClear(s,slots,proofs,false);
    }

    function _storageFlagsClear(State calldata s,bytes32[] calldata slots,bytes[][] calldata proofs,bool timed) private view returns(bool) {
        if(slots.length==0||slots.length>(timed ? 35 : 32)||proofs.length!=slots.length)revert InvalidProof();
        if(_adapter(s)!=address(0)){
            for(uint256 i;i<slots.length;++i){
                (uint256 value,uint64 timestamp)=this.storageValue(s,slots[i],proofs[i]);
                if(value!=0 && (!timed || value==1 || value>timestamp))return false;
            }
        }else{
            (bytes32 root,uint64 timestamp)=account(s);
            for(uint256 i;i<slots.length;++i) {
                uint256 value=_storageValueFromRoot(root,slots[i],proofs[i]);
                if(value!=0 && (!timed || value==1 || value>timestamp))return false;
            }
        }
        return true;
    }

    function _storageValueFromRoot(bytes32 root,bytes32 slot,bytes[] calldata proof) private pure returns(uint256) {
        _bound(proof);
        bytes memory key = abi.encodePacked(keccak256(abi.encode(slot)));
        if (WitnessAbsence.check(key, proof, root)) return 0;
        bytes memory raw = MerkleTrie.get(key, proof, root);
        return WitnessRLP.word(RLPReader.toRLPItem(raw));
    }

    /// @notice Absence from the account trie also proves absence of contract
    /// code. It must not be confused with an empty/missing RPC response.
    function assertEOA(State calldata s)external view returns(uint64 timestamp){
        if(s.chainId==0||s.network==0||s.blockHash==0||s.account==address(0)
            ||s.codeHash!=keccak256("")||address(roots).codehash!=rootsCodeHash)revert InvalidProof();
        address adapter = _adapter(s);
        if (adapter != address(0)) {
            _bound(s.accountProof);
            timestamp = FinalizedStateProofVerifier(adapter).assertEOA(s);
            _assertCanonical(s, timestamp);
            return timestamp;
        }
        (bytes32 root,uint64 finalizedTimestamp)=roots.finalizedStateRoot(s.chainId,s.network,s.blockHash);
        if(root==0||finalizedTimestamp==0||finalizedTimestamp>block.timestamp)revert InvalidProof();
        _bound(s.accountProof);
        bytes memory key=abi.encodePacked(keccak256(abi.encodePacked(s.account)));
        if(!WitnessAbsence.check(key,s.accountProof,root))account(s);
        return finalizedTimestamp;
    }

    function _bound(bytes[] calldata proof) private pure {
        if (proof.length > 64) revert InvalidProof();
        uint256 total;
        for (uint256 i; i < proof.length; ++i) {
            if (proof[i].length > 65536) revert InvalidProof();
            total += proof[i].length;
        }
        if (total > MAX_BYTES) revert InvalidProof();
    }
}

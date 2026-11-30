// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {RLPReader}from "../../vendor/optimism/rlp/RLPReader.sol";
import {WitnessRLP}from "../ObjectiveWitnessRLP.sol";
import {ICanonicalFinalizedRoots}from "../FinalizedStateProofVerifier.sol";

/// @notice Independent Ethereum finality anchored in the canonical EIP-4788
/// system contract. No admin, signer, caller-supplied root setter or candidate
/// endpoint. Electra/Fulu SSZ schema is explicit; unknown schemas fail closed.
contract EthereumFinalityOracle is ICanonicalFinalizedRoots {
    address public constant BEACON_ROOTS=0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02;
    bytes32 public constant NETWORK=keccak256("ethereum-mainnet:4b363db94e286120d76eb905340fdd4e54bfe9f06bf33ff6cf5ad27f511bfe95");
    struct BeaconHeader{uint64 slot;uint64 proposerIndex;bytes32 parentRoot;bytes32 stateRoot;bytes32 bodyRoot;}
    struct Proof{uint64 beaconTimestamp;BeaconHeader attested;BeaconHeader finalized;bytes32 forkVersion;bytes32[] forkBranch;bytes32[] finalityBranch;bytes32[] executionBranch;bytes32[] executionHashBranch;bytes executionHeader;}
    struct Root{bytes32 stateRoot;uint64 timestamp;uint64 blockNumber;}
    mapping(bytes32=>Root)public headers;
    error InvalidFinality();
    event EthereumFinalized(bytes32 indexed blockHash,bytes32 stateRoot,uint64 timestamp,uint64 number);
    constructor(){require(block.chainid==1);}
    function prove(Proof calldata p)external returns(bytes32 blockHash){
        if(p.beaconTimestamp==0||p.beaconTimestamp>block.timestamp||p.executionHeader.length>4096
            ||p.executionHeader.length==0||p.finalized.slot>p.attested.slot)revert InvalidFinality();
        (bool ok,bytes memory raw)=BEACON_ROOTS.staticcall{gas:100_000}(abi.encode(uint256(p.beaconTimestamp)));
        if(!ok||raw.length!=32||abi.decode(raw,(bytes32))!=_header(p.attested))revert InvalidFinality();
        // Fork.current_version in the 64-leaf BeaconState container. A schema
        // transition cannot reinterpret an arbitrary body field as a block hash.
        if((p.forkVersion!=bytes32(bytes4(0x05000000))&&p.forkVersion!=bytes32(bytes4(0x06000000)))
            ||_branch(p.forkVersion,p.forkBranch,269)!=p.attested.stateRoot
            ||_branch(_header(p.finalized),p.finalityBranch,169)!=p.attested.stateRoot)revert InvalidFinality();
        blockHash=keccak256(p.executionHeader);
        bytes32 payload=_branch(blockHash,p.executionHashBranch,44);
        if(_branch(payload,p.executionBranch,25)!=p.finalized.bodyRoot)revert InvalidFinality();
        RLPReader.RLPItem[] memory h=RLPReader.readList(p.executionHeader);
        if(h.length<16||h.length>24)revert InvalidFinality();
        uint256 time=WitnessRLP.word(h[11]);uint256 number=WitnessRLP.word(h[8]);bytes32 state=bytes32(WitnessRLP.word(h[3]));
        if(time==0||time>p.beaconTimestamp||time>type(uint64).max||number>type(uint64).max||state==0)revert InvalidFinality();
        Root storage old=headers[blockHash];if(old.stateRoot!=0){if(old.stateRoot!=state||old.timestamp!=time)revert InvalidFinality();return blockHash;}
        headers[blockHash]=Root(state,uint64(time),uint64(number));emit EthereumFinalized(blockHash,state,uint64(time),uint64(number));
    }
    function finalizedStateRoot(uint256 chain,bytes32 network,bytes32 blockHash)external view returns(bytes32,uint64){
        if(chain!=1||network!=NETWORK)return(0,0);Root memory r=headers[blockHash];return(r.stateRoot,r.timestamp);
    }
    function _header(BeaconHeader calldata h)private pure returns(bytes32){
        bytes32 a=sha256(abi.encodePacked(_uint64(h.slot),_uint64(h.proposerIndex)));
        bytes32 b=sha256(abi.encodePacked(h.parentRoot,h.stateRoot));
        bytes32 c=sha256(abi.encodePacked(h.bodyRoot,bytes32(0)));
        bytes32 d=sha256(abi.encodePacked(bytes32(0),bytes32(0)));
        return sha256(abi.encodePacked(sha256(abi.encodePacked(a,b)),sha256(abi.encodePacked(c,d))));
    }
    function _uint64(uint64 n)private pure returns(bytes32 out){uint256 value;for(uint256 i;i<8;++i)value|=uint256(uint8(n>>(i*8)))<<(248-i*8);return bytes32(value);}
    function _branch(bytes32 leaf,bytes32[] calldata siblings,uint256 index)private pure returns(bytes32){
        if(siblings.length>16)revert InvalidFinality();
        for(uint256 i;i<siblings.length;++i){if(index<=1)revert InvalidFinality();leaf=index&1==0?sha256(abi.encodePacked(leaf,siblings[i])):sha256(abi.encodePacked(siblings[i],leaf));index>>=1;}
        if(index!=1)revert InvalidFinality();return leaf;
    }
}

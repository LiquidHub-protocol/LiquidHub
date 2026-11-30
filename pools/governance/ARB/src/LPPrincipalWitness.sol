// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {RLPReader} from "../vendor/optimism/rlp/RLPReader.sol";
import {MerkleTrie} from "../vendor/optimism/trie/MerkleTrie.sol";
import {Bytes} from "../vendor/optimism/Bytes.sol";
import {WitnessRLP, WitnessAbsence} from "./ObjectiveWitnessRLP.sol";

interface IIncidentArbSys { function arbBlockHash(uint256 number) external view returns(bytes32); }

/// @notice Narrow positive witness, not a general transaction-trace interpreter.
/// Only canonical native NORMAL withdrawals with an unambiguous LP-principal
/// pass-through qualify. Refunds, fees, rewards and emergency exits cannot qualify.
contract LPPrincipalWitness {
    uint256 public immutable deployedChainId=block.chainid;
    struct Binding {address vault;address manager;address npm;address dex;address token0;address token1;bytes32 vaultCode;bytes32 managerCode;}
    struct Proof {
        bytes header;bytes parentHeader;bytes receipt;uint256 transactionIndex;uint256 tokenIndex;
        bytes[] receiptProof;bytes[] vaultAccountProof;bytes[] sharesProof;
        bytes[] managerAccountProof;bytes[] positionProof;
        bytes[] precedingReceipts;bytes[][] precedingProofs;
    }
    struct Principal {address wallet;uint256 paid;uint256 tokenId;uint256 principal;uint256 decreaseAt;uint256 withdrawAt;}
    mapping(bytes32=>bool) public anchored;
    bytes32 private constant WITHDRAW=keccak256("Withdraw(address,uint256,uint256,uint256)");
    bytes32 private constant TRANSFER=keccak256("Transfer(address,address,uint256)");
    bytes32 private constant DECREASE=keccak256("DecreaseLiquidity(uint256,uint128,uint256,uint256)");
    bytes32 private constant COLLECT=keccak256("Collect(uint256,address,uint256,uint256)");
    bytes32 private constant INCREASE=keccak256("IncreaseLiquidity(uint256,uint128,uint256,uint256)");
    bytes32 private constant DEPOSIT=keccak256("Deposit(address,uint256,uint256,uint256)");
    error InvalidWitness();
    event HeaderAnchored(bytes32 indexed hash,uint256 indexed l2Block);

    function anchor(bytes calldata raw) public returns(bytes32 hash){
        if(block.chainid!=deployedChainId||raw.length>2048)revert InvalidWitness();
        RLPReader.RLPItem[] memory h=RLPReader.readList(raw);
        if(h.length<15||h.length>21)revert InvalidWitness();
        hash=keccak256(raw);
        uint256 number=WitnessRLP.word(h[8]);
        // Nitro exposes L2 hashes through ArbSys. Other EVM chains use their
        // native, recent BLOCKHASH window; older headers must be linked back
        // from an already authenticated child, never supplied as a free root.
        if(block.chainid==42161){if(IIncidentArbSys(address(100)).arbBlockHash(number)!=hash)revert InvalidWitness();}
        else if(number>=block.number||block.number-number>256||blockhash(number)!=hash)revert InvalidWitness();
        anchored[hash]=true;emit HeaderAnchored(hash,WitnessRLP.word(h[8]));
    }

    /// @notice Link older headers to an already authenticated child. Anyone can
    /// backfill in bounded batches; no trusted watcher or arbitrary old root.
    function anchorAncestors(bytes calldata child,bytes[] calldata ancestors) external returns(bytes32 hash){
        if(block.chainid!=deployedChainId||child.length>2048||ancestors.length==0||ancestors.length>64||!anchored[keccak256(child)])revert InvalidWitness();
        RLPReader.RLPItem[] memory h=RLPReader.readList(child);
        if(h.length<15||h.length>21)revert InvalidWitness();
        uint256 number=WitnessRLP.word(h[8]);bytes32 parent=bytes32(WitnessRLP.word(h[0]));
        for(uint256 i;i<ancestors.length;++i){
            if(ancestors[i].length>2048)revert InvalidWitness();hash=keccak256(ancestors[i]);
            if(hash!=parent)revert InvalidWitness();h=RLPReader.readList(ancestors[i]);
            if(h.length<15||h.length>21||number==0||WitnessRLP.word(h[8])+1!=number)revert InvalidWitness();
            number=number-1;parent=bytes32(WitnessRLP.word(h[0]));
        }
        anchored[hash]=true;emit HeaderAnchored(hash,number);
    }

    /// @notice Account identity in an exact local block, independently anchored on this chain.
    function accountAtBlock(address wallet, bytes calldata header, bytes[] calldata proof)
        external view returns (uint64 number, uint64 timestamp, bool eoa)
    {
        RLPReader.RLPItem[] memory h = _identityHeader(header);
        if (!anchored[keccak256(header)]) revert InvalidWitness();
        return (uint64(WitnessRLP.word(h[8])), uint64(WitnessRLP.word(h[11])), _accountEOA(wallet, h, proof));
    }

    /// @notice Last canonical state at or before a Unix boundary, including chains with
    /// several blocks in the same second. The first later child fixes the choice uniquely.
    function accountAtTime(address wallet, uint64 cutoff, bytes calldata header, bytes calldata child, bytes[] calldata proof)
        external view returns (bool)
    {
        RLPReader.RLPItem[] memory h = _identityHeader(header);
        RLPReader.RLPItem[] memory next = _identityHeader(child);
        if (!anchored[keccak256(child)] || bytes32(WitnessRLP.word(next[0])) != keccak256(header)
            || WitnessRLP.word(next[8]) != WitnessRLP.word(h[8]) + 1
            || WitnessRLP.word(h[11]) > cutoff || WitnessRLP.word(next[11]) <= cutoff) revert InvalidWitness();
        return _accountEOA(wallet, h, proof);
    }

    function _identityHeader(bytes calldata header) private view returns (RLPReader.RLPItem[] memory h) {
        if (block.chainid != deployedChainId || header.length > 2048) revert InvalidWitness();
        h = RLPReader.readList(header);
        if (h.length < 15 || h.length > 21 || WitnessRLP.word(h[8]) > type(uint64).max
            || WitnessRLP.word(h[11]) > type(uint64).max) revert InvalidWitness();
    }

    function _accountEOA(address wallet, RLPReader.RLPItem[] memory h, bytes[] calldata proof) private pure returns (bool) {
        if (wallet == address(0)) revert InvalidWitness();
        _bound(proof);
        bytes32 root = bytes32(WitnessRLP.word(h[3]));
        bytes memory key = abi.encodePacked(keccak256(abi.encodePacked(wallet)));
        if (WitnessAbsence.check(key, proof, root)) return true;
        RLPReader.RLPItem[] memory account = RLPReader.readList(MerkleTrie.get(key, proof, root));
        if (account.length != 4) revert InvalidWitness();
        return bytes32(WitnessRLP.word(account[3])) == keccak256("");
    }

    function verify(Proof calldata p,Binding calldata b) external view returns(bytes32 digest){
        if(block.chainid!=deployedChainId||p.header.length>2048||p.parentHeader.length>2048||p.receipt.length==0
            ||p.receipt.length>65536||p.tokenIndex>1||!anchored[keccak256(p.header)])revert InvalidWitness();
        RLPReader.RLPItem[] memory h=RLPReader.readList(p.header);
        RLPReader.RLPItem[] memory parent=RLPReader.readList(p.parentHeader);
        if(h.length<15||h.length>21||parent.length<15||parent.length>21
            ||bytes32(WitnessRLP.word(h[0]))!=keccak256(p.parentHeader)
            ||WitnessRLP.word(parent[8])+1!=WitnessRLP.word(h[8]))revert InvalidWitness();
        _bound(p.receiptProof);
        if(!MerkleTrie.verifyInclusionProof(WitnessRLP.indexKey(p.transactionIndex),p.receipt,p.receiptProof,
            bytes32(WitnessRLP.word(h[5]))))revert InvalidWitness();
        bytes memory raw=p.receipt;
        raw=_receiptBody(raw);
        RLPReader.RLPItem[] memory fields=RLPReader.readList(raw);
        if(fields.length!=4||WitnessRLP.word(fields[0])!=1)revert InvalidWitness();
        RLPReader.RLPItem[] memory logs=WitnessRLP.list(RLPReader.readRawBytes(fields[3]));
        if(logs.length>256)revert InvalidWitness();
        Principal memory principal=_withdrawal(logs,b,p.tokenIndex);
        _noNewShares(p,b.vault,principal.wallet,bytes32(WitnessRLP.word(h[5])),logs);
        bytes32 state=bytes32(WitnessRLP.word(parent[3]));
        bytes32 sharesSlot=keccak256(abi.encode(principal.wallet,uint256(3)));
        if(_storage(state,b.vault,b.vaultCode,p.vaultAccountProof,sharesSlot,p.sharesProof)!=0)revert InvalidWitness();
        bytes32 positionSlot=keccak256(abi.encode(uint256(0),uint256(16)));
        if(_storage(state,b.manager,b.managerCode,p.managerAccountProof,positionSlot,p.positionProof)!=principal.tokenId)revert InvalidWitness();
        _principalPassThrough(logs,b,p.tokenIndex,principal);
        digest=keccak256(abi.encode(keccak256(p.header),p.transactionIndex,keccak256(p.receipt),principal.wallet,principal.tokenId));
    }

    function _noNewShares(Proof calldata p,address vault,address wallet,bytes32 root,RLPReader.RLPItem[] memory selected) private pure {
        if(p.transactionIndex>32||p.precedingReceipts.length!=p.transactionIndex||p.precedingProofs.length!=p.transactionIndex)revert InvalidWitness();
        uint256 total=p.receipt.length;
        for(uint256 i;i<p.transactionIndex;++i){
            bytes memory raw=p.precedingReceipts[i];total+=raw.length;
            if(raw.length==0||raw.length>65536||total>131072)revert InvalidWitness();_bound(p.precedingProofs[i]);
            if(!MerkleTrie.verifyInclusionProof(WitnessRLP.indexKey(i),raw,p.precedingProofs[i],root))revert InvalidWitness();
            bool opDeposit=uint8(raw[0])==0x7e;raw=_receiptBody(raw);
            RLPReader.RLPItem[] memory receipt=RLPReader.readList(raw);
            if(receipt.length!=4&&!(opDeposit&&(receipt.length==5||receipt.length==6)))revert InvalidWitness();
            _noDeposit(WitnessRLP.list(RLPReader.readRawBytes(receipt[3])),vault,wallet);
        }
        _noDeposit(selected,vault,wallet);
    }
    function _receiptBody(bytes memory raw) private pure returns(bytes memory){
        uint8 t=uint8(raw[0]);if(t>=128)return raw;
        // Nitro blocks include system receipts (notably 0x6a) before ordinary
        // user transactions. Their authenticated logs must not be skipped.
        if(!((t>=1&&t<=4)||t==0x64||t==0x65||t==0x66||t==0x68||t==0x69||t==0x6a||t==0x78||t==0x7e))revert InvalidWitness();
        return Bytes.slice(raw,1);
    }
    function _noDeposit(RLPReader.RLPItem[] memory logs,address vault,address wallet) private pure {
        if(logs.length>256)revert InvalidWitness();
        for(uint256 i;i<logs.length;++i){
            (address emitter,RLPReader.RLPItem[] memory topics,)=_log(logs[i]);
            if(emitter==vault&&topics.length==2&&bytes32(WitnessRLP.word(topics[0]))==DEPOSIT&&_topicAddress(topics[1])==wallet)revert InvalidWitness();
        }
    }

    function _withdrawal(RLPReader.RLPItem[] memory logs,Binding calldata b,uint256 tokenIndex)
        private pure returns(Principal memory w){
        uint256 withdrawals;uint256 decreases;
        for(uint256 i;i<logs.length;++i){
            (address emitter,RLPReader.RLPItem[] memory topics,bytes memory data)=_log(logs[i]);
            bytes32 eventId=topics.length==0?bytes32(0):bytes32(WitnessRLP.word(topics[0]));
            if(emitter==b.vault&&eventId==WITHDRAW){
                if(topics.length!=2||data.length!=96||++withdrawals!=1)revert InvalidWitness();
                uint256 amount0;uint256 amount1;uint256 burned;(amount0,amount1,burned)=abi.decode(data,(uint256,uint256,uint256));
                w.wallet=_topicAddress(topics[1]);w.paid=tokenIndex==0?amount0:amount1;w.withdrawAt=i;
                if(w.wallet==address(0)||burned==0||w.paid==0)revert InvalidWitness();
            }
            if(emitter==b.npm&&eventId==INCREASE)revert InvalidWitness();
            if(emitter==b.npm&&eventId==DECREASE){
                if(topics.length!=2||data.length!=96||++decreases!=1)revert InvalidWitness();
                (uint128 liquidity,uint256 a,uint256 c)=abi.decode(data,(uint128,uint256,uint256));
                w.principal=tokenIndex==0?a:c;w.tokenId=WitnessRLP.word(topics[1]);w.decreaseAt=i;
                if(liquidity==0||w.principal==0||w.tokenId==0)revert InvalidWitness();
            }
        }
        if(withdrawals!=1||decreases!=1||w.decreaseAt>=w.withdrawAt||w.paid!=w.principal)revert InvalidWitness();
    }

    function _principalPassThrough(RLPReader.RLPItem[] memory logs,Binding calldata b,uint256 tokenIndex,Principal memory w) private pure {
        address token=tokenIndex==0?b.token0:b.token1;uint256 stage;uint256 collects;
        for(uint256 i=w.decreaseAt+1;i<logs.length;++i){
            (address emitter,RLPReader.RLPItem[] memory topics,bytes memory data)=_log(logs[i]);
            bytes32 id=topics.length==0?bytes32(0):bytes32(WitnessRLP.word(topics[0]));
            if(emitter==b.npm&&id==COLLECT){
                if(topics.length!=2||data.length!=96||WitnessRLP.word(topics[1])!=w.tokenId)revert InvalidWitness();
                (address recipient,uint256 a,uint256 c)=abi.decode(data,(address,uint256,uint256));
                uint256 collectedAmount=tokenIndex==0?a:c;
                if(collectedAmount!=0){if(recipient!=b.manager||collectedAmount!=w.principal||++collects!=1||stage!=1)revert InvalidWitness();}
            }
            if(emitter!=token||id!=TRANSFER)continue;
            if(topics.length!=3||data.length!=32)revert InvalidWitness();
            address from=_topicAddress(topics[1]);address to=_topicAddress(topics[2]);
            bool relevant=from==b.manager||to==b.manager||from==b.vault||to==b.vault||from==b.dex;
            if(!relevant)continue;
            uint256 amount=abi.decode(data,(uint256));
            if(amount!=w.principal||i>=w.withdrawAt)revert InvalidWitness();
            if(stage==0&&from==b.dex&&to==b.manager)stage=1;
            else if(stage==1&&collects==1&&from==b.manager&&to==b.vault)stage=2;
            else if(stage==2&&from==b.vault&&to==w.wallet)stage=3;
            else revert InvalidWitness();
        }
        if(stage!=3||collects!=1)revert InvalidWitness();
    }

    function _storage(bytes32 root,address account,bytes32 codeHash,bytes[] calldata accountProof,bytes32 slot,bytes[] calldata proof)
        private pure returns(uint256){
        _bound(accountProof);_bound(proof);
        bytes memory raw=MerkleTrie.get(abi.encodePacked(keccak256(abi.encodePacked(account))),accountProof,root);
        RLPReader.RLPItem[] memory a=RLPReader.readList(raw);
        if(a.length!=4||bytes32(WitnessRLP.word(a[3]))!=codeHash)revert InvalidWitness();
        bytes32 storageRoot=bytes32(WitnessRLP.word(a[2]));bytes memory key=abi.encodePacked(keccak256(abi.encode(slot)));
        if(WitnessAbsence.check(key,proof,storageRoot))return 0;
        bytes memory value=MerkleTrie.get(key,proof,storageRoot);
        return WitnessRLP.word(RLPReader.toRLPItem(value));
    }
    function _bound(bytes[] calldata proof) private pure {
        if(proof.length>64)revert InvalidWitness();uint256 total;
        for(uint256 i;i<proof.length;++i){total+=proof[i].length;if(proof[i].length>65536)revert InvalidWitness();}
        if(total>131072)revert InvalidWitness();
    }
    function _topicAddress(RLPReader.RLPItem memory item) private pure returns(address){uint256 word=WitnessRLP.word(item);if(word>type(uint160).max)revert InvalidWitness();return address(uint160(word));}
    function _log(RLPReader.RLPItem memory item) private pure returns(address,RLPReader.RLPItem[] memory,bytes memory){
        RLPReader.RLPItem[] memory fields=RLPReader.readList(item);
        if(fields.length!=3)revert InvalidWitness();uint256 emitter=WitnessRLP.word(fields[0]);
        if(emitter>type(uint160).max)revert InvalidWitness();
        return(address(uint160(emitter)),RLPReader.readList(fields[1]),RLPReader.readBytes(fields[2]));
    }
}

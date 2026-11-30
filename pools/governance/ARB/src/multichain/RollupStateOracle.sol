// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {EthereumFinalityOracle} from "./EthereumFinalityOracle.sol";
import {FinalizedStateProofVerifier} from "../FinalizedStateProofVerifier.sol";
import {RLPReader} from "../../vendor/optimism/rlp/RLPReader.sol";
import {WitnessRLP} from "../ObjectiveWitnessRLP.sol";
import {GovernanceCCIPMessage, IGovernanceCCIPRouter} from "../GovernanceChainReceiver.sol";

interface IOPFinalizedAnchor {
    function anchorGame() external view returns (address);
    function isGameClaimValid(address game) external view returns (bool);
    function getAnchorRoot() external view returns (bytes32, uint256);
}

interface INitroConfirmedAnchor {
    function latestConfirmed() external view returns (bytes32);
}

/// @notice Fixed L1 observers: the source policy identifies a real consensus
/// anchor, never a candidate's own endpoint. A later finalized Ethereum proof
/// must include this contract's own immutable observation before it is relayed.
contract RollupStateOracle {
    mapping(bytes32 => bytes32) public commitments; // Slot zero, proof ABI.
    mapping(bytes32 => Root) private _observations;
    mapping(bytes32 => bool) public dispatched;
    EthereumFinalityOracle public immutable ethereum;
    FinalizedStateProofVerifier public immutable verifier;
    address public immutable router;

    struct Source {
        uint256 chain;
        bytes32 network;
        uint8 kind;
        address anchor;
        bytes32 codeHash;
    }

    struct Root {
        Source source;
        bytes32 blockHash;
        bytes32 stateRoot;
        uint64 number;
        uint64 timestamp;
        uint64 observedAt;
        address game;
        bool revoked;
    }

    struct NitroState {
        bytes32[2] hashes;
        uint64[2] positions;
        uint8 machineStatus;
        bytes32 historyRoot;
    }
    error InvalidRoot();
    event RootObserved(bytes32 indexed key, bytes32 commitment, uint256 indexed chain, bytes32 indexed blockHash);

    constructor(EthereumFinalityOracle ethereum_, address router_) {
        require(block.chainid == 1 && address(ethereum_).code.length != 0 && router_.code.length != 0);
        ethereum = ethereum_;
        verifier = new FinalizedStateProofVerifier(ethereum_);
        router = router_;
    }

    function policyHash(Source memory source) public pure returns (bytes32) {
        return keccak256(abi.encode(source));
    }

    function rootKey(Root memory r) public pure returns (bytes32) {
        return keccak256(abi.encode(policyHash(r.source), r.blockHash, r.revoked));
    }

    function observeOpStack(Source calldata source, bytes calldata header, bytes32 messagePasserRoot)
        external
        returns (Root memory r)
    {
        if (
            source.kind != 1 || source.chain == 0 || source.chain == 1 || source.network == 0
                || source.anchor.codehash != source.codeHash || source.anchor.code.length == 0
        ) revert InvalidRoot();
        IOPFinalizedAnchor anchor = IOPFinalizedAnchor(source.anchor);
        address game = anchor.anchorGame();
        if (game == address(0) || !anchor.isGameClaimValid(game)) revert InvalidRoot();
        (bytes32 claim, uint256 height) = anchor.getAnchorRoot();
        r = _header(source, header);
        r.game = game;
        if (
            height != r.number
                || claim != keccak256(abi.encode(bytes32(0), r.stateRoot, messagePasserRoot, r.blockHash))
        ) {
            revert InvalidRoot();
        }
        return _write(r);
    }

    function observeNitro(
        Source calldata source,
        bytes calldata header,
        bytes32 parent,
        NitroState calldata afterState,
        bytes32 inboxAccumulator
    ) external returns (Root memory r) {
        if (
            source.kind != 2 || source.chain == 0 || source.chain == 1 || source.network == 0
                || source.anchor.codehash != source.codeHash || source.anchor.code.length == 0
                || afterState.machineStatus != 1
        ) revert InvalidRoot();
        r = _header(source, header);
        bytes32 assertion = keccak256(abi.encodePacked(parent, keccak256(abi.encode(afterState)), inboxAccumulator));
        if (afterState.hashes[0] != r.blockHash || INitroConfirmedAnchor(source.anchor).latestConfirmed() != assertion)
        {
            revert InvalidRoot();
        }
        return _write(r);
    }

    function observeEthereum(bytes32 hash) external returns (Root memory r) {
        (bytes32 state, uint64 finalizedTimestamp, uint64 number) = ethereum.headers(hash);
        if (state == 0) revert InvalidRoot();
        r = Root(
            Source(1, ethereum.NETWORK(), 0, address(ethereum), address(ethereum).codehash),
            hash,
            state,
            number,
            finalizedTimestamp,
            uint64(block.timestamp),
            address(0),
            false
        );
        return _write(r);
    }

    function observeOpRevocation(Root calldata old) external returns (Root memory r) {
        if (
            old.source.kind != 1 || old.revoked || commitments[rootKey(old)] != keccak256(abi.encode(old))
                || old.game == address(0) || old.source.anchor.codehash != old.source.codeHash
                || IOPFinalizedAnchor(old.source.anchor).isGameClaimValid(old.game)
        ) revert InvalidRoot();
        r = old;
        r.revoked = true;
        r.observedAt = uint64(block.timestamp);
        return _write(r);
    }

    function _header(Source calldata source, bytes calldata header) private view returns (Root memory r) {
        if (header.length == 0 || header.length > 4096) revert InvalidRoot();
        RLPReader.RLPItem[] memory h = RLPReader.readList(header);
        if (h.length < 15 || h.length > 24) revert InvalidRoot();
        uint256 time = WitnessRLP.word(h[11]);
        uint256 number = WitnessRLP.word(h[8]);
        if (time == 0 || time > block.timestamp || time > type(uint64).max || number > type(uint64).max) {
            revert InvalidRoot();
        }
        r = Root(
            source,
            keccak256(header),
            bytes32(WitnessRLP.word(h[3])),
            uint64(number),
            uint64(time),
            uint64(block.timestamp),
            address(0),
            false
        );
        if (r.stateRoot == 0) revert InvalidRoot();
    }

    function observation(bytes32 key) external view returns (Root memory) {
        return _observations[key];
    }

    function _write(Root memory r) private returns (Root memory) {
        bytes32 key = rootKey(r);
        bytes32 old = commitments[key];
        if (old != 0) {
            Root memory recorded = _observations[key];
            // Caller timing cannot manufacture a new observation of the same
            // root. Preserve the first finalized preimage for relay/retries.
            r.observedAt = recorded.observedAt;
            r.game = recorded.game;
            if (old != keccak256(abi.encode(r))) revert InvalidRoot();
            return recorded;
        }
        commitments[key] = keccak256(abi.encode(r));
        _observations[key] = r;
        emit RootObserved(key, commitments[key], r.source.chain, r.blockHash);
        return r;
    }

    function _assertFinalized(Root calldata r, FinalizedStateProofVerifier.State calldata s, bytes[] calldata proof)
        private
        view
    {
        if (
            s.chainId != 1 || s.network != ethereum.NETWORK() || s.account != address(this)
                || s.codeHash != address(this).codehash
        ) {
            revert InvalidRoot();
        }
        (uint256 value, uint64 finalizedTimestamp) = verifier.storageValue(s, keccak256(abi.encode(rootKey(r), uint256(0))), proof);
        if (bytes32(value) != keccak256(abi.encode(r)) || finalizedTimestamp < r.observedAt) revert InvalidRoot();
    }

    function _message(Root calldata r, uint256 destination, address receiver)
        private
        pure
        returns (GovernanceCCIPMessage.Outbound memory m)
    {
        m.receiver = abi.encode(receiver);
        m.data = abi.encode(destination, receiver, r);
        m.tokenAmounts = new GovernanceCCIPMessage.TokenAmount[](0);
        m.feeToken = address(0);
        m.extraArgs = abi.encodePacked(bytes4(0xa69dd4aa), uint32(r.revoked ? 1800000 : 600000), bytes4(0), bytes7(0));
    }

    function quote(Root calldata r, uint256 destination, uint64 selector, address receiver)
        external
        view
        returns (uint256)
    {
        return IGovernanceCCIPRouter(router).getFee(selector, _message(r, destination, receiver));
    }

    function relayKey(Root calldata r, uint256 destination, uint64 selector, address receiver)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(policyHash(r.source), r.blockHash, r.revoked, destination, selector, receiver));
    }

    function relay(
        Root calldata r,
        FinalizedStateProofVerifier.State calldata s,
        bytes[] calldata proof,
        uint256 destination,
        uint64 selector,
        address receiver
    ) external payable returns (bytes32) {
        _assertFinalized(r, s, proof);
        bytes32 key = relayKey(r, destination, selector, receiver);
        if (dispatched[key]) revert InvalidRoot();
        if (destination == 0 || receiver == address(0) || !IGovernanceCCIPRouter(router).isChainSupported(selector)) {
            revert InvalidRoot();
        }
        GovernanceCCIPMessage.Outbound memory message = _message(r, destination, receiver);
        uint256 fee = IGovernanceCCIPRouter(router).getFee(selector, message);
        if (msg.value != fee) revert InvalidRoot();
        dispatched[key] = true;
        return IGovernanceCCIPRouter(router).ccipSend{value: fee}(selector, message);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {
    FinalizedStateProofVerifier as V,
    ICanonicalFinalizedRoots
} from "liquidhub-governance/FinalizedStateProofVerifier.sol";

/// Two independent forks cannot finalize each other's locally executed blocks.
/// Only the consensus root delivery is supplied here. The native verifier decodes
/// account and storage proofs against values read from the other fork's contracts.
contract CommissionForkRoots is ICanonicalFinalizedRoots {
    struct Root {
        bytes32 network;
        bytes32 state;
        uint64 timestamp;
    }
    mapping(bytes32 => Root) private _roots;

    function receiveRoot(bytes32 network, bytes32 state, uint64 timestamp) external returns (bytes32 id) {
        id = keccak256(abi.encode(uint256(8453), network, state, timestamp));
        _roots[id] = Root(network, state, timestamp);
    }

    function finalizedStateRoot(uint256 chain, bytes32 network, bytes32 id) public view returns (bytes32, uint64) {
        Root memory root = _roots[id];
        require(chain == 8453 && network == root.network && root.state != 0);
        return (root.state, root.timestamp);
    }

    function irrevocableReceiptRoot(uint256 chain, bytes32 network, bytes32 id) external view returns (bool) {
        (bytes32 state,) = finalizedStateRoot(chain, network, id);
        return state != 0;
    }
}

library CommissionForkProofs {
    struct Account {
        address subject;
        bytes32 runtime;
        bytes32 slot;
        bytes32 value;
    }

    struct Proof {
        V.State state;
        bytes[] storageProof;
    }

    function _rlp(bytes memory data, bool list) private pure returns (bytes memory) {
        uint256 n = data.length;
        if (!list && n == 1 && uint8(data[0]) < 128) return data;
        uint8 base = list ? 192 : 128;
        if (n <= 55) return bytes.concat(bytes1(base + uint8(n)), data);
        require(n <= 255);
        return bytes.concat(bytes1(base + 56), bytes1(uint8(n)), data);
    }

    function _leaf(bytes32 key, uint256 depth, bytes memory data, bool terminal) private pure returns (bytes memory) {
        return _rlp(bytes.concat(_rlp(_path(key, depth, 64, terminal), false), _rlp(data, false)), true);
    }

    function _digit(bytes32 key, uint256 i) private pure returns (uint8) {
        return (uint8(key[i / 2]) >> (i % 2 == 0 ? 4 : 0)) & 15;
    }

    function _path(bytes32 key, uint256 start, uint256 end, bool terminal) private pure returns (bytes memory path) {
        uint256 count = end - start;
        path = new bytes(1 + count / 2);
        path[0] = bytes1(uint8((terminal ? 32 : 0) + (count % 2) * 16));
        if (count % 2 != 0) path[0] |= bytes1(_digit(key, start++));
        for (uint256 i = 1; start < end; ++i) {
            path[i] = bytes1(_digit(key, start) * 16 + _digit(key, start + 1));
            start += 2;
        }
    }

    function _account(Account memory a) private pure returns (bytes memory value, bytes[] memory nodes) {
        bytes32 storageRoot = keccak256(hex"80");
        nodes = new bytes[](a.value == 0 ? 0 : 1);
        if (a.value != 0) {
            uint256 start;
            while (a.value[start] == 0) ++start;
            bytes memory number = new bytes(32 - start);
            for (uint256 i; i < number.length; ++i) {
                number[i] = a.value[start + i];
            }
            nodes[0] = _leaf(keccak256(abi.encode(a.slot)), 0, _rlp(number, false), true);
            storageRoot = keccak256(nodes[0]);
        }
        value = bytes.concat(hex"f8448080a0", storageRoot, hex"a0", a.runtime);
    }

    function single(CommissionForkRoots roots, bytes32 network, uint64 timestamp, Account memory a)
        internal
        returns (Proof memory p)
    {
        bytes memory account;
        (account, p.storageProof) = _account(a);
        bytes[] memory nodes = new bytes[](1);
        nodes[0] = _leaf(keccak256(abi.encodePacked(a.subject)), 0, account, true);
        p.state = V.State(
            8453, network, roots.receiveRoot(network, keccak256(nodes[0]), timestamp), a.subject, a.runtime, nodes
        );
    }

    function pair(CommissionForkRoots roots, bytes32 network, uint64 timestamp, Account memory a, Account memory b)
        internal
        returns (Proof memory x, Proof memory y)
    {
        require(a.subject != b.subject);
        bytes32 ka = keccak256(abi.encodePacked(a.subject));
        bytes32 kb = keccak256(abi.encodePacked(b.subject));
        uint256 common;
        while (_digit(ka, common) == _digit(kb, common)) ++common;
        bytes memory av;
        bytes memory bv;
        (av, x.storageProof) = _account(a);
        (bv, y.storageProof) = _account(b);
        bytes memory la = _leaf(ka, common + 1, av, true);
        bytes memory lb = _leaf(kb, common + 1, bv, true);
        bytes memory children;
        for (uint256 i; i < 16; ++i) {
            if (i == _digit(ka, common)) children = bytes.concat(children, hex"a0", keccak256(la));
            else if (i == _digit(kb, common)) children = bytes.concat(children, hex"a0", keccak256(lb));
            else children = bytes.concat(children, hex"80");
        }
        bytes memory branch = _rlp(bytes.concat(children, hex"80"), true);
        bytes[] memory pa = new bytes[](common == 0 ? 2 : 3);
        bytes[] memory pb = new bytes[](pa.length);
        if (common != 0) {
            pa[0] = _rlp(bytes.concat(_rlp(_path(ka, 0, common, false), false), hex"a0", keccak256(branch)), true);
            pb[0] = pa[0];
        }
        pa[pa.length - 2] = branch;
        pb[pb.length - 2] = branch;
        pa[pa.length - 1] = la;
        pb[pb.length - 1] = lb;
        bytes32 id = roots.receiveRoot(network, keccak256(pa[0]), timestamp);
        x.state = V.State(8453, network, id, a.subject, a.runtime, pa);
        y.state = V.State(8453, network, id, b.subject, b.runtime, pb);
    }
}

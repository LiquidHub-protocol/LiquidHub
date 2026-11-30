// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {RLPReader} from "../vendor/optimism/rlp/RLPReader.sol";
import {MerkleTrie} from "../vendor/optimism/trie/MerkleTrie.sol";
import {Bytes} from "../vendor/optimism/Bytes.sol";

/// @dev Bounded witness helpers. Upstream RLPReader has a 32-item list limit;
/// actual receipts in the dataset contain up to 43 logs. Iterate the list with
/// bounded input bytes instead of truncating it or changing the vendored source.
library WitnessRLP {
    function word(RLPReader.RLPItem memory item) internal pure returns (uint256 value) {
        bytes memory data = RLPReader.readBytes(item);
        require(data.length <= 32, "word length");
        for (uint256 i; i < data.length; ++i) {
            value = (value << 8) | uint8(data[i]);
        }
    }

    function indexKey(uint256 n) internal pure returns (bytes memory) {
        if (n == 0) return hex"80";
        if (n < 128) return abi.encodePacked(uint8(n));
        uint256 length;
        for (uint256 v = n; v != 0; v >>= 8) {
            ++length;
        }
        bytes memory result = new bytes(length + 1);
        result[0] = bytes1(uint8(128 + length));
        for (uint256 i; i < length; ++i) {
            result[length - i] = bytes1(uint8(n >> (8 * i)));
        }
        return result;
    }

    function list(bytes memory raw) internal pure returns (RLPReader.RLPItem[] memory result) {
        require(raw.length != 0 && raw.length <= 65536, "bounded RLP");
        (uint256 offset, uint256 size, bool isList) = span(raw, 0);
        require(isList && offset + size == raw.length, "list");
        uint256 cursor = offset;
        uint256 count;
        while (cursor < raw.length) {
            (uint256 prefix, uint256 length,) = span(raw, cursor);
            cursor += prefix + length;
            ++count;
        }
        require(cursor == raw.length && count <= 2048, "list bounds");
        result = new RLPReader.RLPItem[](count);
        cursor = offset;
        for (uint256 i; i < count; ++i) {
            (uint256 prefix, uint256 length,) = span(raw, cursor);
            uint256 ptr;
            assembly ("memory-safe") {
                ptr := add(add(raw, 32), cursor)
            }
            result[i] = RLPReader.RLPItem(prefix + length, RLPReader.MemoryPointer.wrap(ptr));
            cursor += prefix + length;
        }
    }

    function span(bytes memory raw, uint256 pos) private pure returns (uint256 off, uint256 size, bool isList) {
        require(pos < raw.length, "RLP end");
        uint8 p = uint8(raw[pos]);
        if (p < 128) return (0, 1, false);
        isList = p >= 192;
        uint256 base = isList ? 192 : 128;
        if (p < base + 56) {
            off = 1;
            size = p - base;
        } else {
            uint256 n = p - base - 55;
            require(n <= 8 && pos + n < raw.length && raw[pos + 1] != 0, "RLP long");
            for (uint256 i; i < n; ++i) {
                size = size * 256 + uint8(raw[pos + 1 + i]);
            }
            require(size >= 56, "RLP canonical");
            off = 1 + n;
        }
        require(pos + off + size <= raw.length, "RLP size");
        if (!isList && size == 1) require(uint8(raw[pos + off]) >= 128, "RLP single");
    }
}

/// @dev Inclusion uses unchanged Optimism code. This separate absence routine
/// proves absence at the first divergent compact path or empty branch. All nodes
/// must hash/link to the authenticated root and the divergence must end the proof.
library WitnessAbsence {
    bytes32 internal constant EMPTY = keccak256(hex"80");

    function check(bytes memory rawKey, bytes[] memory proof, bytes32 root) internal pure returns (bool) {
        if (root == EMPTY) return proof.length == 0;
        require(rawKey.length != 0 && proof.length != 0 && proof.length <= 64, "absence bounds");
        bytes memory key = Bytes.toNibbles(rawKey);
        bytes memory expected = abi.encodePacked(root);
        uint256 cursor;
        for (uint256 i; i < proof.length; ++i) {
            bytes memory node = proof[i];
            require(node.length <= 65536, "node size");
            if (i == 0 || node.length >= 32) {
                require(Bytes.equal(expected, abi.encodePacked(keccak256(node))), "absence hash");
            } else {
                require(Bytes.equal(expected, node), "absence inline");
            }
            RLPReader.RLPItem[] memory fields = RLPReader.readList(node);
            if (fields.length == 17) {
                if (cursor == key.length) {
                    return RLPReader.readBytes(fields[16]).length == 0 && i + 1 == proof.length;
                }
                RLPReader.RLPItem memory next = fields[uint8(key[cursor++])];
                expected = next.length < 32 ? RLPReader.readRawBytes(next) : RLPReader.readBytes(next);
                if (keccak256(expected) == keccak256(hex"80")) return i + 1 == proof.length;
            } else {
                require(fields.length == 2, "absence shape");
                bytes memory path = Bytes.toNibbles(RLPReader.readBytes(fields[0]));
                require(path.length >= 2 && uint8(path[0]) <= 3, "absence compact");
                uint256 offset = 2 - uint8(path[0]) % 2;
                require(offset != 2 || path[1] == 0, "absence padding");
                uint256 length = path.length - offset;
                bool equal = length <= key.length - cursor;
                for (uint256 j; equal && j < length; ++j) {
                    equal = path[offset + j] == key[cursor + j];
                }
                bool leaf = uint8(path[0]) >= 2;
                if (!equal || (leaf && length != key.length - cursor)) return i + 1 == proof.length;
                if (leaf) return false;
                require(length != 0, "empty extension");
                cursor += length;
                expected = fields[1].length < 32 ? RLPReader.readRawBytes(fields[1]) : RLPReader.readBytes(fields[1]);
            }
        }
        return false;
    }
}

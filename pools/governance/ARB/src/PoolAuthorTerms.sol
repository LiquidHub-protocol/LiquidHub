// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

/// @notice Fixed-width extension to an approved configuration. Its hash is
/// already committed by the vote and authenticated on the destination chain.
library PoolAuthorTerms {
    bytes32 internal constant MARKER = keccak256("LIQUIDHUB_POOL_AUTHOR_V1");
    uint256 internal constant COVERAGE = 3 days;

    struct Terms {
        address beneficiary;
        address keeper;
        uint256 nativeGasBudget;
    }

    error InvalidAuthorTerms();
    error KeeperNotReady();

    function read(bytes memory raw) internal pure returns (Terms memory t) {
        if (raw.length < 128) return t;
        bytes32 marker;
        uint256 beneficiary;
        uint256 keeper;
        uint256 budget;
        assembly ("memory-safe") {
            let end := add(add(raw, 32), mload(raw))
            marker := mload(sub(end, 32))
            beneficiary := mload(sub(end, 128))
            keeper := mload(sub(end, 96))
            budget := mload(sub(end, 64))
        }
        if (marker != MARKER) return t;
        if (beneficiary == 0 || keeper == 0 || budget == 0 ||
            beneficiary > type(uint160).max || keeper > type(uint160).max) revert InvalidAuthorTerms();
        t.beneficiary = address(uint160(beneficiary));
        t.keeper = address(uint160(keeper));
        t.nativeGasBudget = budget;
    }

    function canonical(bytes memory raw, bytes memory base) internal pure returns (bool) {
        Terms memory terms = read(raw);
        if (raw.length != base.length + (terms.keeper == address(0) ? 0 : 128)) return false;
        bytes32 prefix;
        assembly ("memory-safe") { prefix := keccak256(add(raw,32),mload(base)) }
        return prefix == keccak256(base);
    }

    function proofSlot(bytes32 configurationHash, address keeper, bytes32 reportDigest) internal pure returns (bytes32) {
        return keccak256(abi.encode(MARKER, configurationHash, keeper, reportDigest));
    }

    function requireFresh(uint256 observed) internal view {
        if (observed == 0 || observed > block.timestamp || block.timestamp - observed >= COVERAGE) revert KeeperNotReady();
    }
}

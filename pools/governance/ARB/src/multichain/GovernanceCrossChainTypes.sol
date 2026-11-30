// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice Canonical messages are commitments to contract history, not balances
/// supplied by an indexer. Unix times are used across chains; block numbers are local.
library GovernanceCrossChainTypes {
    uint64 internal constant EPOCH = 15 minutes;
    bytes32 internal constant EXPOSURE_DOMAIN = keccak256("LIQUIDHUB_EXPOSURE_CHECKPOINT_V1");
    bytes32 internal constant ELIGIBILITY_DOMAIN = keccak256("LIQUIDHUB_ELIGIBILITY_PERIOD_V1");
    bytes32 internal constant REBATE_IDENTITY_DOMAIN = keccak256("LIQUIDHUB_REBATE_IDENTITY_V1");

    struct Exposure {
        uint64 checkpointTime;
        uint64 revision;
        uint64 generation;
        uint256 credited;
        uint256 value;
        uint256 matured;
        bool valid;
        uint64 zeroSeconds;
    }

    struct Eligibility {
        address wallet;
        uint64 from;
        uint64 until;
        uint64 epoch;
        bool eligible;
    }

    function exposureKey(address wallet, uint64 checkpointTime) internal pure returns (bytes32) {
        return keccak256(abi.encode(EXPOSURE_DOMAIN, wallet, checkpointTime));
    }

    function eligibilityKey(address wallet, uint64 from, uint64 until) internal pure returns (bytes32) {
        return keccak256(abi.encode(ELIGIBILITY_DOMAIN, wallet, from, until));
    }

    function rebateIdentityKey(Eligibility memory x) internal pure returns (bytes32) {
        return keccak256(abi.encode(REBATE_IDENTITY_DOMAIN, x.wallet, x.from, x.until, x.epoch));
    }

    function rebateIdentityHash(uint256 chain, bytes32 network, address journal, Eligibility memory x, bool portable)
        internal pure returns (bytes32)
    {
        return keccak256(abi.encode(REBATE_IDENTITY_DOMAIN, chain, network, journal, x, portable));
    }

    function exposureHash(uint256 chain, bytes32 network, address journal, address wallet, Exposure memory x)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(EXPOSURE_DOMAIN, chain, network, journal, wallet, x));
    }

    function eligibilityHash(uint256 chain, bytes32 network, address journal, Eligibility memory x)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(ELIGIBILITY_DOMAIN, chain, network, journal, x));
    }
}

interface ICanonicalExposureHistory {
    function historicalExposure(address wallet, uint64 timestamp)
        external
        view
        returns (GovernanceCrossChainTypes.Exposure memory);
    function exposureRevision(address wallet) external view returns (uint64);
    function refresh(address wallet) external;
    function snapshot(address wallet) external view returns (uint256, bool, uint64, uint64);
    function nativeSnapshot(address wallet) external view returns (uint256, bool, uint64, uint64);
    function nativeVotingRevision() external view returns (uint64);
    function nativeVotingCapitalAt(address wallet, uint64 revision, uint64 timestamp)
        external
        view
        returns (uint256, bool);
    function nativeInsufficiencyReachedAt(address wallet, uint64 target) external view returns (uint64);
    function nativeInsufficientAtTime(address wallet, uint64 timestamp) external view returns (uint64);
    function votingRevision() external view returns (uint64);
    function votingCapitalAt(address wallet, uint64 revision, uint64 timestamp) external view returns (uint256, bool);
    function insufficiencyReachedAt(address wallet, uint64 target) external view returns (uint64);
    function insufficientAtTime(address wallet, uint64 timestamp) external view returns (uint64);
}

interface ICanonicalEligibilityHistory {
    function eligibleThroughoutTime(address wallet, uint64 from, uint64 until) external view returns (bool);
    function timeHistory() external view returns (address);
    function memberSeat(address wallet) external view returns (uint256);
    function membershipEpoch(uint256 seat) external view returns (uint64);
}

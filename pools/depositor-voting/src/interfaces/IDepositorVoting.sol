// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice IDs are shared by every chain/model; a future model may support only a subset.
/// 0 minEdgeBps; 1 rebalanceCooldownSeconds; 2 learningInfluenceBps;
/// 3 maxSkewBps; 4 operationalHfBufferBps (DN only).
interface IDepositorParameterTarget {
    function depositorVoting() external view returns (address);
    function depositorConfigurationRevision() external view returns (uint256);
    function depositorParameter(uint8 parameter)
        external
        view
        returns (uint32 current, uint32 minimum, uint32 maximum, uint32 step);
    function applyDepositorParameter(uint8 parameter, uint32 value, uint256 expectedRevision) external;
}

interface IDepositorHedgeTarget {
    function depositorHfTargetCompatible(uint32 buffer) external view returns (bool);
}

interface IDepositorStrategyTarget is IDepositorParameterTarget {
    function owner() external view returns (address);
    function rangeManager() external view returns (address);
    function hedgeManager() external view returns (address);
    function profile() external view returns (uint8);
    function invalidateDepositorDecision(uint256 expectedRevision) external;
    /// Recompute the decision for the applied revision. The voting caller does not collect a keeper bounty.
    /// Each engine returns its native decision; the ballot only needs success or reversion.
    function checkpointMarketState() external;
}

interface IDepositorPoolRegistry {
    function requireHfDepositFloor(address vault) external view;
    /// @dev True only for an authenticated installation or admitted canonical pool, including
    /// Retiring pools. An instance may not replace another instance's bindings or model ID.
    function isDepositorVotingPool(address vault, address engine, address hedge, bytes32 modelId)
        external
        view
        returns (bool);
}

interface IDepositorSharesProducer {
    function depositorVoting() external view returns (address);
    function totalShares() external view returns (uint256);
}

interface IDepositorSharesJournal {
    /// @notice Must be called synchronously by the registered Vault on EVERY invested-share mutation,
    /// including emergency burns. Pending deposits and permanently burned/technical shares are excluded.
    function recordShares(address wallet, uint256 newBalance) external;
}

/// @notice Immutable official pool bindings used only at registration to exclude technical accounts.
interface IDepositorTechnicalAddresses {
    function treasuryAddress() external view returns (address);
    function botModule() external view returns (address);
    function feeRebate() external view returns (address);
}

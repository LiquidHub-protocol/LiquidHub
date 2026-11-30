// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTypes} from "../GovernanceTypes.sol";

interface IGovernancePositionSource {
    function getCurrentPortfolioValue() external view returns (uint256 valueUsdE8);
    function totalShares() external view returns (uint256);
    function rangeManager() external view returns (address);
    function checkpointAccountingBusy() external view returns (bool);
    function governanceExposureJournal() external view returns (address);
}

interface IGovernanceExposureJournal {
    function recordExposure(address wallet, uint256 sharesAfter, uint256 creditedUsdE8, bool withdrawal) external;
    function refresh(address wallet) external;
    function applicationFunded(address wallet) external view returns (bool);
    function snapshot(address wallet)
        external
        view
        returns (uint256 valueUsdE8, bool valid, uint64 generation, uint64 insufficientSeconds);
    function insufficiencyReachedAt(address wallet, uint64 targetCounter) external view returns (uint64 timestamp);
    function insufficientAtTime(address wallet, uint64 timestamp) external view returns (uint64 counter);
}

interface ITechnicalGovernance {
    function isEligibleMember(address wallet) external view returns (bool);
    function eligibleThroughout(address wallet, uint64 startBlock, uint64 endBlock) external view returns (bool);
    function eligibleThroughoutPeriod(
        address wallet,
        uint64 startBlock,
        uint64 endBlock,
        uint64 startTimestamp,
        uint64 endTimestamp
    ) external view returns (bool);
    function membershipEpoch(address wallet) external view returns (uint64);
    function activeMemberCount() external view returns (uint256);
    function memberSeat(address wallet) external view returns (uint256);
}

interface IGovernanceLifecycleRegistry {
    function sealProtocolBootstrap() external;
    function configureProtocol(address localVoting, address catalogue, address exposureJournal) external;
    function registerBootstrapVault(
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 interfaceVersion
    ) external;
    function installApprovedVault(
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 interfaceVersion
    ) external;
    function activeVaultCount() external view returns (uint256);
    function isCanonicalActive(address vault) external view returns (bool);
    function recordCapacityChange(address vault) external;
    function requireDepositFloor(address vault) external view;
    function reserveClosure(address vault, bytes32 decisionId) external;
    function governanceRetire(address vault, bytes32 decisionId) external;
    function governanceFinalizeRetired(address vault) external;
    function noInvestableSources() external view returns (bool);
}

interface IGovernanceBountyRecipient {
    function payGovernanceBounty(uint8 category, bytes32 actionKey, address executor) external returns (uint256 paid);
}

interface IPoolCatalogue {
    function applyGovernanceAction(
        GovernanceTypes.Action action,
        bytes calldata payload,
        bytes32 decisionId,
        uint64 eta
    ) external;
    function model(bytes32 modelId)
        external
        view
        returns (GovernanceTypes.ModelPublication memory publication, bool admitted, uint64 admission);
    function authorization(bytes32 instanceId) external view returns (GovernanceTypes.InstanceAuthorization memory);
    function assertCanStart(bytes32 instanceId) external view returns (GovernanceTypes.InstanceAuthorization memory);
    function assertCanContinue(bytes32 instanceId) external view returns (GovernanceTypes.InstanceAuthorization memory);
    function reserve(bytes32 instanceId, bytes32 suiteId, address firstComponent) external;
    function activate(bytes32 instanceId, address vault, bytes32 installationHash) external;
    function recordFinalizedInstallation(bytes32 instanceId, address vault) external;
    function isPreparingTreasurySource(bytes32 instanceId, address factory, address vault) external view returns (bool);
}

interface IApprovedPoolFactory {
    function protocolId() external view returns (bytes32);
    function governance() external view returns (address);
    function catalogue() external view returns (address);
    function founder() external view returns (address);
    function predictedVault(bytes32 instanceId, bytes32 suiteId) external view returns (address);
    function verifyFirstComponent(bytes32 instanceId, bytes32 suiteId, address component) external view returns (bool);
    function verifyInstallation(bytes32 instanceId, address vault, bytes32 installationHash)
        external
        view
        returns (bool);
}

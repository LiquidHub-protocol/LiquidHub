// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {GovernanceChainGateway as Gateway} from "liquidhub-governance/GovernanceChainGateway.sol";
import {RemoteNetworkTypes as N} from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {CanonicalComponentDeployer} from "liquidhub-governance/multichain/CanonicalComponentDeployer.sol";
import {CanonicalFinalityStore} from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {RollupStateOracle} from "liquidhub-governance/multichain/RollupStateOracle.sol";
import {FinalizedStateProofVerifier} from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {GovernanceExposureJournal} from "liquidhub-governance/GovernanceExposureJournal.sol";
import {GovernanceAdmissionRegistry} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {GovernanceEligibilityMirror} from "liquidhub-governance/multichain/GovernanceEligibilityMirror.sol";
import {FinalizedCheckpointReceiver} from "liquidhub-governance/multichain/FinalizedCheckpointReceiver.sol";
import {GovernanceCheckpointJournal} from "liquidhub-governance/multichain/GovernanceCheckpointJournal.sol";
import {IPoolCatalogue,IGovernanceLifecycleRegistry,IApprovedPoolFactory} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {IObjectivePoolSafety} from "liquidhub-governance/interfaces/IObjectivePoolSafety.sol";
import {FactoryTypes as F,IPoolSuiteValidator} from "../FactoryTypes.sol";
import {ApprovedPoolFactory} from "../ApprovedPoolFactory.sol";
import {PoolSuiteInstaller} from "../PoolSuiteInstaller.sol";

interface IRemoteTreasury {
    function acceptOwnership()external;
    function owner()external view returns(address);
    function company()external view returns(address);
    function rescueSafe()external view returns(address);
    function usdc()external view returns(address);
    function wrappedNative()external view returns(address);
    function configurationSealed()external view returns(bool);
    function setWrappedNative(address)external;
    function setSwapFeed(address,address,uint16,uint32)external;
    function setSwapPoolFee(address,uint24)external;
    function swapRouter()external view returns(address);
    function setPublicConversion(address,uint256,uint256,uint64)external;
    function sealAsset(address)external;
    function installGovernancePolicy(address,address,address)external;
    function finalizePublicBootstrap(address)external;
    function revenueSourceSealed(address)external view returns(bool);
    function sourceOf(address)external view returns(address);
    function setKeeperBounty(bool,uint256)external;
    function setKeeperBountyDailyCap(uint256)external;
    function setStrategyCheckpointBounty(bool,uint256)external;
    function setStrategyCheckpointBountyDailyCap(uint256)external;
    function setHedgeBounty(bool,uint256)external;
    function setHedgeBountyDailyCap(uint256)external;
    function setDepositBounty(bool,uint256)external;
    function setDepositBountyLimits(uint64,uint64,uint256)external;
    function setConversionBounty(bool,uint256)external;
    function setConversionBountyCooldown(uint64,uint16)external;
}
interface IRemoteToken {function decimals()external view returns(uint8);}
interface IRemoteSafe {
    function getOwners()external view returns(address[]memory);
    function getThreshold()external view returns(uint256);
    function getModulesPaginated(address,uint256)external view returns(address[]memory,address);
    function getStorageAt(uint256,uint256)external view returns(bytes memory);
}
interface IRemoteRegistry is IGovernanceLifecycleRegistry {
    function owner()external view returns(address);
    function applyAuthenticatedRemoteRetirement(address,bytes32)external;
    function governancePools(address)external view returns(address,address,bytes32,uint8,uint8,bool,bool);
    function safetyClosureRevision(address vault)external view returns(uint64);
}
interface IRemoteVoting {function registry()external view returns(address);function registerPool(address,address,address,bytes32)external;}
interface IRemoteValidator is IPoolSuiteValidator {
    function dependencyRegistry()external view returns(address);
    function dependencyDescriptor(F.PoolConfig memory,G.Profile)external view returns(bytes memory);
    function marketRisk()external view returns(address);
}
interface IRemoteRisk {function registry()external view returns(address);}
interface IRemoteSafety is IObjectivePoolSafety {function principalWitness()external view returns(address);}
interface IRemotePool {
    function owner()external view returns(address);
    function rangeManager()external view returns(address);
    function botModule()external view returns(address);
    function pauseController()external view returns(address);
    function feeRebate()external view returns(address);
    function treasuryAddress()external view returns(address);
    function commissionRate()external view returns(uint256);
    function totalShares()external view returns(uint256);
    function getPendingDepositsCount()external view returns(uint256);
    function initialPositionEstablished()external view returns(bool);
}
interface IRemotePause {function safe()external view returns(address);}
interface IRemoteRebate {
    function poolAuthor()external view returns(address);
    function authorKeeper()external view returns(address);
    function pool()external view returns(address);function feeCollector()external view returns(address);
    function governance()external view returns(address);function treasury()external view returns(address);
    function NORMAL_BPS()external view returns(uint256);function REBATE_BPS()external view returns(uint256);
}

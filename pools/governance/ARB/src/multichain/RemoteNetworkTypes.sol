// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as G} from "../GovernanceTypes.sol";
import {GovernanceChainGateway} from "../GovernanceChainGateway.sol";

/// @notice Exact ABI shared by the independent Arbitrum admission and a
/// source-chain coordinator. Constructor provenance authenticates these bindings.
library RemoteNetworkTypes {
    uint256 internal constant MODEL_HOLD_COUNT=3;
    bytes32 internal constant NETWORK_DOMAIN=keccak256("LIQUIDHUB_REMOTE_NETWORK_V1");
    bytes32 internal constant FUTURE_NETWORK_DOMAIN=keccak256("LIQUIDHUB_FUTURE_NETWORK_V2");
    bytes32 internal constant INSTALL_DOMAIN=keccak256("LIQUIDHUB_REMOTE_INSTALLATION_V1");
    bytes32 internal constant RETIRE_DOMAIN=keccak256("LIQUIDHUB_REMOTE_RETIREMENT_V1");
    bytes32 internal constant RECEIPT_DOMAIN=keccak256("LIQUIDHUB_REMOTE_RECEIPT_V1");
    struct Config {
        uint256 chainId;
        bytes32 network;
        uint256 sourceChainId;
        bytes32 sourceNetwork;
        address sourceGovernance;
        address sourceCatalogue;
        address sourceGateway;
        address sourceCommandJournal;
        bytes32 sourceCommandJournalCodeHash;
        address commandVerifier;
        address componentDeployer;
        bytes32 creationRoot;
        address founder;
        address companySafe;
        address settlementUsdc;
        address wrappedNative;
        uint24 nativeConversionFee;
        uint128 nativeConversionMaxInput;
        address finalityStore;
        address ethereumStateOracle;
        bytes32 homeConsensusPolicyHash;
        address ccipRouter;
        address sourceMembershipJournal;
        bytes32 sourceMembershipJournalCodeHash;
        address networkValidation;
        bytes32 networkValidationCreationHash;
        address installationValidation;
        bytes32 installationValidationCreationHash;
        bytes32 nativeOraclePolicyHash;
        address settlementUsdFeed;
    }
    struct Components {
        address registry;
        address voting;
        address exposure;
        address treasury;
        address safety;
        address principalWitness;
        address eligibilityMirror;
        address checkpointJournal;
        address admissionGuard;
        address treasuryMarketRisk;
        address nativeUsdFeed;
        address settlementUsdFeed;
    }
    struct ComponentCertificate {
        bytes32 role;
        address component;
        bytes32 prefixHash;
        bytes arguments;
    }
    struct Installation {
        GovernanceChainGateway.Envelope envelope;
        G.ModelPublication model;
        G.InstanceAuthorization authorization;
        bytes configuration;
        address program;
        bytes32 programCodeHash;
        bytes32 dependencyDigest;
        bytes32 dependencyReviewHash;
    }
    struct DependencyReview {
        address registry;
        bytes32 registryCodeHash;
        uint256 suspensionSlot;
        bytes32[] keys;
    }
    struct Retirement {
        GovernanceChainGateway.Envelope envelope;
        uint8 reason;
        bytes32 evidence;
    }
    function networkKey(uint256 chain,bytes32 network,address coordinator)internal pure returns(bytes32){
        return keccak256(abi.encode(NETWORK_DOMAIN,chain,network,coordinator));
    }
    function installationKey(bytes32 digest)internal pure returns(bytes32){return keccak256(abi.encode(INSTALL_DOMAIN,digest));}
    function companyModelKey(bytes32 modelHash)internal pure returns(bytes32){return keccak256(abi.encode("LIQUIDHUB_COMPANY_MODEL_V1",modelHash));}
    function capacityKey(uint256 chain,bytes32 pool,uint64 order) internal pure returns(bytes32){
        return keccak256(abi.encode("POOL_CAPACITY_V1",chain,pool,order));
    }
    function retirementKey(bytes32 digest)internal pure returns(bytes32){return keccak256(abi.encode(RETIRE_DOMAIN,digest));}
    function receiptKey(bytes32 digest,uint8 status)internal pure returns(bytes32){return keccak256(abi.encode(RECEIPT_DOMAIN,digest,status));}
}

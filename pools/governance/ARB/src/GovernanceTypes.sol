// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice Closed action vocabulary. No generic target, selector, value or call.
library GovernanceTypes {
    uint256 internal constant MIN_BINDING_MEMBERS = 100;
    uint64 internal constant PROTECTION_LENGTH = 10 days;
    // Absolute limit from the original ETA. A ballot can overlap at most
    // two ten-day protections during its start and installation budgets.
    uint64 internal constant MAX_INSTALLATION_WINDOW = 30 days + 2 * PROTECTION_LENGTH + 7 days;
    uint16 internal constant MIN_POOL_COMMISSION_BPS = 1000;
    uint16 internal constant MAX_POOL_COMMISSION_BPS = 2000;
    uint16 internal constant MEMBER_REBATE_BPS = 200;
    uint16 internal constant MIN_POOL_AUTHOR_BPS = 100;
    uint16 internal constant MAX_POOL_AUTHOR_BPS = 300;

    function validPoolCommission(uint256 bps) internal pure returns (bool) {
        return bps >= MIN_POOL_COMMISSION_BPS && bps <= MAX_POOL_COMMISSION_BPS;
    }

    enum Action {
        Orientation,
        Development,
        Admission,
        Readmission,
        RecoverWallet,
        RevokeAndReplace,
        RetirePool,
        AdmitFactory, // Reserved: company-only publication, never a member ballot.
        RetireFactory, // Reserved: company catalogue management.
        AdmitModel, // Reserved: company-only model publication.
        RetireModel, // Reserved: company catalogue management.
        AuthorizeInstance,
        CancelInstance,
        AdmitChainReceiver, // Constructor-proven remote package, by sensitive vote.
        RetireRemotePool,
        RetireChainReceiver,
        // Append only: deployed clients and historical decisions keep 0..15.
        AdmitAssetConfiguration,
        AdmitCoreVersion, // Reserved: external strategy programs are unsupported.
        RetireCoreVersion, // Reserved.
        AdmitFinalityVerifier, // New chains only; an installed policy cannot be replaced.
        AdmitNetworkPolicy, // Exact transport/consensus and append-only future-model resources.
        SetPoolCapacity,
        ApproveDossierDependencies
    }

    function validCapacityMask(uint8 mask) internal pure returns (bool) {
        return (mask & 0xc0) == 0x40 && (((mask >> 3) & 7) & ~mask) == 0;
    }

    struct CapacityState {
        uint64 revision;
        uint64 lastOrder;
        // bit 6 identifies tier masks with floor evidence; bits 0..2 denote
        // structurally distinct tiers, bits 3..5 denote temporarily blocked cuts.
        uint8 changeMask;
    }

    /// Exclusive expiry for applying an adopted capacity tier on any chain.
    function capacityDeadline(uint64 eta) internal pure returns (uint256) {
        return uint256(eta) + 30 days;
    }

    uint256 internal constant PROTECTION_MARKET_MAX_AGE = 24 hours;

    function protectionMarketSlot(bytes32 configurationHash, Profile profile) internal pure returns (bytes32) {
        return keccak256(abi.encode(keccak256("LIQUIDHUB_PROTECTION_MARKET_V1"), configurationHash, profile));
    }

    function freshProtectionMarket(uint256 observedAt) internal view returns (bool) {
        return observedAt != 0 && observedAt <= block.timestamp
            && block.timestamp - observedAt < PROTECTION_MARKET_MAX_AGE;
    }

    // Order zero is an observation. A nonzero order identifies one exact applied mandate.
    function capacityReceiptId(uint256 chain, bytes32 pool, uint64 order, uint8 tier, uint64 eta)
        internal pure returns (bytes32) {
        return keccak256(abi.encode("POOL_CAPACITY_EFFECT_V1", chain, pool, order, tier, eta));
    }

    enum Profile {
        EXPOSED,
        DN,
        STABLE
    }

    /// @notice Reserved ABI positions: code-family publication belongs to the
    /// founding Safe. A member ballot cannot add or replace a DEX implementation.
    function companyCodeAction(Action a) internal pure returns (bool) {
        return a == Action.AdmitFactory || a == Action.RetireFactory
            || a == Action.AdmitModel || a == Action.RetireModel
            || a == Action.AdmitCoreVersion || a == Action.RetireCoreVersion;
    }
    function poolPrerequisite(Action action) internal pure returns(bool) {
        return action==Action.AdmitAssetConfiguration||action==Action.AdmitChainReceiver
            ||action==Action.AdmitFinalityVerifier||action==Action.AdmitNetworkPolicy;
    }

    enum InstanceState {
        None,
        Available,
        Installing,
        Activated,
        Expired,
        Cancelled,
        Invalidated
    }

    /// @dev Canonical V1 dependency dossier. The complete tuple is published;
    /// the chain/profile cannot be supplied independently of its contents.
    struct AssetDependencies {
        string schema;
        uint256 chainId;
        Profile profile;
        address dexFactory;
        address positionManager;
        address swapRouter;
        address treasury;
        address token0;
        address token1;
        address dexPool;
        address feed0;
        address feed1;
        uint32 maxAge0;
        uint32 maxAge1;
        uint24 fee;
        uint8 decimals0;
        uint8 decimals1;
        address aavePool;
        address aTokenCollateral;
        address variableDebtVolatile;
        bytes token0Route;
        bytes token1Route;
        bytes liquidityRoutes;
    }

    /// @notice A versioned, DEX-neutral dossier for future code families.
    /// The fixed fields remain checked by the constitutional registry. Venue
    /// data is checked by a separately published, code-hash-pinned verifier.
    /// No verifier can replace the treasury, tokens, feeds or fee ceiling.
    struct FamilyAssetDependencies {
        bytes32 schema;
        bytes32 modelId;
        bytes32 protocolId;
        uint256 chainId;
        Profile profile;
        address treasury;
        address token0;
        address token1;
        address dexPool;
        address feed0;
        address feed1;
        uint32 maxAge0;
        uint32 maxAge1;
        uint24 dexFeePips;
        uint8 decimals0;
        uint8 decimals1;
        address aavePool;
        address aTokenCollateral;
        address variableDebtVolatile;
        bytes venueData;
        bytes token0Route;
        bytes token1Route;
        bytes liquidityRoutes;
    }

    /// @dev A publication is an attributable code-family release, not permission
    /// to create an instance. An accepted publication activates the code family;
    /// governance separately authorizes each exact pool configuration.
    struct ModelPublication {
        bytes32 modelId;
        uint256 chainId;
        bytes32 protocolId;
        address factory;
        bytes32 factoryCodeHash;
        address validator;
        bytes32 validatorCodeHash;
        bytes32 templateRoot;
        bytes32 economicHash;
        bytes32 configurationDomain;
        bytes32 technicalFingerprint;
        // Legacy ABI metadata only. Internal approval is expressed by the
        // founder publication or a constitution-bound ballot; this optional value is never an admission gate.
        bytes32 auditDigest;
        Profile profile;
    }

    struct InstanceRequest {
        bytes32 instanceId;
        bytes32 modelId;
        bytes32 configurationHash;
        bytes32 economicHash;
        bytes32 installationHash;
        bytes32 evidenceDigest;
        uint256 chainId;
        uint24 dexFeePips;
        bytes32 rpcReportDigest; // Exact keeper capability report adopted for a member pool.
    }

    struct InstanceAuthorization {
        InstanceRequest request;
        bytes32 decisionId;
        bytes32 suiteId;
        address vault;
        uint64 eta;
        uint64 startedAt;
        uint64 activatedAt;
        uint64 modelAdmission;
        uint64 factoryAdmission;
        uint64 receiverAdmission;
        InstanceState state;
    }
}

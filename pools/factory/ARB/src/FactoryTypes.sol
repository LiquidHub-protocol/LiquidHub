// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTypes} from "liquidhub-governance/GovernanceTypes.sol";
import {ExternalDependencyLib} from "liquidhub-governance/ExternalDependencyLib.sol";

library FactoryTypes {
    // For a future DEX family, PoolConfig.liquidityRoutes carries this
    // versioned envelope. The family validator decodes venueData and routes;
    // the remote mirror can derive the same admission descriptor on Arbitrum
    // without replacing the populated Governor or changing PoolConfig's ABI.
    struct FamilyVenueEnvelope {
        bytes32 marker;
        bytes32 schema;
        bytes venueData;
        bytes routes;
    }
    struct ChainBindings {
        address founder;
        address governance;
        address registry;
        address voting;
        address exposure;
        address treasury;
        // ABI-compatible venue slots. For a later non-V3 family the first
        // slot is its immutable venue identity, the second may be zero only
        // with a Safe-published installer port, and the third is its swap
        // adapter. Venue-specific bindings live in FamilyVenueEnvelope.
        address uniswapFactory;
        address positionManager;
        address swapRouter;
        address settlementUsdc;
        address nativeUsdFeed;
        // The permanent founder seat is on Arbitrum. The operational company
        // Safe may have a different address on this suite's chain.
        address localCompanySafe;
    }

    struct PoolConfig {
        bytes32 instanceId;
        bytes32 modelId;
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
        uint64 depositCooldown;
        uint32 depositMaxCacheAge;
        uint32 refundDelay;
        uint32 dailyBotLimit;
        uint256 minDepositUsdE8;
        uint256 maxDepositUsdE8;
        uint256 initMultiSwapTvl;
        uint16 commissionBps;
        address botOperator;
        bytes strategyConfig;
        uint32[12] stableVotingBounds;
        address aavePool;
        address aTokenCollateral;
        address variableDebtVolatile;
        uint16[4] hedgeParameters;
        uint16 hedgeCriticalBps;
        uint32 hedgeAdjustCooldown;
        bytes token0Route;
        bytes token1Route;
        uint256[2] conversionMaxInput;
        uint256[2] conversionMinUsdc;
        uint64[2] conversionCooldown;
        uint16[2] conversionSlippageBps;
        bytes32[] feed0Proof;
        bytes32[] feed1Proof;
        bytes32[] stablePairProof;
        bytes32 calibrationDigest;
        bytes32 operationalEvidenceDigest;
        // Reviewed per-instance routing/cap inputs, committed by the instance vote.
        // Empty routing preserves the primary-market-only admission policy.
        bytes liquidityRoutes;
        uint64 maxPoolTvlUsd;
    }

    /// @notice A model commits to the permitted fee schedule. The vote's configurationHash
    /// and installationHash separately bind the exact commission of its individual pool.
    function economicHash(uint256 chain, address founder, address treasury, PoolConfig memory c)
        internal pure returns (bytes32)
    {
        return keccak256(abi.encode("LIQUIDHUB_ECONOMICS_V4",chain,founder,treasury,
            GovernanceTypes.MIN_POOL_COMMISSION_BPS,GovernanceTypes.MAX_POOL_COMMISSION_BPS,
            GovernanceTypes.MEMBER_REBATE_BPS,GovernanceTypes.MIN_POOL_AUTHOR_BPS,GovernanceTypes.MAX_POOL_AUTHOR_BPS,
            c.hedgeCriticalBps,c.hedgeAdjustCooldown,c.maxPoolTvlUsd));
    }

    function venueLeaf(uint256 chain,address token0,address token1,bytes memory encoded) internal pure returns(bytes32){
        if(encoded.length==0)return 0;
        ExternalDependencyLib.Routing memory r=abi.decode(encoded,(ExternalDependencyLib.Routing));
        if(r.curve==address(0)&&r.fluid==address(0)&&r.augustus==address(0)&&r.executor==address(0)
            &&r.executor2==address(0)&&r.executor3==address(0)&&r.executor4==address(0)&&r.hedgeBridgeToken==address(0))return 0;
        return keccak256(abi.encode("LIQUIDHUB_EXTERNAL_VENUES_V1",chain,token0,token1,r.curve,r.fluid,r.augustus,
            r.executor,r.executor2,r.executor3,r.executor4,r.hedgeBridgeToken));
    }

    struct PlanTarget {address factory;address validator;address settlement;}

    function validPortSuite(address installer,Suite memory s,GovernanceTypes.Profile profile)internal pure returns(bool){
        if(installer==address(0)||(profile==GovernanceTypes.Profile.DN)!=(s.hedge!=address(0)))return false;
        address[7] memory actors=[s.pause,s.vault,s.rangeManager,s.hedge,s.engine,s.module,s.rebate];
        for(uint256 i;i<actors.length;++i){
            if(i==3&&profile!=GovernanceTypes.Profile.DN)continue;
            if(actors[i]==address(0)||actors[i]==installer)return false;
            for(uint256 j;j<i;++j)if(actors[i]==actors[j])return false;
        }
        return true;
    }

    /// @dev Sequential CREATE nonces in the native family start at one.
    function predictedComponent(address installer, uint8 nonce) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", installer, nonce)))));
    }

    function predictedInstallationHash(uint256 chain, address factory, bytes32 id, bytes32 configurationHash,
        address installer, GovernanceTypes.Profile profile) internal pure returns (bytes32) {
        bool hedged = profile == GovernanceTypes.Profile.DN;
        uint8 engineNonce = hedged ? 5 : 4;
        Suite memory deployed = Suite(
            predictedComponent(installer, 1), predictedComponent(installer, 2), predictedComponent(installer, 3),
            hedged ? predictedComponent(installer, 4) : address(0), predictedComponent(installer, engineNonce),
            predictedComponent(installer, engineNonce + 1), predictedComponent(installer, engineNonce + 2)
        );
        return keccak256(abi.encode(chain, factory, id, configurationHash, deployed));
    }

    struct Suite {
        address pause;
        address vault;
        address rangeManager;
        address hedge;
        address engine;
        address module;
        address rebate;
    }
}

interface IPoolSuiteValidator {
    function protocolId() external view returns (bytes32);
    function configurationDomain() external view returns (bytes32);
    function chainBindings() external view returns (FactoryTypes.ChainBindings memory);
    function economicHash(FactoryTypes.PoolConfig calldata config) external view returns (bytes32);
    function dossierConfigurationValid(bytes calldata config, GovernanceTypes.Profile profile) external view returns(bool);
    function configurationSummary(bytes calldata config)
        external view returns (bytes32, bytes32, uint24, bytes32, bytes32);
    function validateConfiguration(bytes calldata configuration, GovernanceTypes.Profile profile) external view;
    function expectedArguments(
        bytes calldata configuration,
        address suite,
        GovernanceTypes.Profile profile,
        uint8 index
    ) external view returns (bytes memory);
    function argumentSchema(GovernanceTypes.Profile profile, uint8 index) external pure returns (bytes32);
    function validateInstallation(
        bytes calldata configuration,
        FactoryTypes.Suite calldata suite,
        GovernanceTypes.Profile profile,
        bool finalSeal
    ) external view returns (bool);
}

interface IPoolSuiteFactory {
    function catalogue() external view returns (address);
    function sourceActors(bytes32 id)
        external
        view
        returns (address vault, address rangeManager, address engine, address module, address hedge);
    function isPreparingSource(bytes32 id, address vault) external view returns (bool);
    function sourceAsset(bytes32 id, uint8 index)
        external
        view
        returns (address token, address usdFeed, uint32 maxAge, bytes memory route);
    function sourceAssetLimits(bytes32 id, uint8 index)
        external
        view
        returns (uint256 maxInput, uint256 minUsdc, uint64 cooldown, uint16 slippageBps);
}

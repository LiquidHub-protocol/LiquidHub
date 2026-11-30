// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {UniswapV3MarketRisk} from "../UniswapV3MarketRisk.sol";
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

import "./RemotePoolInterfaces.sol";
import {RemoteTreasuryInstallationGuard} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {RemoteNetworkValidation}from "./RemoteNetworkValidation.sol";
interface IRemoteEconomicContext {
    function treasuryInstallationGuard() external view returns (RemoteTreasuryInstallationGuard);
    function companySafe() external view returns (address);
    function bounty() external view returns (address);
    function registry() external view returns (address);
}

contract RemoteInstallationValidation {
    error InvalidComponent();error InvalidCommand();
    function assertStored(N.Config calldata cfg,FinalizedStateProofVerifier.State calldata s,bytes[]calldata proof,bytes32 key,bytes32 value,uint64 notBefore)public view{
        if(s.chainId!=42161||s.network!=cfg.sourceNetwork||s.account!=cfg.sourceCommandJournal
            ||s.codeHash!=cfg.sourceCommandJournalCodeHash)revert InvalidCommand();
        (uint256 actual,uint64 finalizedAt)=FinalizedStateProofVerifier(cfg.commandVerifier).storageValue(s,keccak256(abi.encode(key,uint256(0))),proof);
        if(bytes32(actual)!=value||finalizedAt<notBefore||finalizedAt>block.timestamp||block.timestamp-finalizedAt>10 days)revert InvalidCommand();
    }
    /// @notice A historical command grants no exemption from the current Safe
    /// suspensions. All flags must come from the same latest received Nitro root.
    function dependencyRootCurrent(N.Config calldata cfg,bytes32 blockHash) public view returns(bool) {
        if(blockHash==0)return false;
        CanonicalFinalityStore roots=CanonicalFinalityStore(cfg.finalityStore);
        (,bytes32 latest)=roots.latestRollupBlock(42161,cfg.sourceNetwork);
        (bytes32 root,uint64 timestamp)=roots.finalizedStateRoot(42161,cfg.sourceNetwork,blockHash);
        return latest==blockHash&&root!=0&&timestamp!=0&&timestamp<=block.timestamp&&block.timestamp-timestamp<=10 days;
    }
    function installationRootsCurrent(N.Config calldata cfg,bytes32 commandBlock,bytes32 suspensionBlock) external view returns(bool) {
        (bytes32 root,)=FinalizedStateProofVerifier(cfg.commandVerifier).roots().finalizedStateRoot(42161,cfg.sourceNetwork,commandBlock);
        return root!=0 && dependencyRootCurrent(cfg,suspensionBlock);
    }

    function dependenciesClear(N.Config calldata cfg,bytes32 reviewHash,N.DependencyReview calldata review,
        FinalizedStateProofVerifier.State calldata state,bytes[][] calldata proofs) external view returns(bool sharedClear, bool instanceClear){
        if(reviewHash==0||reviewHash!=keccak256(abi.encode(review))||review.keys.length<=N.MODEL_HOLD_COUNT||review.keys.length>32+N.MODEL_HOLD_COUNT
            ||review.keys.length!=proofs.length||state.chainId!=42161||state.network!=cfg.sourceNetwork
            ||state.account!=review.registry||state.codeHash!=review.registryCodeHash
            ||!dependencyRootCurrent(cfg,state.blockHash))revert InvalidCommand();
        bytes32[] memory slots = new bytes32[](review.keys.length);
        for (uint256 i; i < slots.length; ++i) slots[i] = keccak256(abi.encode(review.keys[i],review.suspensionSlot));
        FinalizedStateProofVerifier verifier = FinalizedStateProofVerifier(cfg.commandVerifier);
        if (verifier.installationHoldsClear(state,slots,proofs)) return (true,true);
        // Only a held installation needs a second proof check, to distinguish
        // a shared external suspension from the final model-specific holds.
        uint256 count = slots.length - N.MODEL_HOLD_COUNT;
        bytes32[] memory externalSlots = new bytes32[](count);
        bytes[][] memory externalProofs = new bytes[][](count);
        for (uint256 i; i < count; ++i) {
            externalSlots[i] = slots[i];
            externalProofs[i] = proofs[i];
        }
        return (verifier.installationHoldsClear(state,externalSlots,externalProofs),false);
    }
    /// @notice Company approval pins code that keeps the same installation,
    /// custody, economics and chain-local authority interfaces.
    function assertCompanyModel(address coordinator,N.Config calldata cfg,N.Components calldata components,
        G.ModelPublication memory p)public view returns(F.ChainBindings memory b){
        IRemoteValidator v=IRemoteValidator(p.validator);b=v.chainBindings();
        if(IRemoteRisk(v.marketRisk()).registry()!=components.registry||v.dependencyRegistry()!=coordinator
            ||p.factory.codehash!=p.factoryCodeHash||p.validator.codehash!=p.validatorCodeHash
            ||ApprovedPoolFactory(p.factory).governance()!=coordinator||address(ApprovedPoolFactory(p.factory).catalogue())!=coordinator
            ||ApprovedPoolFactory(p.factory).founder()!=cfg.founder||ApprovedPoolFactory(p.factory).protocolId()!=p.protocolId
            ||v.protocolId()!=p.protocolId||b.founder!=cfg.founder||b.governance!=coordinator||b.registry!=components.registry
            ||b.voting!=components.voting||b.exposure!=components.exposure||b.treasury!=components.treasury
            ||v.configurationDomain()!=p.configurationDomain||b.localCompanySafe!=cfg.companySafe||b.settlementUsdc!=cfg.settlementUsdc||b.nativeUsdFeed!=components.nativeUsdFeed)revert InvalidComponent();
    }
    function assertInstallation(address coordinator,N.Config calldata cfg,N.Components calldata components,
        N.Installation calldata command,FinalizedStateProofVerifier.State calldata state,bytes[]calldata proof,
        N.ComponentCertificate calldata factoryCertificate,N.ComponentCertificate calldata validatorCertificate,N.ComponentCertificate calldata riskCertificate,
        RemoteNetworkValidation networkValidator,bool companyApproved)external view{
        Gateway.Envelope memory e=command.envelope;
        networkValidator.assertSafe(cfg.companySafe);
        bytes32 digest=keccak256(abi.encode(cfg.sourceGateway,e));
        assertStored(cfg,state,proof,N.installationKey(digest),keccak256(abi.encode(command)),e.notBefore);
        G.InstanceAuthorization memory a=command.authorization;G.ModelPublication memory p=command.model;
        if(e.kind!=Gateway.Kind.Installation||a.state!=G.InstanceState.Available||a.startedAt==0
            ||a.request.chainId!=block.chainid||a.request.instanceId!=e.instanceId||a.request.modelId!=e.modelId
            ||a.decisionId!=e.decisionId||a.request.configurationHash!=e.configurationHash
            ||keccak256(command.configuration)!=e.configurationHash||command.configuration.length>16384
            ||p.chainId!=block.chainid||p.modelId!=e.modelId||p.profile>G.Profile.STABLE
            )revert InvalidCommand();
        if(!companyApproved){
            networkValidator.assertCertificate(cfg.componentDeployer,factoryCertificate,bytes32("V3_FACTORY"),p.factory);
            networkValidator.assertCertificate(cfg.componentDeployer,validatorCertificate,bytes32("V3_VALIDATOR"),p.validator);
            if(keccak256(factoryCertificate.arguments)!=keccak256(abi.encode(coordinator,cfg.founder,coordinator)))revert InvalidComponent();
        }
        IRemoteValidator v=IRemoteValidator(p.validator);
        if(!companyApproved)networkValidator.assertCertificate(cfg.componentDeployer,riskCertificate,bytes32("MARKET_RISK"),v.marketRisk());
        assertCompanyModel(coordinator,cfg,components,p);
        if(command.program!=address(0)||command.programCodeHash!=0)revert InvalidCommand();
        F.PoolConfig memory config=abi.decode(command.configuration,(F.PoolConfig));
        if(!G.validPoolCommission(config.commissionBps)||config.instanceId!=e.instanceId||config.modelId!=p.modelId
            ||v.economicHash(config)!=a.request.economicHash||p.economicHash!=a.request.economicHash||v.configurationDomain()!=p.configurationDomain)revert InvalidCommand();
        if(command.dependencyReviewHash==0||command.dependencyDigest==0||command.dependencyDigest!=keccak256(v.dependencyDescriptor(config,p.profile)))revert InvalidCommand();
        v.validateConfiguration(command.configuration,p.profile);
    }

    /// @notice Reread the installed contracts independently of the DEX validator
    /// before the coordinator registers the vault or emits an activation receipt.
    function assertGovernedActors(address factory,bytes32 id,address vault,address engine,address hedge) external view {
        (address actualVault,,address actualEngine,,address actualHedge) = ApprovedPoolFactory(factory).sourceActors(id);
        if (actualVault!=vault || actualEngine!=engine || actualHedge!=hedge) revert InvalidCommand();
        IRemoteEconomicContext context = IRemoteEconomicContext(msg.sender);
        context.treasuryInstallationGuard().assertAuthorBinding(msg.sender,id,vault);
        context.treasuryInstallationGuard().assertGovernedEconomics(
            context.companySafe(),msg.sender,msg.sender,context.registry(),context.bounty(),vault,engine,hedge);
    }

    function assertCompany(address coordinator,N.Config calldata cfg,N.Components calldata components,address vault,address engine,address hedge)external view{
        IRemotePool v=IRemotePool(vault);IRemoteTreasury t=IRemoteTreasury(components.treasury);
        if(v.owner()!=cfg.companySafe||v.totalShares()!=0||v.getPendingDepositsCount()!=0
            ||v.treasuryAddress()!=address(t)||v.commissionRate()<1000||v.commissionRate()>2000
            ||IRemotePause(v.pauseController()).safe()!=cfg.companySafe||!t.revenueSourceSealed(vault))revert InvalidComponent();
        address[6]memory actors=[vault,v.rangeManager(),engine,v.botModule(),hedge,v.feeRebate()];
        for(uint256 i;i<6;++i){if(i==4&&hedge==address(0))continue;if(actors[i].code.length==0||t.sourceOf(actors[i])!=vault)revert InvalidComponent();}
        IRemoteRebate r=IRemoteRebate(v.feeRebate());
        if(!_matchesAddress(address(r),IRemoteRebate.pool.selector,vault)||!_matchesAddress(address(r),IRemoteRebate.feeCollector.selector,v.rangeManager())||!_matchesAddress(address(r),IRemoteRebate.governance.selector,coordinator)||!_matchesAddress(address(r),IRemoteRebate.treasury.selector,address(t))
            ||r.NORMAL_BPS()!=v.commissionRate()||r.REBATE_BPS()!=200||!_matchesAddress(address(r),IRemoteRebate.poolAuthor.selector,address(0))||!_matchesAddress(address(r),IRemoteRebate.authorKeeper.selector,address(0)))revert InvalidComponent();
    }

    /// @dev Fixed genesis-anchored bootstrap code, delegate-executed only by
    /// the Coordinator during its single validated initialization. No SSTORE,
    /// arbitrary selector, owner setter or candidate execution target exists.
    function bootstrap(address coordinator,N.Config calldata cfg,N.Components calldata c,RollupStateOracle.Source calldata homePolicy)external{
        if(address(this)!=coordinator)revert InvalidComponent();
        // The public component builder has already used the store's one-shot
        // configureAdmissions port. It retains no root/policy authority.
        CanonicalFinalityStore(cfg.finalityStore).installPolicy(homePolicy);
        IRemoteRegistry(c.registry).configureProtocol(c.voting,coordinator,c.exposure);
        IRemoteRegistry(c.registry).sealProtocolBootstrap();
        GovernanceExposureJournal(c.exposure).configureCatalogue(IPoolCatalogue(coordinator));
        IRemoteTreasury t=IRemoteTreasury(c.treasury);t.acceptOwnership();
        if(t.company()!=cfg.companySafe||t.rescueSafe()!=cfg.companySafe||t.usdc()!=cfg.settlementUsdc)revert InvalidComponent();
        t.installGovernancePolicy(coordinator,coordinator,c.registry);t.setWrappedNative(cfg.wrappedNative);
        uint256 unit=10**IRemoteToken(cfg.settlementUsdc).decimals();
        t.setKeeperBountyDailyCap(6*unit);t.setKeeperBounty(true,2*unit);
        t.setStrategyCheckpointBountyDailyCap(unit);t.setStrategyCheckpointBounty(true,unit/10);
        t.setHedgeBountyDailyCap(3*unit);t.setHedgeBounty(true,unit/4);
        t.setDepositBountyLimits(1800,7200,5*unit);t.setDepositBounty(true,unit/4);
        t.setConversionBountyCooldown(21600,100);t.setConversionBounty(true,unit/2);
        t.setSwapFeed(cfg.settlementUsdc,c.settlementUsdFeed,100,172800);
        t.sealAsset(cfg.settlementUsdc);
        if(cfg.wrappedNative!=cfg.settlementUsdc){
            UniswapV3MarketRisk(c.treasuryMarketRisk).validateNativeConversion(c.treasury,cfg.wrappedNative,
                cfg.settlementUsdc,c.nativeUsdFeed,c.settlementUsdFeed,cfg.nativeConversionFee,cfg.nativeConversionMaxInput);
            t.setSwapFeed(cfg.wrappedNative,c.nativeUsdFeed,100,172800);t.setSwapPoolFee(cfg.wrappedNative,cfg.nativeConversionFee);
            t.setPublicConversion(cfg.wrappedNative,cfg.nativeConversionMaxInput,unit,1 hours);
            t.sealAsset(cfg.wrappedNative);
        }
        t.finalizePublicBootstrap(cfg.companySafe);
    }

    function _matchesAddress(address target, bytes4 selector, address expected) private view returns (bool matches) {
        assembly ("memory-safe") {
            mstore(0, selector)
            let ok := staticcall(gas(),target,0,4,0,32)
            matches := and(ok,and(iszero(lt(returndatasize(),32)),eq(mload(0),expected)))
        }
    }
}

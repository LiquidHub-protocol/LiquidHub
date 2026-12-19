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
import {RemoteTreasuryInstallationGuard} from "liquidhub-governance/GovernanceTreasuryInstallationGuard.sol";
import {IPoolCatalogue,IGovernanceLifecycleRegistry,IApprovedPoolFactory} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {IObjectivePoolSafety} from "liquidhub-governance/interfaces/IObjectivePoolSafety.sol";
import {FactoryTypes as F,IPoolSuiteValidator} from "../FactoryTypes.sol";
import {ApprovedPoolFactory} from "../ApprovedPoolFactory.sol";
import {PoolSuiteInstaller} from "../PoolSuiteInstaller.sol";
import {MerkleProof}from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";

import "./RemotePoolInterfaces.sol";
interface IRemoteTreasuryGuardParent {function treasuryInstallationGuard()external view returns(address);}
interface IRemoteFamilyChecks {
    function assertCompanyModel(address coordinator,N.Config calldata cfg,N.Components calldata components,G.ModelPublication calldata model)
        external view returns(F.ChainBindings memory);
}
contract RemoteNetworkValidation {
    error InvalidComponent();
    /// @notice Capture the exact company-approved model and its live chain bindings.
    function companyModelCommitment(address coordinator,N.Config calldata cfg,N.Components calldata components,
        G.ModelPublication calldata model) external view returns(bytes32) {
        if(model.chainId!=block.chainid||model.modelId==0||model.protocolId==0||model.templateRoot==0
            ||model.configurationDomain==0||model.economicHash==0)revert InvalidComponent();
        // The installation validator verifies both runtime hashes and reads each contract.
        F.ChainBindings memory bindings=IRemoteFamilyChecks(cfg.installationValidation).assertCompanyModel(coordinator,cfg,components,model);
        return keccak256(abi.encode(model,bindings));
    }

    function guardCodeForConfiguration(N.Config calldata c) external view returns (bytes memory) {
        if(c.chainId!=block.chainid||c.sourceChainId!=42161||c.chainId==c.sourceChainId||c.network==0||c.sourceNetwork==0
            ||c.sourceGovernance==address(0)||c.sourceCatalogue==address(0)||c.sourceGateway==address(0)
            ||c.sourceCommandJournal==address(0)||c.sourceCommandJournalCodeHash==0||c.sourceMembershipJournal==address(0)
            ||c.sourceMembershipJournalCodeHash==0||c.founder==address(0)||c.companySafe==address(0)
            ||c.nativeOraclePolicyHash==0||c.settlementUsdFeed==address(0)||c.settlementUsdc==address(0)||c.wrappedNative==address(0)||c.creationRoot==0
            ||(c.wrappedNative!=c.settlementUsdc)!=(c.nativeConversionMaxInput!=0)||c.nativeConversionFee==0||c.nativeConversionFee>3000||c.homeConsensusPolicyHash==0)revert InvalidComponent();
        return treasuryInstallationGuardCreationCode();
    }

    /// @notice The exact guard initcode. The coordinator creates its own third child.
    function treasuryInstallationGuardCreationCode() public pure returns (bytes memory) {
        return type(RemoteTreasuryInstallationGuard).creationCode;
    }
    /// @notice Final remote admission check, never an initial Arbitrum wallet
    /// deployment check. Proxy/singleton identities are independently proved by
    /// the Arbitrum network admission before this package can be used.
    function assertSafe(address safe)public view{
        if(safe.code.length==0)revert InvalidComponent();
        IRemoteSafe s=IRemoteSafe(safe);address[]memory owners=s.getOwners();uint256 threshold=s.getThreshold();
        if(owners.length!=3||threshold<2||threshold>3)revert InvalidComponent();
        for(uint256 i;i<3;++i){if(owners[i]==address(0))revert InvalidComponent();for(uint256 j;j<i;++j)if(owners[i]==owners[j])revert InvalidComponent();}
        (address[]memory modules,address next)=s.getModulesPaginated(address(1),1);
        if(modules.length!=0||next!=address(1))revert InvalidComponent();
        bytes memory guard=s.getStorageAt(uint256(keccak256("guard_manager.guard.address")),1);
        if(guard.length!=32||abi.decode(guard,(address))!=address(0))revert InvalidComponent();
    }
    function assertCertificate(address deployer,N.ComponentCertificate calldata c,bytes32 role,address component)public view{
        if(c.role!=role||c.component!=component||component.code.length==0||c.arguments.length>16384
            ||CanonicalComponentDeployer(deployer).commitments(bytes32(uint256(uint160(component))))
                !=keccak256(abi.encode(role,component,c.prefixHash,keccak256(c.arguments))))revert InvalidComponent();
    }
    function _find(address deployer,N.ComponentCertificate[]calldata list,bytes32 role,address component)private view returns(bytes calldata){
        for(uint256 i;i<list.length;++i)if(list[i].role==role&&list[i].component==component){assertCertificate(deployer,list[i],role,component);return list[i].arguments;}
        revert InvalidComponent();
    }
    function _packageCertificate(N.ComponentCertificate[] calldata certificates,bytes32 role,address deployer,uint256 maxBytes)
        private pure returns (N.ComponentCertificate calldata)
    {
        uint256 index = certificates.length;
        for (uint256 i; i < certificates.length; ++i) {
            N.ComponentCertificate calldata entry = certificates[i];
            if (entry.role != role) continue;
            if (index != certificates.length || entry.component != deployer || entry.arguments.length > maxBytes)
                revert InvalidComponent();
            index = i;
        }
        if (index == certificates.length) revert InvalidComponent();
        return certificates[index];
    }

    function _assertPackageProof(N.ComponentCertificate calldata entry,bytes32 hash,bytes32[] memory proof,bytes32 root) private pure {
        if (hash != entry.prefixHash || !MerkleProof.verify(proof,root,keccak256(abi.encode(entry.role,hash))))
            revert InvalidComponent();
    }

    function _portableLibraries(bytes32 root,N.ComponentCertificate calldata entry) private view {
        (address[] memory addresses,bytes32[] memory hashes,bytes32[] memory proof) = abi.decode(entry.arguments,(address[],bytes32[],bytes32[]));
        if (addresses.length != hashes.length || addresses.length > 32) revert InvalidComponent();
        _assertPackageProof(entry,keccak256(abi.encode(addresses,hashes)),proof,root);
        for (uint256 i; i < addresses.length; ++i)
            if (addresses[i].code.length == 0 || addresses[i].codehash != hashes[i]) revert InvalidComponent();
    }

    /// @dev Share the ABI-checked external call for address-valued identity getters.
    function _readAddress(function() external view returns (address) read) private view returns (address) {
        return read();
    }
    function assertNetwork(address coordinator,N.Config calldata cfg,N.Components calldata c,
        N.ComponentCertificate[]calldata certificates,RollupStateOracle.Source calldata homePolicy)external view returns(bytes32[3]memory templates){
        if(certificates.length<12||certificates.length>20)revert InvalidComponent();
        _portableLibraries(cfg.creationRoot,_packageCertificate(certificates,"PORTABLE_LIBRARIES",cfg.componentDeployer,16384));
        N.ComponentCertificate calldata entry = _packageCertificate(certificates,"PROTECTED_TEMPLATES",cfg.componentDeployer,4096);
        bytes32[] memory proof;
        (templates,proof) = abi.decode(entry.arguments,(bytes32[3],bytes32[]));
        if (proof.length > 7) revert InvalidComponent();
        _assertPackageProof(entry,keccak256(abi.encode(templates)),proof,cfg.creationRoot);
        for (uint256 i; i < templates.length; ++i) if (templates[i] == 0) revert InvalidComponent();
        assertSafe(cfg.companySafe);
        _find(cfg.componentDeployer,certificates,bytes32("REGISTRY"),c.registry);_find(cfg.componentDeployer,certificates,bytes32("DEPOSITOR_VOTING"),c.voting);
        _find(cfg.componentDeployer,certificates,bytes32("EXPOSURE_JOURNAL"),c.exposure);
        bytes calldata treasuryArguments=_find(cfg.componentDeployer,certificates,bytes32("TREASURY"),c.treasury);
        (address stable,address router,uint256 cap,bool enabled,uint256 bounty)=abi.decode(treasuryArguments,(address,address,uint256,bool,uint256));
        uint256 unit=10**IRemoteToken(cfg.settlementUsdc).decimals();
        if(stable!=cfg.settlementUsdc||router.code.length==0||router!=_readAddress(IRemoteTreasury(c.treasury).swapRouter)
            ||cap!=6*unit||!enabled||bounty!=2*unit)revert InvalidComponent();
        _find(cfg.componentDeployer,certificates,bytes32("OBJECTIVE_SAFETY"),c.safety);_find(cfg.componentDeployer,certificates,bytes32("PRINCIPAL_WITNESS"),c.principalWitness);
        _find(cfg.componentDeployer,certificates,bytes32("ELIGIBILITY_MIRROR"),c.eligibilityMirror);_find(cfg.componentDeployer,certificates,bytes32("CHECKPOINT_JOURNAL"),c.checkpointJournal);
        _find(cfg.componentDeployer,certificates,bytes32("ADMISSION_GUARD"),c.admissionGuard);
        if(keccak256(_find(cfg.componentDeployer,certificates,"MARKET_RISK",c.treasuryMarketRisk))!=keccak256(abi.encode(c.registry)))revert InvalidComponent();
        bytes calldata settlementArgs=_find(cfg.componentDeployer,certificates,"NATIVE_USD_FEED",c.settlementUsdFeed);
        bytes calldata oracleArgs=_find(cfg.componentDeployer,certificates,bytes32("NATIVE_USD_FEED"),c.nativeUsdFeed);
        if(oracleArgs.length!=96 || keccak256(bytes.concat(abi.encode(cfg.wrappedNative),oracleArgs))!=cfg.nativeOraclePolicyHash)
            revert InvalidComponent();
        // Both USD wrappers must use the same sequencer and recovery delay. The settlement
        // wrapper itself is independently pinned as a chain USD-feed leaf by the Safe on Arbitrum.
        if(c.settlementUsdFeed!=cfg.settlementUsdFeed||settlementArgs.length!=96||keccak256(settlementArgs[32:])!=keccak256(oracleArgs[32:])
            ||(cfg.wrappedNative==cfg.settlementUsdc&&c.nativeUsdFeed!=c.settlementUsdFeed))revert InvalidComponent();
        _find(cfg.componentDeployer,certificates,bytes32("STATE_VERIFIER"),cfg.commandVerifier);
        _find(cfg.componentDeployer,certificates,bytes32("FINALITY_STORE"),cfg.finalityStore);
        FinalizedStateProofVerifier verifier=FinalizedStateProofVerifier(cfg.commandVerifier);
        CanonicalFinalityStore roots=CanonicalFinalityStore(cfg.finalityStore);
        if(address(verifier.roots())!=address(roots)||_readAddress(roots.admissions)!=coordinator
            ||_readAddress(roots.ethereumOracle)!=cfg.ethereumStateOracle||_readAddress(roots.router)!=cfg.ccipRouter
            ||roots.routerCodeHash()!=cfg.ccipRouter.codehash
            ||keccak256(abi.encode(homePolicy))!=cfg.homeConsensusPolicyHash
            ||homePolicy.chain!=42161||homePolicy.network!=cfg.sourceNetwork||homePolicy.kind!=2)revert InvalidComponent();
        FinalizedCheckpointReceiver mr=GovernanceEligibilityMirror(c.eligibilityMirror).receiver();
        _find(cfg.componentDeployer,certificates,bytes32("CHECKPOINT_RECEIVER"),address(mr));
        if(address(GovernanceEligibilityMirror(c.eligibilityMirror).principalWitness())!=c.principalWitness
            ||address(mr.verifier())!=address(verifier)||mr.sourceChain()!=42161||mr.sourceNetwork()!=cfg.sourceNetwork
            ||_readAddress(mr.sourceJournal)!=cfg.sourceMembershipJournal||mr.sourceCodeHash()!=cfg.sourceMembershipJournalCodeHash)revert InvalidComponent();
        if(_readAddress(IRemoteRegistry(c.registry).owner)!=coordinator||_readAddress(IRemoteVoting(c.voting).registry)!=c.registry
            ||_readAddress(GovernanceExposureJournal(c.exposure).bootstrap)!=coordinator
            ||_readAddress(GovernanceAdmissionRegistry(c.admissionGuard).catalogue)!=coordinator
            ||_readAddress(GovernanceAdmissionRegistry(c.admissionGuard).bootstrap)!=coordinator
            ||_readAddress(GovernanceAdmissionRegistry(c.admissionGuard).founder)!=cfg.founder
            ||_readAddress(IRemoteTreasuryGuardParent(c.admissionGuard).treasuryInstallationGuard)!=_readAddress(IRemoteTreasuryGuardParent(coordinator).treasuryInstallationGuard)
            ||_readAddress(IRemoteSafety(c.safety).governance)!=coordinator||_readAddress(IRemoteSafety(c.safety).principalWitness)!=c.principalWitness
            ||address(GovernanceCheckpointJournal(c.checkpointJournal).exposure())!=c.exposure
            ||address(GovernanceCheckpointJournal(c.checkpointJournal).membership())!=address(0)
            ||GovernanceCheckpointJournal(c.checkpointJournal).network()!=cfg.network)revert InvalidComponent();
        // Constructor provenance plus these exact read bindings make substituted
        // getters ineffective: all accepted objects have pinned creation code.
    }
}

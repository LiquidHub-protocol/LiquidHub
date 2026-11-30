// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as G}from "liquidhub-governance/GovernanceTypes.sol";
import {FactoryTypes as F}from "../FactoryTypes.sol";
import {GovernanceRemoteFamilyMirror as Mirror}from "./GovernanceRemoteFamilyMirror.sol";
import {GovernanceAdmissionRegistry as A}from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {FinalizedStateProofVerifier as V}from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {CanonicalComponentProof}from "liquidhub-governance/multichain/CanonicalComponentProof.sol";
import {CanonicalFinalityStore}from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {NativeV3Dossier}from "../NativeV3Dossier.sol";
import {MerkleProof}from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";
interface IPlanningPolicy {
    function portableComponentDeployer()external view returns(address);
    function creationRoot()external view returns(bytes32);
    function admissions()external view returns(A);
}
interface IPlanningDeployer {function companyPolicy()external view returns(IPlanningPolicy);}
interface IPlanningNetwork {function verifier()external view returns(V);function componentProof()external view returns(CanonicalComponentProof);}

/// @notice Fixed constructor for received family metadata. Only the parent
/// deployer may use it; neither a member nor the Safe can select another code
/// body or a generic call target.
contract RemoteFamilyMirrorConstructor {
    address public immutable deployer;
    bytes32[3] public nativeTemplates;
    mapping(bytes32=>bool) private _dossiers;
    mapping(bytes32 => uint64) private _marketObservations;
    error InvalidPublication();
    constructor(){deployer=msg.sender;}

    /// @notice Receive the same ordered genesis leaf consumed by the destination installation book.
    function proveNativeTemplates(bytes32[3] calldata templates,bytes32[] calldata proof) external {
        bytes32 root=IPlanningDeployer(deployer).companyPolicy().creationRoot();
        bytes32 leaf=keccak256(abi.encode(bytes32("PROTECTED_TEMPLATES"),keccak256(abi.encode(templates))));
        if(proof.length>7||!MerkleProof.verifyCalldata(proof,root,leaf))revert InvalidPublication();
        for(uint256 i;i<3;++i){
            if(templates[i]==0||(nativeTemplates[i]!=0&&nativeTemplates[i]!=templates[i]))revert InvalidPublication();
            nativeTemplates[i]=templates[i];
        }
    }

    /// @notice Verify the exact source validator's affirmative readback under irrevocable destination finality.
    function proveNativeDossier(bytes32 configurationHash,G.Profile profile,V.State calldata state,bytes[] calldata proof) external {
        bytes32 slot=NativeV3Dossier.receiptSlot(configurationHash,profile);
        (uint256 value,)=_finalizedValue(configurationHash,state,slot,proof);
        if(value!=1)revert InvalidPublication();
        _dossiers[keccak256(abi.encode(state.chainId,state.account,state.codeHash,slot))]=true;
    }

    function _finalizedValue(bytes32 configurationHash, V.State calldata state, bytes32 slot, bytes[] calldata proof)
        private view returns (uint256, uint64)
    {
        A admissions = IPlanningDeployer(deployer).companyPolicy().admissions();
        (,,bytes32 network,,) = admissions.chains(state.chainId);
        V verifier = IPlanningNetwork(address(admissions.networkAdmissions())).verifier();
        if (configurationHash == 0 || network == 0 || state.network != network
            || !CanonicalFinalityStore(address(verifier.roots())).irrevocableReceiptRoot(state.chainId, network, state.blockHash))
            revert InvalidPublication();
        return verifier.storageValue(state, slot, proof);
    }

    function proveProtectionMarket(bytes32 configurationHash, G.Profile profile, V.State calldata state, bytes[] calldata proof)
        external returns (bool)
    {
        bytes32 slot = G.protectionMarketSlot(configurationHash, profile);
        (uint256 observedAt, uint64 checkpointTime) = _finalizedValue(configurationHash, state, slot, proof);
        if (observedAt > checkpointTime || !G.freshProtectionMarket(observedAt)) revert InvalidPublication();
        bytes32 key = keccak256(abi.encode(state.chainId, state.account, state.codeHash, slot));
        if (observedAt <= _marketObservations[key]) return false;
        _marketObservations[key] = uint64(observedAt);
        return true;
    }

    function protectionMarketObservedAt(uint256 chain, address validator, bytes32 codeHash, bytes32 configurationHash, G.Profile profile)
        external view returns (uint64)
    {
        return _marketObservations[keccak256(abi.encode(chain, validator, codeHash, G.protectionMarketSlot(configurationHash, profile)))];
    }

    function nativeDossierProved(uint256 chain,address validator,bytes32 codeHash,bytes32 configurationHash,G.Profile profile) external view returns(bool){
        return _dossiers[keccak256(abi.encode(chain,validator,codeHash,NativeV3Dossier.receiptSlot(configurationHash,profile)))];
    }

    function _construction()private view returns(CanonicalComponentProof){
        A a=IPlanningDeployer(deployer).companyPolicy().admissions();
        return IPlanningNetwork(address(a.networkAdmissions())).componentProof();
    }
    function futureComponents(address target)external view returns(bytes32){return _construction().futureComponents(target);}
    function proveFutureComponent(bytes32 role,bytes calldata prefix,bytes calldata arguments,bytes32 salt,
        address coordinator,bytes32 protocol,bytes32[] calldata proof)external returns(address){
        return _construction().proveFutureComponent(role,prefix,arguments,salt,coordinator,protocol,proof);
    }
    function create(address gov,address founder,address catalogue,address coordinator,bytes32 certificate,
        G.ModelPublication calldata model,F.ChainBindings calldata bindings,address program,bytes32 hash,
        address installerPort,bytes32 installerPortCodeHash)external returns(address){
        require(msg.sender==deployer);
        return address(new Mirror(gov,founder,catalogue,coordinator,certificate,model,bindings,program,hash,
            installerPort,installerPortCodeHash));
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as G}from "liquidhub-governance/GovernanceTypes.sol";
import {FactoryTypes as F,IPoolSuiteValidator}from "../FactoryTypes.sol";

interface IMirrorConstructorOrigin {
    function deployer()external view returns(address);
    function protectionMarketObservedAt(uint256 chain,address validator,bytes32 codeHash,bytes32 configurationHash,G.Profile profile) external view returns(uint64);
    function nativeDossierProved(uint256 chain,address validator,bytes32 codeHash,bytes32 configurationHash,G.Profile profile)external view returns(bool);
}
interface IRemoteDossierPolicy {
    function dossierTerms(address port,bytes32 portCodeHash,uint256 chain,address founder,address treasury,
        address settlement,G.Profile profile,bytes calldata configuration) external view returns(bool,bytes32,bytes32);
}
interface INativeInstallerPrediction is IRemoteDossierPolicy {
    function companyMirrors(address mirror)external view returns(bool);
    function nativeInstallerPrediction(bytes32 id,address factory,address validator,bytes32 root,G.Profile profile,bytes calldata configuration)external pure returns(address);
}
interface IRemoteFamilyInstallerPort {
    function protocolId()external view returns(bytes32);
    function predictInstallation(bytes32 instanceId,address remoteFactory,address validator,bytes32 templateRoot,
        G.Profile profile,bytes calldata configuration)external view returns(address installer,F.Suite memory suite);
    /// @notice Interpret the configuration using this family's received economics and routing format.
    function dossierTerms(uint256 chain,address founder,address treasury,address settlement,G.Profile profile,
        bytes calldata configuration) external view returns(bool valid,bytes32 economics,bytes32 routingPolicy);
    function futureTargetsValid(uint256 chain,address coordinator,F.PlanTarget calldata target)external view returns(bool);
}
/// @notice Arbitrum metadata for a constructor-proven remote family. This
/// contract cannot deploy a local pool, hold assets, execute a free call or
/// pretend to validate live remote liquidity. Those checks run on the target.
contract GovernanceRemoteFamilyMirror {
    function familyVersion()external pure returns(bytes32){return keccak256("LIQUIDHUB_NATIVE_V3_FACTORY_V1");}
    address public immutable publisher;
    INativeInstallerPrediction private immutable _nativePrediction;
    address public immutable governance;
    address public immutable founder;
    address public immutable catalogue;
    uint256 public immutable remoteChainId;
    address public immutable remoteCoordinator;
    bytes32 public immutable networkCertificate;
    bytes32 public immutable remoteFactoryCodeHash;
    bytes32 public immutable remoteValidatorCodeHash;
    G.ModelPublication private _remote;
    F.ChainBindings private _bindings;
    address public immutable program;
    bytes32 public immutable programCodeHash;
    address public immutable installerPort;
    bytes32 public immutable installerPortCodeHash;
    error InvalidRemoteModel();
    constructor(address governance_,address founder_,address catalogue_,address coordinator_,bytes32 certificate_,
        G.ModelPublication memory remote_,F.ChainBindings memory bindings_,address program_,bytes32 hash_,
        address installerPort_,bytes32 installerPortHash_){
        require(governance_.code.length!=0&&catalogue_.code.length!=0&&founder_!=address(0)&&coordinator_!=address(0)
            &&certificate_!=0&&remote_.chainId!=block.chainid&&remote_.modelId!=0&&remote_.factory!=address(0)
            &&remote_.validator!=address(0)&&remote_.factoryCodeHash!=0&&remote_.validatorCodeHash!=0
            &&program_==address(0)&&hash_==0
            &&(installerPort_==address(0)?installerPortHash_==0:
                installerPort_.codehash==installerPortHash_
                    &&IRemoteFamilyInstallerPort(installerPort_).protocolId()==remote_.protocolId));
        _nativePrediction=INativeInstallerPrediction(IMirrorConstructorOrigin(msg.sender).deployer());
        publisher=msg.sender;governance=governance_;founder=founder_;catalogue=catalogue_;
        remoteChainId=remote_.chainId;remoteCoordinator=coordinator_;networkCertificate=certificate_;
        _remote=remote_;_bindings=bindings_;remoteFactoryCodeHash=remote_.factoryCodeHash;remoteValidatorCodeHash=remote_.validatorCodeHash;
        program=program_;programCodeHash=hash_;
        installerPort=installerPort_;installerPortCodeHash=installerPortHash_;
    }
    function protocolId()external view returns(bytes32){return _remote.protocolId;}
    function configurationDomain()external view returns(bytes32){return _remote.configurationDomain;}
    function remoteModel(bytes32 id)external view returns(G.ModelPublication memory){if(id!=_remote.modelId)revert InvalidRemoteModel();return _remote;}
    function remoteProgram(bytes32 id)external view returns(address,bytes32){if(id!=_remote.modelId)revert InvalidRemoteModel();return(program,programCodeHash);}
    function protectionMarketObservedAt(bytes32 configurationHash, G.Profile profile) external view returns (uint64) {
        return IMirrorConstructorOrigin(publisher).protectionMarketObservedAt(
            remoteChainId, _remote.validator, remoteValidatorCodeHash, configurationHash, profile
        );
    }

    function chainBindings()external view returns(F.ChainBindings memory){return _bindings;}
    function previewInstallationHash(bytes32 id,address validator,bytes32 root,G.Profile profile,bytes calldata raw)external view returns(bytes32){
        if(validator!=address(this)) revert InvalidRemoteModel();
        _checkPrediction(_remote.validator,root,profile,raw);
        if(installerPort!=address(0)){
            (,F.Suite memory suite)=_portPrediction(id,root,profile,raw);
            return keccak256(abi.encode(remoteChainId,_remote.factory,id,keccak256(raw),suite));
        }
        address predicted=_nativeInstaller(id,root,profile,raw);
        return F.predictedInstallationHash(remoteChainId,_remote.factory,id,keccak256(raw),predicted,profile);
    }
    function predictedInstaller(bytes32 id,IPoolSuiteValidator validator,bytes32 root,G.Profile profile,bytes calldata configuration)public view returns(address){
        _checkPrediction(address(validator),root,profile,configuration);
        if(installerPort==address(0))return _nativeInstaller(id,root,profile,configuration);
        (address installer,)=_portPrediction(id,root,profile,configuration);
        return installer;
    }
    function _checkPrediction(address validator,bytes32 root,G.Profile profile,bytes calldata configuration)private view{
        if(validator!=_remote.validator||root!=_remote.templateRoot||profile!=_remote.profile)revert InvalidRemoteModel();
        _assert(abi.decode(configuration,(F.PoolConfig)));
    }
    function _nativeInstaller(bytes32 id,bytes32 root,G.Profile profile,bytes calldata configuration)private view returns(address){
        return _nativePrediction.nativeInstallerPrediction(id,_remote.factory,_remote.validator,root,profile,configuration);
    }
    function _portPrediction(bytes32 id,bytes32 root,G.Profile profile,bytes calldata configuration)private view returns(address installer,F.Suite memory suite){
        if(installerPort.codehash!=installerPortCodeHash)revert InvalidRemoteModel();
        (installer,suite)=IRemoteFamilyInstallerPort(installerPort).predictInstallation(id,_remote.factory,_remote.validator,root,profile,configuration);
        if(!F.validPortSuite(installer,suite,profile))revert InvalidRemoteModel();
    }
    function dependencyDescriptor(bytes calldata raw,G.Profile profile)external view returns(bytes memory){
        return _descriptor(abi.decode(raw,(F.PoolConfig)),profile);
    }
    function dependencyDescriptor(F.PoolConfig calldata c,G.Profile profile)external view returns(bytes memory){return _descriptor(c,profile);}
    function _descriptor(F.PoolConfig memory c,G.Profile profile)private view returns(bytes memory){
        if(c.modelId!=_remote.modelId||profile!=_remote.profile)revert InvalidRemoteModel();
        F.ChainBindings storage b=_bindings;
        // A protocol name alone does not identify the venue mechanics. A
        // Sushi-like V3 family keeps the V1 descriptor; a genuinely different
        // venue opts into V2 with an unambiguous configuration marker.
        bytes32 marker;uint256 offset;
        if(c.liquidityRoutes.length>=64){bytes memory routes=c.liquidityRoutes;
            assembly("memory-safe"){offset:=mload(add(routes,32)) marker:=mload(add(routes,64))}
        }
        if(offset==32&&marker==keccak256("LIQUIDHUB_FAMILY_VENUE_V1")){
            F.FamilyVenueEnvelope memory venue=abi.decode(c.liquidityRoutes,(F.FamilyVenueEnvelope));
            if(keccak256(abi.encode(venue))!=keccak256(c.liquidityRoutes)
                ||venue.schema==0||venue.venueData.length==0)
                revert InvalidRemoteModel();
            return abi.encode(G.FamilyAssetDependencies(venue.schema,c.modelId,_remote.protocolId,remoteChainId,profile,
                b.treasury,c.token0,c.token1,c.dexPool,c.feed0,c.feed1,c.maxAge0,c.maxAge1,c.fee,
                c.decimals0,c.decimals1,c.aavePool,c.aTokenCollateral,c.variableDebtVolatile,
                venue.venueData,c.token0Route,c.token1Route,venue.routes));
        }
        return abi.encode(G.AssetDependencies("LIQUIDHUB_ASSETS_V1",remoteChainId,profile,b.uniswapFactory,b.positionManager,
            b.swapRouter,b.treasury,c.token0,c.token1,c.dexPool,c.feed0,c.feed1,c.maxAge0,c.maxAge1,c.fee,c.decimals0,c.decimals1,
            c.aavePool,c.aTokenCollateral,c.variableDebtVolatile,c.token0Route,c.token1Route,c.liquidityRoutes));
    }
    function remoteModelHash()external view returns(bytes32){return keccak256(abi.encode(_remote));}
    function _terms(bytes memory raw) private view returns(bool,bytes32,bytes32) {
        return _nativePrediction.dossierTerms(installerPort,installerPortCodeHash,remoteChainId,
            founder,_bindings.treasury,_bindings.settlementUsdc,_remote.profile,raw);
    }
    function economicHash(F.PoolConfig calldata c)external view returns(bytes32){
        if(installerPort==address(0))return F.economicHash(remoteChainId,founder,_bindings.treasury,c);
        if(!G.validPoolCommission(c.commissionBps)||c.modelId!=_remote.modelId)revert InvalidRemoteModel();
        (,bytes32 economics,)=_terms(abi.encode(c));return economics;
    }
    function _economics(F.PoolConfig memory c,bytes memory raw)private view returns(bytes32){
        if(installerPort==address(0))return F.economicHash(remoteChainId,founder,_bindings.treasury,c);
        (,bytes32 economics,)=_terms(raw);return economics;
    }
    function dossierConfigurationValid(bytes calldata raw,G.Profile profile)external view returns(bool){
        F.PoolConfig memory c=abi.decode(raw,(F.PoolConfig));
        if(profile!=_remote.profile||c.modelId!=_remote.modelId||!G.validPoolCommission(c.commissionBps))return false;
        if((installerPort==address(0)||!_nativePrediction.companyMirrors(address(this)))&&!IMirrorConstructorOrigin(publisher).nativeDossierProved(
            remoteChainId,_remote.validator,remoteValidatorCodeHash,keccak256(raw),profile))return false;
        (bool valid,bytes32 economics,)=_terms(raw);
        return valid&&economics==_remote.economicHash;
    }
    function configurationSummary(bytes calldata raw)external view returns(bytes32,bytes32,uint24,bytes32,bytes32){
        F.PoolConfig memory c=abi.decode(raw,(F.PoolConfig));_assert(c);
        return(c.instanceId,c.modelId,c.fee,c.calibrationDigest,_economics(c,raw));
    }
    function validateConfiguration(bytes calldata raw,G.Profile profile)external view{
        F.PoolConfig memory c=abi.decode(raw,(F.PoolConfig));_assert(c);if(profile!=_remote.profile)revert InvalidRemoteModel();
    }
    function _assert(F.PoolConfig memory c)private view{
        if(c.instanceId==0||c.modelId!=_remote.modelId||!G.validPoolCommission(c.commissionBps)||c.token0==address(0)||c.token0>=c.token1
            ||c.dexPool==address(0)||c.feed0==address(0)||c.feed1==address(0)||c.fee==0
            ||c.fee>(_remote.profile==G.Profile.EXPOSED?3000:1000)||c.calibrationDigest==0||c.operationalEvidenceDigest==0)revert InvalidRemoteModel();
    }
    function verifyFirstComponent(bytes32,bytes32,address)external pure returns(bool){return false;}
    function verifyInstallation(bytes32,address,bytes32)external pure returns(bool){return false;}
}

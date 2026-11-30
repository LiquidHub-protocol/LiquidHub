// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {ReceivedCodeIdentity}from "./ReceivedCodeIdentity.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {ExternalDependencyLib as D} from "./ExternalDependencyLib.sol";

interface IExtensionConstitution {function installationSealed()external view returns(bool);function founder()external view returns(address);}
interface IV3VenueIdentity {function factory()external view returns(address);}

/// @notice Company-approved DEX identities. Only the founding Safe can
/// publish a venue; members can authorize pools using published contract families.
contract GovernanceExtensionRegistry {
    address public immutable admissions;
    address public immutable bootstrap;
    ReceivedCodeIdentity public codeIdentity;
    address public aaveProvider;
    address public aavePool;
    bytes32 public routingPolicy;
    bool public resourcesConfigured;
    struct Venue {
        uint256 chain;uint8 profile;address factory;address positionManager;address swapRouter;
        address aaveProvider;address aavePool;bytes32 routingPolicy;
        bytes32 factoryRule;bytes32 managerRule;bytes32 routerRule;
    }
    mapping(bytes32=>Venue)private _venues;
    function externalDependencyRequirements(bytes32 protocolId,bytes calldata descriptor) external pure
        returns(D.Dependency[] memory,uint256,T.Profile){return D.requirements(protocolId,descriptor);}
    error InvalidProgram();
    event VenuePublished(bytes32 indexed identity,uint256 indexed chain,address factory,address positionManager,address swapRouter);
    constructor(address admissions_) {
        require(admissions_.code.length!=0);
        admissions=admissions_;bootstrap=msg.sender;
    }
    function configureCodeIdentity(ReceivedCodeIdentity identity)external{
        if(msg.sender!=bootstrap||IExtensionConstitution(admissions).installationSealed()
            ||address(codeIdentity)!=address(0)||address(identity).code.length==0)revert InvalidProgram();
        codeIdentity=identity;
    }
    function configureResources(address provider,address pool,bytes32 routing)external{
        if(msg.sender!=bootstrap||IExtensionConstitution(admissions).installationSealed()||resourcesConfigured
            ||(provider==address(0))!=(pool==address(0)))revert InvalidProgram();
        aaveProvider=provider;aavePool=pool;routingPolicy=routing;resourcesConfigured=true;
    }
    function venueKey(Venue memory v)public pure returns(bytes32){
        return keccak256(abi.encode(v.chain,v.profile,v.factory,v.positionManager,v.swapRouter,v.aaveProvider,v.aavePool,v.routingPolicy));
    }
    /// @notice Company approval of exact external DEX dependencies; never a member vote.
    function publishVenue(Venue calldata v)external returns(bytes32 id){
        if(msg.sender!=IExtensionConstitution(admissions).founder())revert InvalidProgram();
        _assertVenue(v);id=venueKey(v);
        if(_venues[id].factory!=address(0))return id;
        _venues[id]=v;emit VenuePublished(id,v.chain,v.factory,v.positionManager,v.swapRouter);
    }
    function venue(bytes32 id)external view returns(Venue memory){return _venues[id];}
    function assertVenue(bytes32 id)external view{_assertVenue(_venues[id]);}
    function _assertVenue(Venue memory v)private view{
        if(v.chain!=block.chainid||v.profile>2||v.factory==address(0)||address(codeIdentity)==address(0)||!resourcesConfigured
            ||v.routingPolicy!=routingPolicy
            ||(v.profile==1?(v.aaveProvider!=aaveProvider||v.aavePool!=aavePool||aavePool==address(0))
                :(v.aaveProvider!=address(0)||v.aavePool!=address(0))))revert InvalidProgram();
        if(codeIdentity.assertIdentity(v.factory,v.factoryRule)!=1
            ||codeIdentity.assertIdentity(v.positionManager,v.managerRule)!=2
            ||codeIdentity.assertIdentity(v.swapRouter,v.routerRule)!=3)revert InvalidProgram();
        if(IV3VenueIdentity(v.positionManager).factory()!=v.factory||IV3VenueIdentity(v.swapRouter).factory()!=v.factory)revert InvalidProgram();
    }
}

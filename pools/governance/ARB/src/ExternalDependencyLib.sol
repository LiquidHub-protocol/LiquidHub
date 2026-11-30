// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as T} from "./GovernanceTypes.sol";

/// @notice Role-bound dependency identities. Compiled into the existing
/// extension registry; no separately deployed library or new authority.
library ExternalDependencyLib {
    struct Dependency { bytes32 key; uint8 kind; address subject; address related; bytes32 context; }
    // Roles: token, token/USD feed, collateral receipt, variable debt receipt,
    // stable pair, Curve pool, Fluid pool, Augustus, executor, future venue data.
    struct Routing {
        address curve; address fluid; address augustus; address executor;
        uint24 alternativeFee; uint64 minVeloraTvlUsd; address fluidToken0;
        uint32 maxExternalSwapUsd; uint16 maxExternalTvlBps; uint24 hedgeAlternativeFee;
        address executor2; address executor3; address executor4; address hedgeBridgeToken;
        uint24 hedgeBridgeFee0; uint24 hedgeBridgeFee1;
    }

    error InvalidReview();

    function requirements(bytes32 protocolId, bytes memory descriptor)
        internal pure returns (Dependency[] memory list, uint256 chain, T.Profile profile)
    {
        if (descriptor.length < 64 || descriptor.length > 12288 || protocolId == 0) revert InvalidReview();
        uint256 marker;
        assembly ("memory-safe") { marker := mload(add(descriptor, 64)) }
        T.AssetDependencies memory d;
        bytes32 venueContext;
        if (marker > 12288) {
            T.FamilyAssetDependencies memory f = abi.decode(descriptor, (T.FamilyAssetDependencies));
            if (keccak256(abi.encode(f)) != keccak256(descriptor) || f.protocolId != protocolId
                || f.schema == 0 || f.venueData.length == 0) revert InvalidReview();
            d.chainId=f.chainId; d.profile=f.profile; d.token0=f.token0; d.token1=f.token1;
            d.feed0=f.feed0; d.feed1=f.feed1; d.maxAge0=f.maxAge0; d.maxAge1=f.maxAge1;
            d.decimals0=f.decimals0; d.decimals1=f.decimals1; d.aavePool=f.aavePool;
            d.aTokenCollateral=f.aTokenCollateral; d.variableDebtVolatile=f.variableDebtVolatile;
            d.token0Route=f.token0Route; d.token1Route=f.token1Route; d.liquidityRoutes=f.liquidityRoutes;
            // Unknown future venue data is never interpreted as native V3.
            venueContext=keccak256(abi.encode(protocolId,f.schema,f.venueData));
        } else {
            d=abi.decode(descriptor,(T.AssetDependencies));
            if (keccak256(abi.encode(d)) != keccak256(descriptor)
                || keccak256(bytes(d.schema)) != keccak256("LIQUIDHUB_ASSETS_V1")) revert InvalidReview();
        }
        chain=d.chainId; profile=d.profile;
        if (chain==0 || d.token0==address(0) || d.token0>=d.token1 || d.feed0==address(0) || d.feed1==address(0)
            || d.decimals0>18 || d.decimals1>18 || d.maxAge0<1 hours || d.maxAge0>2 days
            || d.maxAge1<1 hours || d.maxAge1>2 days) revert InvalidReview();
        list=new Dependency[](32); uint256 n;
        n=_put(list,n,chain,0,d.token0,address(0),bytes32(0));
        n=_put(list,n,chain,0,d.token1,address(0),bytes32(0));
        n=_put(list,n,chain,1,d.token0,d.feed0,keccak256(abi.encode(d.maxAge0,d.decimals0)));
        n=_put(list,n,chain,1,d.token1,d.feed1,keccak256(abi.encode(d.maxAge1,d.decimals1)));
        if(profile==T.Profile.DN){
            if(d.aavePool==address(0)||d.aTokenCollateral==address(0)||d.variableDebtVolatile==address(0))revert InvalidReview();
            n=_put(list,n,chain,2,d.token1,d.aTokenCollateral,bytes32(uint256(uint160(d.aavePool))));
            n=_put(list,n,chain,3,d.token0,d.variableDebtVolatile,bytes32(uint256(uint160(d.aavePool))));
        }
        if(profile==T.Profile.STABLE)n=_put(list,n,chain,4,d.token0,d.token1,bytes32(0));
        if(venueContext!=0){
            n=_put(list,n,chain,9,address(0),address(0),venueContext);
            // A future company-received family owns its route encoding. Bind
            // opaque paths exactly, rather than assuming a V3 byte layout.
            if(d.token0Route.length!=0)n=_put(list,n,chain,9,d.token0,address(0),keccak256(abi.encode(protocolId,d.token0Route)));
            if(d.token1Route.length!=0)n=_put(list,n,chain,9,d.token1,address(0),keccak256(abi.encode(protocolId,d.token1Route)));
        }else{
            n=_route(list,n,chain,d.token0Route); n=_route(list,n,chain,d.token1Route);
        }
        if(d.liquidityRoutes.length!=0){
            if(venueContext!=0){
                n=_put(list,n,chain,9,address(0),address(0),keccak256(abi.encode(protocolId,d.liquidityRoutes)));
            }else{
                if(d.liquidityRoutes.length!=16*32)revert InvalidReview();
                Routing memory r=abi.decode(d.liquidityRoutes,(Routing));
                bytes32 pair=keccak256(abi.encode(d.token0,d.token1));
                if(r.curve!=address(0))n=_put(list,n,chain,5,r.curve,address(0),pair);
                if(r.fluid!=address(0))n=_put(list,n,chain,6,r.fluid,r.fluidToken0,pair);
                if(r.augustus!=address(0))n=_put(list,n,chain,7,r.augustus,address(0),bytes32(0));
                address[4]memory executors=[r.executor,r.executor2,r.executor3,r.executor4];
                for(uint256 i;i<4;++i)if(executors[i]!=address(0)){
                    if(r.augustus==address(0))revert InvalidReview();
                    n=_put(list,n,chain,8,executors[i],r.augustus,bytes32(0));
                }
                if(r.hedgeBridgeToken!=address(0))n=_put(list,n,chain,0,r.hedgeBridgeToken,address(0),bytes32(0));
            }
        }
        assembly ("memory-safe") { mstore(list,n) }
    }

    function _route(Dependency[] memory list,uint256 n,uint256 chain,bytes memory route) private pure returns(uint256){
        if(route.length==0)return n;
        if(route.length!=43&&route.length!=66)revert InvalidReview();
        for(uint256 i; i<route.length; i+=23){
            address token;
            assembly("memory-safe"){token:=shr(96,mload(add(add(route,32),i)))}
            if(token==address(0))revert InvalidReview();
            n=_put(list,n,chain,0,token,address(0),bytes32(0));
        }
        return n;
    }
    function _put(Dependency[] memory list,uint256 n,uint256 chain,uint8 kind,address subject,address related,bytes32 context)
        private pure returns(uint256)
    {
        bytes32 key=dependencyKey(chain,kind,subject,related,context);
        for(uint256 i;i<n;++i)if(list[i].key==key)return n;
        if(n==list.length)revert InvalidReview();
        list[n]=Dependency(key,kind,subject,related,context);return n+1;
    }

    function dependencyKey(uint256 chain,uint8 kind,address subject,address related,bytes32 context)
        internal pure returns(bytes32)
    {
        return keccak256(abi.encode("LIQUIDHUB_DEPENDENCY_V1",chain,kind,subject,related,context));
    }
}

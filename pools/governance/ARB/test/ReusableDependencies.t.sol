// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {PoolExternalAddressReview as Review} from "../src/PoolExternalAddressReview.sol";
import {FinalizedStateProofVerifier as Verifier} from "../src/FinalizedStateProofVerifier.sol";
import {PoolAuthorTerms} from "../src/PoolAuthorTerms.sol";
import {ExternalDependencyLib as D} from "../src/ExternalDependencyLib.sol";

/// @dev Only the company-published descriptor port and catalogue are fixtures.
/// Dependency extraction, role isolation and the permanent registry are real.
contract DependencyDescriptorFixture {
    function dependencyDescriptor(bytes calldata raw,T.Profile) external pure returns(bytes memory){return raw;}
}
contract DependencyCatalogueFixture {
    Review public review;
    DependencyDescriptorFixture private validator=new DependencyDescriptorFixture();
    mapping(bytes32=>bytes)private configurations;
    uint256 public chain=42161;
    T.Profile public profile;
    constructor(address safe){review=new Review(safe);}
    function admissionRegistry()external view returns(address){return address(this);}
    function extensions()external view returns(address){return address(this);}
    function externalDependencyRequirements(bytes32 protocolId,bytes calldata raw)external pure returns(D.Dependency[]memory,uint256,T.Profile){return D.requirements(protocolId,raw);}
    function setDomain(uint256 c,T.Profile p)external{chain=c;profile=p;}
    function configuration(bytes32 h)external view returns(bytes memory){return configurations[h];}
    function publish(bytes memory raw)external returns(bytes32 h){h=keccak256(raw);configurations[h]=raw;}
    function model(bytes32 id)external view returns(T.ModelPublication memory m,bool,uint64){
        m.modelId=id;m.protocolId=bytes32("UNISWAP_V3");m.chainId=chain;m.profile=profile;
        m.validator=address(validator);m.validatorCodeHash=address(validator).codehash;
        return(m,id!=0,1);
    }
}
contract ReusableDependenciesTest is Test {
    address private constant SAFE=address(0x500);
    bytes32 private constant MODEL=bytes32("model");
    DependencyCatalogueFixture private catalogue;
    Review private review;
    function setUp()public{catalogue=new DependencyCatalogueFixture(SAFE);review=catalogue.review();}
    function _assets(address a,address b)private pure returns(T.AssetDependencies memory d){
        d.schema="LIQUIDHUB_ASSETS_V1";d.chainId=42161;d.profile=T.Profile.EXPOSED;
        d.token0=a;d.token1=b;d.decimals0=18;d.decimals1=18;
        d.feed0=address(uint160(a)+1000);d.feed1=address(uint160(b)+1000);d.maxAge0=1 days;d.maxAge1=1 days;
    }
    function _approve(T.AssetDependencies memory d)private returns(bytes32 h){
        h=catalogue.publish(abi.encode(d));vm.prank(SAFE);review.approveDependencies(MODEL,h);
    }
    function _assert(T.AssetDependencies memory d)private{
        bytes32 h=catalogue.publish(abi.encode(d));review.assertApproved(bytes32("any new pool"),MODEL,h);
    }
    function testRemoteAuthorProofChecksTheSameFinalizedRegistryBeforeOpening() public {
        vm.warp(10 days);
        T.AssetDependencies memory d=_assets(address(10),address(20));
        d.chainId=8453; catalogue.setDomain(d.chainId,d.profile);
        bytes memory descriptor=abi.encode(d);
        address keeper=address(201);
        bytes memory raw=bytes.concat(descriptor,abi.encode(address(202),keeper,uint256(1 ether),keccak256("LIQUIDHUB_POOL_AUTHOR_V1")));
        T.InstanceRequest memory r;r.rpcReportDigest=keccak256("tested RPC capabilities");r.modelId=MODEL;r.chainId=d.chainId;r.configurationHash=catalogue.publish(raw);
        (T.ModelPublication memory remote,,)=catalogue.model(MODEL);
        remote.factory=address(203);remote.factoryCodeHash=keccak256("target factory");
        address registryAddress=address(204);bytes32 network=keccak256("target");bytes32 header=keccak256("finalized");
        vm.mockCall(remote.validator,abi.encodeWithSignature("remoteModel(bytes32)",MODEL),abi.encode(remote));
        vm.mockCall(remote.validator,abi.encodeWithSignature("dependencyDescriptor(bytes,uint8)",raw,d.profile),abi.encode(descriptor));
        vm.mockCall(remote.validator,abi.encodeWithSignature("chainBindings()"),abi.encode(address(1),address(2),registryAddress));
        vm.mockCall(address(catalogue),abi.encodeWithSignature("chains(uint256)",d.chainId),abi.encode(address(1),address(2),network,address(this),address(this).codehash));
        vm.mockCall(address(catalogue),abi.encodeWithSignature("governance()"),abi.encode(address(this)));
        vm.mockCall(address(this),abi.encodeWithSignature("registry()"),abi.encode(address(this)));
        bytes32 identity=review.identityOf(r);bytes32 index=keccak256("received registry mapping slot");
        vm.mockCall(address(this),abi.encodeWithSignature("poolIdentitySlot(bytes32)",identity),abi.encode(index));
        bytes[] memory nodes=new bytes[](1);nodes[0]=hex"01";
        Verifier.State memory s=Verifier.State(d.chainId,network,header,remote.factory,remote.factoryCodeHash,nodes);
        Verifier.State memory directory=Verifier.State(d.chainId,network,header,registryAddress,keccak256("target registry"),nodes);
        vm.mockCall(address(this),abi.encodeCall(Verifier.storageValue,(s,PoolAuthorTerms.proofSlot(r.configurationHash,keeper,r.rpcReportDigest),nodes)),abi.encode(block.timestamp,uint64(block.timestamp)));
        bytes memory directoryCall=abi.encodeCall(Verifier.storageValue,(directory,index,nodes));
        vm.mockCall(address(this),directoryCall,abi.encode(uint256(123),uint64(block.timestamp)));
        vm.expectRevert(Review.InvalidReview.selector);review.proveRemoteKeeper(r,s,nodes,directory,nodes);
        vm.mockCall(address(this),directoryCall,abi.encode(uint256(0),uint64(block.timestamp)));
        assertTrue(review.proveRemoteKeeper(r,s,nodes,directory,nodes));
        assertFalse(review.proveRemoteKeeper(r,s,nodes,directory,nodes));
        directory.blockHash=keccak256("other finalized block");
        vm.expectRevert(Review.InvalidReview.selector);review.proveRemoteKeeper(r,s,nodes,directory,nodes);
        directory.blockHash=header;directory.account=address(999);
        vm.expectRevert(Review.InvalidReview.selector);review.proveRemoteKeeper(r,s,nodes,directory,nodes);
    }

    function testKnownTokensCanBeRecombinedWithoutNewSafeApproval()public{
        _approve(_assets(address(10),address(30)));
        _approve(_assets(address(20),address(30)));
        T.AssetDependencies memory combined=_assets(address(10),address(20));
        combined.dexPool=address(999);combined.fee=3000; // Live factory and fee checks remain in the suite validator.
        _assert(combined);
        (D.Dependency[]memory list,bool[]memory approved)=review.dependencies(MODEL,keccak256(abi.encode(combined)));
        assertEq(list.length,4);for(uint256 i;i<approved.length;++i)assertTrue(approved[i]);
    }
    function _preapprove(T.AssetDependencies memory d)private{
        vm.startPrank(SAFE);
        review.approveToken(d.chainId,d.token0);review.approveToken(d.chainId,d.token1);
        review.approveUsdOracle(d.chainId,d.token0,d.feed0,d.maxAge0,d.decimals0);
        review.approveUsdOracle(d.chainId,d.token1,d.feed1,d.maxAge1,d.decimals1);
        vm.stopPrank();
    }
    function testSafeCanPreapproveBeforeAnyModelOrPoolRequestAndReuseEntries()public{
        T.AssetDependencies memory a=_assets(address(10),address(30));_preapprove(a);
        T.AssetDependencies memory b=_assets(address(20),address(30));_preapprove(b);
        D.Routing memory routes;routes.augustus=address(900);routes.executor=address(901);
        vm.startPrank(SAFE);review.approveVelora(42161,routes.augustus);
        review.approveVeloraExecutor(42161,routes.augustus,routes.executor);vm.stopPrank();
        T.AssetDependencies memory combined=_assets(address(10),address(20));combined.liquidityRoutes=abi.encode(routes);
        _assert(combined); // First configuration appears only after the Safe registrations.
        bytes32 tokenKey=D.dependencyKey(42161,0,address(10),address(0),bytes32(0));
        vm.recordLogs();vm.prank(SAFE);review.approveToken(42161,address(10));
        assertEq(vm.getRecordedLogs().length,0);assertTrue(review.approvedDependencies(tokenKey));
        combined.chainId=8453;catalogue.setDomain(8453,T.Profile.EXPOSED);
        bytes32 h=catalogue.publish(abi.encode(combined));vm.expectRevert();review.assertApproved(bytes32("other chain"),MODEL,h);
    }
    function testSafeCanSuspendOneApprovedDependencyForFuturePoolsWithoutErasingApproval()public{
        T.AssetDependencies memory d=_assets(address(10),address(20));
        _approve(d);_assert(d);
        bytes32 key=D.dependencyKey(42161,0,d.token0,address(0),bytes32(0));
        bytes32 evidence=keccak256("service incident");
        vm.expectRevert(Review.Unauthorized.selector);
        review.setDependencySuspended(key,true,evidence);
        vm.prank(SAFE);review.setDependencySuspended(key,true,evidence);
        assertTrue(review.approvedDependencies(key));
        assertTrue(review.suspendedDependencies(key));
        bytes32 hash=catalogue.publish(abi.encode(d));
        vm.expectRevert(Review.DependencySuspended.selector);
        review.assertApproved(bytes32("future pool"),MODEL,hash);
        (D.Dependency[] memory list,bool[] memory available)=review.dependencies(MODEL,hash);
        bool found;for(uint256 i;i<list.length;++i)if(list[i].key==key){found=true;assertFalse(available[i]);}
        assertTrue(found);
        vm.prank(SAFE);review.approveDependencies(MODEL,hash);
        assertTrue(review.suspendedDependencies(key));
        vm.prank(SAFE);review.setDependencySuspended(key,false,evidence);
        _assert(d);
        vm.prank(SAFE);vm.expectRevert(Review.InvalidReview.selector);
        review.setDependencySuspended(bytes32("unknown"),true,evidence);
    }
    function testDirectPreapprovalsAreSafeOnlyAndCannotConferOtherRoles()public{
        T.AssetDependencies memory d=_assets(address(10),address(20));
        vm.expectRevert();review.approveToken(42161,d.token0);
        _preapprove(d);
        vm.expectRevert();review.approveUsdOracle(42161,d.token0,d.feed0,1 days,18);
        vm.expectRevert();review.approveVelora(42161,address(900));
        vm.prank(SAFE);review.approveVelora(42161,address(900));
        vm.expectRevert();review.approveVeloraExecutor(42161,address(900),address(901));
        assertFalse(review.approvedDependencies(D.dependencyKey(42161,7,d.token0,address(0),bytes32(0))));
        d.feed0=address(777);bytes32 h=catalogue.publish(abi.encode(d));
        vm.expectRevert();review.assertApproved(bytes32("unapproved oracle"),MODEL,h);
        vm.prank(SAFE);review.approveUsdOracle(42161,d.token0,d.feed0,d.maxAge0,d.decimals0);_assert(d);
    }
    function testDirectPreapprovalRejectsMissingRelationsAndInvalidInputs()public{
        vm.startPrank(SAFE);
        vm.expectRevert();review.approveToken(0,address(10));
        vm.expectRevert();review.approveToken(42161,address(0));
        vm.expectRevert();review.approveUsdOracle(42161,address(10),address(110),1 days,18);
        review.approveToken(42161,address(10));
        vm.expectRevert();review.approveUsdOracle(42161,address(10),address(0),1 days,18);
        vm.expectRevert();review.approveUsdOracle(42161,address(10),address(110),3599,18);
        vm.expectRevert();review.approveUsdOracle(42161,address(10),address(110),172801,18);
        vm.expectRevert();review.approveUsdOracle(42161,address(10),address(110),1 days,19);
        vm.expectRevert();review.approveVelora(42161,address(0));
        vm.expectRevert();review.approveVeloraExecutor(42161,address(900),address(901));
        review.approveVelora(42161,address(900));
        vm.expectRevert();review.approveVeloraExecutor(42161,address(900),address(0));
        vm.stopPrank();
    }
    function testNewTokenOrOracleIsBlockedUntilOnePermanentSafeApproval()public{
        _approve(_assets(address(10),address(30)));
        T.AssetDependencies memory added=_assets(address(10),address(20));
        bytes32 h=catalogue.publish(abi.encode(added));vm.expectRevert();review.assertApproved(bytes32("new"),MODEL,h);
        vm.prank(address(0xB0B));vm.expectRevert();review.approveDependencies(MODEL,h);
        vm.prank(SAFE);review.approveDependencies(MODEL,h);_assert(added);
        added.feed0=address(777);h=catalogue.publish(abi.encode(added));
        vm.expectRevert();review.assertApproved(bytes32("changed oracle"),MODEL,h);
        vm.prank(SAFE);review.approveDependencies(MODEL,h);_assert(added);
        vm.prank(SAFE);vm.expectRevert();review.revokeExternalAddresses(bytes32("new"));
        _assert(added);
    }
    function testApprovalCannotBeReusedOnAnotherChainOrForDifferentFeedAge()public{
        T.AssetDependencies memory d=_assets(address(10),address(20));_approve(d);
        d.chainId=8453;catalogue.setDomain(8453,T.Profile.EXPOSED);
        bytes32 h=catalogue.publish(abi.encode(d));vm.expectRevert();review.assertApproved(bytes32("other chain"),MODEL,h);
        catalogue.setDomain(42161,T.Profile.EXPOSED);d.chainId=42161;d.maxAge0=2 days;
        h=catalogue.publish(abi.encode(d));vm.expectRevert();review.assertApproved(bytes32("new age"),MODEL,h);
    }
    function testApprovedRouteTokensCanBeRecombinedButUnknownHopCannot()public{
        _approve(_assets(address(10),address(30)));_approve(_assets(address(20),address(30)));
        T.AssetDependencies memory d=_assets(address(10),address(20));
        d.token0Route=abi.encodePacked(address(10),uint24(500),address(30),uint24(100),address(20));_assert(d);
        d.token0Route=abi.encodePacked(address(10),uint24(500),address(99),uint24(100),address(20));
        bytes32 h=catalogue.publish(abi.encode(d));vm.expectRevert();review.assertApproved(bytes32("unknown hop"),MODEL,h);
    }
    function testStableClassAndAaveReceiptRolesRequireTheirOwnApproval()public{
        T.AssetDependencies memory d=_assets(address(10),address(20));_approve(d);
        catalogue.setDomain(42161,T.Profile.STABLE);d.profile=T.Profile.STABLE;
        bytes32 h=catalogue.publish(abi.encode(d));vm.expectRevert();review.assertApproved(bytes32("stable"),MODEL,h);
        _approve(d);_assert(d);
        catalogue.setDomain(42161,T.Profile.DN);d.profile=T.Profile.DN;
        d.aavePool=address(50);d.aTokenCollateral=address(51);d.variableDebtVolatile=address(52);
        h=catalogue.publish(abi.encode(d));vm.expectRevert();review.assertApproved(bytes32("dn"),MODEL,h);
        _approve(d);_assert(d);
        (d.aTokenCollateral,d.variableDebtVolatile)=(d.variableDebtVolatile,d.aTokenCollateral);
        h=catalogue.publish(abi.encode(d));vm.expectRevert();review.assertApproved(bytes32("wrong receipt roles"),MODEL,h);
    }
    function testSameVeloraAndExecutorCanServeAnotherPairButCannotSwapRoles()public{
        T.AssetDependencies memory a=_assets(address(10),address(30));
        D.Routing memory route;route.augustus=address(90);route.executor=address(91);a.liquidityRoutes=abi.encode(route);_approve(a);
        _approve(_assets(address(20),address(30)));
        T.AssetDependencies memory b=_assets(address(10),address(20));b.liquidityRoutes=abi.encode(route);_assert(b);
        (route.augustus,route.executor)=(route.executor,route.augustus);b.liquidityRoutes=abi.encode(route);
        bytes32 h=catalogue.publish(abi.encode(b));vm.expectRevert();review.assertApproved(bytes32("wrong role"),MODEL,h);
    }
    function testFutureFamilyRoutesUseTheirOwnEncodingAndExactPermanentApproval()public{
        T.AssetDependencies memory native=_assets(address(10),address(20));
        T.FamilyAssetDependencies memory f;
        f.schema=keccak256("COMPANY_RECEIVED_FAMILY_V2");f.protocolId=bytes32("UNISWAP_V3");
        f.chainId=native.chainId;f.profile=native.profile;f.token0=native.token0;f.token1=native.token1;
        f.feed0=native.feed0;f.feed1=native.feed1;f.maxAge0=native.maxAge0;f.maxAge1=native.maxAge1;
        f.decimals0=native.decimals0;f.decimals1=native.decimals1;
        f.venueData=abi.encode(address(900),uint8(2));
        f.token0Route=abi.encode(address(901),address(902),uint8(3)); // Not a V3 path.
        f.liquidityRoutes=new bytes(16*32); // Same length as V3 is still opaque here.
        bytes32 h=catalogue.publish(abi.encode(f));
        vm.expectRevert();review.assertApproved(bytes32("future pool"),MODEL,h);
        vm.prank(SAFE);review.approveDependencies(MODEL,h);
        review.assertApproved(bytes32("another pool"),MODEL,h);
        f.token0Route=abi.encode(address(901),address(903),uint8(3));
        h=catalogue.publish(abi.encode(f));
        vm.expectRevert();review.assertApproved(bytes32("changed opaque route"),MODEL,h);
        vm.prank(SAFE);review.approveDependencies(MODEL,h);
        review.assertApproved(bytes32("received route"),MODEL,h);
        f.liquidityRoutes[0]=bytes1(uint8(1));h=catalogue.publish(abi.encode(f));
        vm.expectRevert();review.assertApproved(bytes32("changed opaque liquidity"),MODEL,h);
    }
}

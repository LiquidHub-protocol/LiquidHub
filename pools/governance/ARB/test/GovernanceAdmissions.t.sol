// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceFixture} from "./Governance.t.sol";
import {ApprovedFactoryMock, ValidatorMock} from "./Catalogue.t.sol";
import {GovernanceAdmissionRegistry} from "../src/GovernanceAdmissionRegistry.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";

contract StableModelRootBoundary {
    bytes32 public immutable usdFeedsRoot;
    bytes32 public immutable stablePairsRoot;
    bytes32 public immutable configurationDomain;
    constructor(bytes32 feeds,bytes32 pairs,bytes32 domain){
        usdFeedsRoot=feeds;stablePairsRoot=pairs;configurationDomain=domain;
    }
}

contract FamilyAssetVerifierMock {
    bytes32 public immutable schema;
    bytes32 public immutable protocolId;
    bool public allowed = true;
    constructor(bytes32 schema_, bytes32 protocolId_) { schema = schema_; protocolId = protocolId_; }
    function setAllowed(bool value) external { allowed = value; }
    function assertDependencies(bytes calldata descriptor) external view returns (bool) {
        T.FamilyAssetDependencies memory d = abi.decode(descriptor, (T.FamilyAssetDependencies));
        return allowed && d.venueData.length != 0;
    }
}

contract GovernancePublicationTest is GovernanceFixture {
    GovernanceAdmissionRegistry internal admissions;
    bytes32 private constant ROOT = keccak256("protected production templates supplied at bootstrap");

    function _configureCatalogueExtensions() internal override {
        admissions = catalogue.admissionRegistry();
        bytes32[] memory templates = new bytes32[](1);
        templates[0] = ROOT;
        bytes32[] memory venues=new bytes32[](1);venues[0]=bytes32("received V3 venue");
        admissions.configure(templates, new bytes32[](0), address(this),venues,
            keccak256("received USD feeds"),keccak256("received STABLE pairs"));
        // This suite receives only local publication permissions. Remote proof
        // and real factory lifecycle are tested independently, not mocked here.
        vm.etch(founder, hex"00");
        // Explicit Treasury boundary for this ballot unit suite; the native
        // fork suite checks these same getters on the actual Treasury source.
        vm.mockCall(address(bounty),abi.encodeWithSignature("configurationSealed()"),abi.encode(true));
        vm.mockCall(address(bounty),abi.encodeWithSignature("company()"),abi.encode(founder));
        vm.mockCall(address(bounty),abi.encodeWithSignature("rescueSafe()"),abi.encode(founder));
        vm.prank(founder);
        admissions.registerChainSafe(block.chainid, founder, address(bounty), keccak256("local canonical network"), address(0));
        admissions.seal();
    }

    function _adopt(T.Action action, bytes memory data) internal returns (bytes32 candidate) {
        candidate = admissions.publish(action, data);
        _advance(7 days);
        uint256 id = _technical(action, abi.encode(candidate));
        _yes(id);
        _finalize(id);
        _advance(48 hours);
        vm.prank(address(0x1234));
        gov.execute(id);
        assertTrue(admissions.consumed(candidate));
    }

    function testNativeChainSafeMustBeFounderEvenWhenTreasuryMatchesAnotherSafe() public {
        GovernanceAdmissionRegistry fresh = new GovernanceAdmissionRegistry(
            address(this), founder, address(catalogue), admissions.treasuryInstallationGuard()
        );
        address otherSafe = address(0xBEEF);
        vm.etch(otherSafe, hex"00");
        vm.mockCall(address(bounty), abi.encodeWithSignature("company()"), abi.encode(otherSafe));
        vm.mockCall(address(bounty), abi.encodeWithSignature("rescueSafe()"), abi.encode(otherSafe));
        vm.prank(founder);
        vm.expectRevert(GovernanceAdmissionRegistry.InvalidPublication.selector);
        fresh.registerChainSafe(block.chainid, otherSafe, address(bounty), bytes32("alternate local Safe"), address(0));
        (address registered,,,,) = fresh.chains(block.chainid);
        assertEq(registered, address(0));
    }

    function testStableModelCannotSupplyItsOwnPairClassifier() public {
        bytes32 feeds=keccak256("received USD feeds");
        bytes32 pairs=keccak256("received STABLE pairs");
        bytes32 domain=keccak256("exact model domain");
        assertEq(admissions.trustedStablePairsRoots(block.chainid),pairs);
        StableModelRootBoundary received=new StableModelRootBoundary(feeds,pairs,domain);
        StableModelRootBoundary forged=new StableModelRootBoundary(feeds,keccak256("candidate STABLE pairs"),domain);
        assertTrue(admissions.treasuryInstallationGuard().validValidatorFeedsAndDomain(
            address(received),feeds,pairs,T.Profile.STABLE,domain));
        assertFalse(admissions.treasuryInstallationGuard().validValidatorFeedsAndDomain(
            address(forged),feeds,pairs,T.Profile.STABLE,domain));
        assertFalse(admissions.treasuryInstallationGuard().validValidatorFeedsAndDomain(
            address(received),feeds,bytes32(0),T.Profile.STABLE,domain));
        // Non-STABLE models retain their independently pinned USD feed policy.
        assertTrue(admissions.treasuryInstallationGuard().validValidatorFeedsAndDomain(
            address(forged),feeds,pairs,T.Profile.EXPOSED,domain));
    }

    function _assets() private view returns (GovernanceAdmissionRegistry.AssetConfiguration memory a) {
        T.AssetDependencies memory d;
        d.schema="LIQUIDHUB_ASSETS_V1";d.chainId=block.chainid;d.profile=T.Profile.EXPOSED;
        d.dexFactory=address(0x10);d.positionManager=address(0x11);d.swapRouter=address(0x12);
        d.treasury=address(bounty);d.token0=address(0x20);d.token1=address(0x21);d.dexPool=address(0x22);
        d.feed0=address(0x30);d.feed1=address(0x31);d.maxAge0=3600;d.maxAge1=7200;
        d.fee=3000;d.decimals0=18;d.decimals1=6;
        a=GovernanceAdmissionRegistry.AssetConfiguration(block.chainid,abi.encode(d),bytes32("reviewed dependencies"));
    }

    function testBothElectoratesRequireTheSameRealAssetDescriptorAndNeverAnotherSafeSignature() public {
        ApprovedFactoryMock factory=new ApprovedFactoryMock(address(gov),address(catalogue),founder);
        ValidatorMock validator=new ValidatorMock();
        vm.prank(founder);catalogue.publishFactory(address(factory));
        T.ModelPublication memory m=T.ModelPublication(bytes32("model"),block.chainid,factory.protocolId(),
            address(factory),address(factory).codehash,address(validator),address(validator).codehash,ROOT,
            bytes32("economics"),validator.configurationDomain(),0,0,T.Profile.EXPOSED);
        m.technicalFingerprint=catalogue.publicationFingerprint(m);vm.prank(founder);catalogue.publishModel(m);
        bytes memory raw=abi.encode(bytes32("instance"),m.modelId,uint24(500),bytes32("calibration"),m.economicHash);
        T.InstanceRequest memory r=T.InstanceRequest(bytes32("instance"),m.modelId,catalogue.publishConfiguration(raw),
            m.economicHash,bytes32("installationhash"),bytes32("calibration"),block.chainid,500, bytes32(0));
        bytes memory descriptor=validator.dependencyDescriptor(raw,m.profile);
        // This approved test family reports a deterministic descriptor. Use the actual registry, guard and governor.
        T.AssetDependencies memory d=abi.decode(descriptor,(T.AssetDependencies));
        d.dexFactory=address(factory);d.positionManager=address(0x12);d.swapRouter=address(0x13);
        d.treasury=address(bounty);d.dexPool=address(0x14);d.fee=500;
        descriptor=abi.encode(d);
        vm.mockCall(address(validator),abi.encodeWithSelector(validator.dependencyDescriptor.selector,raw,m.profile),abi.encode(descriptor));
        bytes32 id=admissions.publish(T.Action.AdmitAssetConfiguration,abi.encode(GovernanceAdmissionRegistry.AssetConfiguration(block.chainid,descriptor,keccak256("evidence"))));
        d.feed0=address(0x99);
        bytes32 other=admissions.publish(T.Action.AdmitAssetConfiguration,abi.encode(GovernanceAdmissionRegistry.AssetConfiguration(block.chainid,abi.encode(d),keccak256("evidence"))));
        _advance(7 days);
        assertEq(admissions.candidateChain(T.Action.AdmitAssetConfiguration,abi.encode(id)),block.chainid);
        vm.prank(founderVoter);vm.expectRevert();gov.proposeFactoryPrerequisite(T.Action.AdmitAssetConfiguration,abi.encode(other),bytes32("test"),r);
        vm.prank(founderVoter);
        uint256 initial=gov.proposeFactoryPrerequisite(T.Action.AdmitAssetConfiguration,abi.encode(id),bytes32("founder"),r);
        assertTrue(gov.proposal(initial).founderFactory);
        vm.prank(founderVoter);gov.withdrawProposal(initial);
        _ensureBindingPopulation();
        vm.prank(alice);vm.expectRevert();gov.propose(T.Action.AdmitAssetConfiguration,abi.encode(id),bytes32("missing pool"));
        vm.prank(alice);vm.expectRevert();gov.proposeFactoryPrerequisite(T.Action.AdmitAssetConfiguration,abi.encode(other),bytes32("test"),r);
        vm.prank(alice);
        uint256 collective=gov.proposeFactoryPrerequisite(T.Action.AdmitAssetConfiguration,abi.encode(id),bytes32("collective"),r);
        assertFalse(gov.proposal(collective).founderFactory);
        assertEq(gov.proposal(initial).founderFactoryIntent,gov.proposal(collective).founderFactoryIntent);
    }

    function testAssetAdmissionBindsExactDescriptorAfterActualSensitiveBallot() public {
        GovernanceAdmissionRegistry.AssetConfiguration memory a=_assets();
        bytes32 candidate=_adopt(T.Action.AdmitAssetConfiguration,abi.encode(a));
        bytes32 key=keccak256(a.descriptor);
        assertTrue(admissions.admittedDependencies(key));
        assertEq(admissions.dependencyDescriptor(key),a.descriptor);
        vm.expectRevert();catalogue.validateAction(T.Action.AdmitAssetConfiguration,abi.encode(candidate));
        T.AssetDependencies memory d=abi.decode(a.descriptor,(T.AssetDependencies));
        d.feed0=address(0x99);
        assertFalse(admissions.admittedDependencies(keccak256(abi.encode(d))));
    }

    function testAssetAdmissionRejectsCrossChainTreasuryAndProfileConfusion() public {
        GovernanceAdmissionRegistry.AssetConfiguration memory a=_assets();
        T.AssetDependencies memory d=abi.decode(a.descriptor,(T.AssetDependencies));
        for(uint256 i;i<5;i++){
            T.AssetDependencies memory bad=abi.decode(abi.encode(d),(T.AssetDependencies));
            if(i==0)bad.chainId=8453;
            if(i==1)bad.treasury=alice;
            if(i==2)bad.profile=T.Profile.STABLE; // 0.3% is exposed only.
            if(i==3)bad.profile=T.Profile.DN; // no hedge bindings.
            if(i==4)bad.schema="candidate-controlled schema";
            a.descriptor=abi.encode(bad);
            vm.expectRevert();admissions.assertPublication(T.Action.AdmitAssetConfiguration,abi.encode(a));
        }
    }

    function testFutureDexDependencySchemaRetainsGovernorAndCoreBounds() public {
        bytes32 schema = keccak256("LIQUIDHUB_CURVE_PAIR_ASSETS_V2");
        bytes32 protocol = bytes32("CURVE_PAIR");
        ApprovedFactoryMock f = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
        ValidatorMock v = new ValidatorMock();
        f.setProtocolId(protocol); v.setProtocolId(protocol);
        vm.prank(founder); catalogue.publishFactory(address(f));
        T.ModelPublication memory p = T.ModelPublication(bytes32("curve-model"), block.chainid, protocol,
            address(f), address(f).codehash, address(v), address(v).codehash, ROOT,
            bytes32("fixed-governed-fee"), v.configurationDomain(), 0, 0, T.Profile.STABLE);
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
        vm.prank(founder); catalogue.publishModel(p);
        FamilyAssetVerifierMock verifier = new FamilyAssetVerifierMock(schema, protocol);
        vm.prank(alice); vm.expectRevert(); admissions.publishFamilySchema(schema, protocol, address(verifier));
        vm.prank(founder); admissions.publishFamilySchema(schema, protocol, address(verifier));
        T.FamilyAssetDependencies memory d;
        d.schema = schema; d.modelId = p.modelId; d.protocolId = protocol;
        d.chainId = block.chainid; d.profile = T.Profile.STABLE; d.treasury = address(bounty);
        d.token0 = address(0x20); d.token1 = address(0x21); d.dexPool = address(0x22);
        d.feed0 = address(0x30); d.feed1 = address(0x31); d.maxAge0 = 3600; d.maxAge1 = 7200;
        d.dexFeePips = 1000; d.decimals0 = 18; d.decimals1 = 6;
        d.venueData = abi.encode(bytes32("curve-pair-without-v3-nft"));
        GovernanceAdmissionRegistry.AssetConfiguration memory a = GovernanceAdmissionRegistry.AssetConfiguration(
            block.chainid, abi.encode(d), bytes32("independently-reviewed-market"));
        address governorBefore = address(gov);
        _adopt(T.Action.AdmitAssetConfiguration, abi.encode(a));
        assertEq(address(gov), governorBefore);
        assertTrue(admissions.admittedDependencies(keccak256(a.descriptor)));
        d.treasury = alice;
        a.descriptor = abi.encode(d);
        vm.expectRevert(); admissions.assertPublication(T.Action.AdmitAssetConfiguration, abi.encode(a));
        d.treasury = address(bounty); d.dexFeePips = 1001;
        a.descriptor = abi.encode(d);
        vm.expectRevert(); admissions.assertPublication(T.Action.AdmitAssetConfiguration, abi.encode(a));
        d.dexFeePips = 1000; a.descriptor = abi.encode(d);
        verifier.setAllowed(false);
        vm.expectRevert(); admissions.assertPublication(T.Action.AdmitAssetConfiguration, abi.encode(a));
        vm.prank(founder); vm.expectRevert(); admissions.publishFamilySchema(schema, protocol, address(verifier));
    }

    function testUnreceivedRemoteAdmissionStaysClosedEvenWithAPublishedCandidate() public {
        bytes32 id=admissions.publish(T.Action.AdmitChainReceiver,abi.encode(uint256(8453),alice,bytes32("candidate")));
        _advance(7 days);
        vm.expectRevert();catalogue.validateAction(T.Action.AdmitChainReceiver,abi.encode(id));
    }
    function testAllCodePublicationBallotsAndPublicCandidatesAreClosed() public {
        T.Action[6] memory actions=[T.Action.AdmitFactory,T.Action.RetireFactory,T.Action.AdmitModel,
            T.Action.RetireModel,T.Action.AdmitCoreVersion,T.Action.RetireCoreVersion];
        for(uint256 i;i<actions.length;++i){
            vm.prank(alice);vm.expectRevert();admissions.publish(actions[i],abi.encode(bytes32("candidate")));
            vm.prank(alice);vm.expectRevert();gov.propose(actions[i],abi.encode(bytes32("candidate")),bytes32("new code"));
            vm.expectRevert();catalogue.validateAction(actions[i],abi.encode(bytes32("candidate")));
            vm.prank(address(gov));vm.expectRevert();catalogue.applyGovernanceAction(actions[i],abi.encode(bytes32("candidate")),bytes32(i+1),uint64(block.timestamp));
        }
        assertEq(uint8(T.Action.AuthorizeInstance),11);
    }
    function testFounderCanPublishNewDexButMembersCannot() public {
        ApprovedFactoryMock f=new ApprovedFactoryMock(address(gov),address(catalogue),founder);
        ValidatorMock v=new ValidatorMock();f.setProtocolId(bytes32("COMPANY_DEX"));v.setProtocolId(bytes32("COMPANY_DEX"));
        vm.prank(alice);vm.expectRevert();catalogue.publishFactory(address(f));
        vm.prank(founder);catalogue.publishFactory(address(f));
        T.ModelPublication memory p=T.ModelPublication(bytes32("approved"),block.chainid,bytes32("COMPANY_DEX"),
            address(f),address(f).codehash,address(v),address(v).codehash,ROOT,bytes32("economics"),bytes32("configuration"),0,0,T.Profile.EXPOSED);
        p.technicalFingerprint=catalogue.publicationFingerprint(p);
        vm.prank(alice);vm.expectRevert();catalogue.publishModel(p);
        vm.prank(address(admissions));vm.expectRevert();catalogue.publishModel(p);
        vm.prank(founder);catalogue.publishModel(p);
        (,bool active,)=catalogue.model(p.modelId);assertTrue(active);
        assertFalse(catalogue.governedFactories(address(f)));
    }
    function testConstitutionAndChainSafeRemainProtected() public {
        vm.prank(founder);vm.expectRevert();admissions.configure(new bytes32[](0),new bytes32[](0),address(this),new bytes32[](0),ROOT,ROOT);
        vm.prank(alice);vm.expectRevert();admissions.registerChainSafe(8453,alice,address(bounty),bytes32("base"),address(0));
        vm.prank(founder);vm.expectRevert();admissions.registerChainSafe(block.chainid,alice,address(bounty),bytes32("replacement"),address(0));
    }
}

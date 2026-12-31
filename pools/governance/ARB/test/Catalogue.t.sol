// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard} from "../src/GovernanceTreasuryInstallationGuard.sol";
import {GovernanceFixture} from "./Governance.t.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {PoolExternalAddressReview} from "../src/PoolExternalAddressReview.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {ObjectiveSafetyMock} from "./ObjectiveSafetyMock.sol";
import {GovernanceExecutionLib} from "../src/GovernanceExecutionLib.sol";
import {ExternalDependencyLib as D} from "../src/ExternalDependencyLib.sol";

contract ApprovedFactoryMock {
    bytes32 public protocolId = bytes32("UNISWAP_V3");
    function setProtocolId(bytes32 id) external { protocolId = id; }
    address public governance;
    address public catalogue;
    address public founder;
    mapping(bytes32 => mapping(address => mapping(bytes32 => uint256))) public keeperObservation;
    function observeFixtureKeeper(bytes32 configuration) external {
        keeperObservation[configuration][msg.sender][keccak256("tested RPC capabilities")] = block.timestamp;
    }
    bool public componentValid = true;
    bool public installationValid = true;

    constructor(address g, address c, address f) {
        governance = g;
        catalogue = c;
        founder = f;
    }

    function previewInstallationHash(bytes32,address,bytes32,T.Profile,bytes calldata) external pure returns(bytes32) {
        return bytes32("installationhash");
    }

    function setComponentValid(bool value) external {
        componentValid = value;
    }

    function setInstallationValid(bool value) external {
        installationValid = value;
    }

    function verifyFirstComponent(bytes32, bytes32, address) external view returns (bool) {
        return componentValid;
    }

    function verifyInstallation(bytes32, address, bytes32) external view returns (bool) {
        return installationValid;
    }

    function reserve(bytes32 id, bytes32 suite, address component) external {
        PoolCatalogue(catalogue).reserve(id, suite, component);
    }

    function activate(bytes32 id, address vault, bytes32 digest) external {
        PoolCatalogue(catalogue).activate(id, vault, digest);
    }
}

contract ValidatorMock {
    bytes32 public protocolId = bytes32("UNISWAP_V3");
    bytes32 public configurationDomain = bytes32("configuration");
    function setProtocolId(bytes32 id) external { protocolId = id; }
    mapping(bytes32 => bool) public unavailableMarkets;
    function setMarketUnavailable(bytes32 configuration, bool unavailable) external {
        unavailableMarkets[configuration] = unavailable;
    }
    function validateConfiguration(bytes calldata raw,T.Profile) external view {
        require((raw.length == 160 || raw.length == 288) && !unavailableMarkets[keccak256(raw)]);
    }
    function setConfigurationDomain(bytes32 domain) external { configurationDomain = domain; }
    function dossierConfigurationValid(bytes calldata raw,T.Profile) external pure returns(bool) { return (raw.length == 160 || raw.length == 288); }
    function configurationSummary(bytes calldata raw) external pure returns(bytes32,bytes32,uint24,bytes32,bytes32) {
        return abi.decode(raw,(bytes32,bytes32,uint24,bytes32,bytes32));
    }

    mapping(bytes32 => address) public pairOverride;
    function setPairOverride(bytes32 rawHash, address token) external { pairOverride[rawHash] = token; }
    function dependencyDescriptor(bytes calldata raw, T.Profile profile) external view returns (bytes memory) {
        T.AssetDependencies memory d;
        d.schema="LIQUIDHUB_ASSETS_V1";d.chainId=block.chainid;d.profile=profile;
        d.token0=address(11);d.token1=pairOverride[keccak256(raw)];
        if(d.token1==address(0)) d.token1=address(uint160(uint256(keccak256(abi.encode(bytes32(raw))))) | 16);d.feed0=address(uint160(uint256(keccak256(raw))));
        d.feed1=address(14);d.maxAge0=1 days;d.maxAge1=1 days;d.decimals0=18;d.decimals1=6;
        d.aavePool=address(15);d.aTokenCollateral=address(16);d.variableDebtVolatile=address(17);
        return abi.encode(d);
    }
}

/// @dev This tests catalogue/gov permissions against an explicit factory MOCK.
/// Production deployment/constructor provenance is received in the factory suite.
abstract contract CatalogueFixture is GovernanceFixture {
    function setUp() public virtual override {super.setUp();_ensureBindingPopulation();}
    ApprovedFactoryMock internal factory;
    ValidatorMock internal validator;
    bytes32 internal constant MODEL = bytes32("EXPOSED_V1");
    mapping(bytes32 => address) internal proofVault;

    function _proofSubject(bytes32 id) internal view returns(bytes32) {
        return bytes32(uint256(uint160(proofVault[id])));
    }

    function _approveProtection(bytes32 id, bytes32 alternative) internal {
        catalogue.approveProtection(id, alternative, _proofSubject(id), 1, bytes32("fault"));
    }

    function _processProtection(bytes32 id, uint256 maximum, bytes32 alternative) internal {
        catalogue.processProtection(id, maximum, alternative, _proofSubject(id), 1, bytes32("fault"));
    }












    function _otherDex(T.Profile profile) internal returns (bytes32 id) {
        ApprovedFactoryMock originalFactory = factory;
        ValidatorMock originalValidator = validator;
        factory = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
        validator = new ValidatorMock();
        factory.setProtocolId(bytes32("DEX_B"));
        validator.setProtocolId(bytes32("DEX_B"));
        vm.prank(founder); catalogue.publishFactory(address(factory));
        _decision(T.Action.AdmitFactory, abi.encode(address(factory)));
        id = keccak256(abi.encode("other DEX", profile));
        T.ModelPublication memory p = _publication(id, profile);
        p.protocolId = bytes32("DEX_B");
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
        vm.prank(founder); catalogue.publishModel(p);
        _decision(T.Action.AdmitModel, abi.encode(id));
        factory = originalFactory; validator = originalValidator;
    }











    function _decision(T.Action action, bytes memory payload) internal {
        if (action == T.Action.AdmitFactory || action == T.Action.AdmitModel || action == T.Action.AdmitChainReceiver) return;
        if (action == T.Action.RetireModel) {
            vm.prank(founder); catalogue.retireModel(abi.decode(payload, (bytes32)), bytes32(0));
            return;
        }
        if (action == T.Action.RetireFactory) {
            vm.prank(founder); catalogue.retireFactory(abi.decode(payload, (address)));
            return;
        }
        uint256 id = _technical(action, payload);
        _yes(id);
        _finalize(id);
        _advance(48 hours);
        gov.execute(id);
    }

    function _publication(bytes32 modelId, T.Profile profile) internal view returns (T.ModelPublication memory p) {
        p = T.ModelPublication(
            modelId,
            block.chainid,
            bytes32("UNISWAP_V3"),
            address(factory),
            address(factory).codehash,
            address(validator),
            address(validator).codehash,
            bytes32("templates"),
            bytes32("economics"),
            bytes32("configuration"),
            bytes32(0),
            bytes32("audit"),
            profile
        );
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
    }

    function _prepareModel(bytes32 modelId, T.Profile profile) internal {
        if (address(factory) == address(0)) {
            factory = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
            validator = new ValidatorMock();
            vm.prank(founder);
            catalogue.publishFactory(address(factory));
            _decision(T.Action.AdmitFactory, abi.encode(address(factory)));
        }
        T.ModelPublication memory p = _publication(modelId, profile);
        vm.prank(founder);
        catalogue.publishModel(p);
        _decision(T.Action.AdmitModel, abi.encode(modelId));
        proofVault[modelId]=address(new ValidatorMock());
        registry.setProtectionModel(proofVault[modelId],modelId);
    }

    function _prepareDistinctModel(bytes32 modelId, T.Profile profile) internal {
        T.ModelPublication memory p = _publication(modelId, profile);
        p.templateRoot = keccak256(abi.encode("distinct received code family", modelId));
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
        vm.prank(founder); catalogue.publishModel(p);
        _decision(T.Action.AdmitModel, abi.encode(modelId));
        _activateModel(modelId);
        proofVault[modelId]=address(new ValidatorMock());
        registry.setProtectionModel(proofVault[modelId],modelId);
    }

    function _unitConfiguration(bytes32 id,bytes32 model,uint24 fee) internal pure returns(bytes memory) {
        return abi.encode(id,model,fee,bytes32("calibration"),bytes32("economics"),
            id == bytes32("waiting-pool") ? _fixtureWallet(2) : address(0xA11CE), address(0xA11CE), uint256(1 ether), keccak256("LIQUIDHUB_POOL_AUTHOR_V1"));
    }

    function _request(bytes32 id, bytes32 modelId, uint24 fee) internal view returns (T.InstanceRequest memory) {
        return T.InstanceRequest(
            id,
            modelId,
            keccak256(_unitConfiguration(id,modelId,fee)),
            bytes32("economics"),
            bytes32("installationhash"),
            bytes32("calibration"),
            block.chainid,
            fee, keccak256("tested RPC capabilities")
        );
    }

    function _authorize(bytes32 id, bytes32 modelId, uint24 fee) internal {
        catalogue.publishConfiguration(_unitConfiguration(id,modelId,fee));
        _approveExternalAddresses(founder, id, modelId, _request(id, modelId, fee).configurationHash);
        _decision(T.Action.AuthorizeInstance, abi.encode(_request(id, modelId, fee)));
    }









    function _activateModel(bytes32 modelId) internal {
        (bytes32 instance, address vault) = _activateWithoutFinalize(modelId);
        vm.prank(address(gov)); catalogue.recordFinalizedInstallation(instance, vault);
        assertEq(catalogue.activatedModelCount(modelId), 1);
        vm.prank(address(gov)); vm.expectRevert(); catalogue.recordFinalizedInstallation(instance, vault);
    }

    function _activateWithoutFinalize(bytes32 modelId) internal returns (bytes32 instance, address vault) {
        instance = keccak256(abi.encode("proven-route", modelId));
        _authorize(instance, modelId, 500);
        (T.ModelPublication memory p,,) = catalogue.model(modelId);
        ApprovedFactoryMock targetFactory = ApprovedFactoryMock(p.factory);
        vault = address(new ValidatorMock());
        targetFactory.reserve(instance, bytes32("suite"), vault);
        targetFactory.activate(instance, vault, bytes32("installationhash"));
        assertEq(catalogue.activatedModelCount(modelId), 0);
    }





    function _rejectRequest(T.InstanceRequest memory request) internal {
        bytes memory payload = abi.encode(request);
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.AuthorizeInstance, payload, bytes32("invalid instance"));
        vm.prank(address(gov));
        vm.expectRevert();
        catalogue.applyGovernanceAction(
            T.Action.AuthorizeInstance, payload, bytes32("forbidden"), uint64(block.timestamp)
        );
    }





















    function _primeProtection(bytes32 modelId) internal {
        if(catalogue.protectionInfo(modelId).openedAt==0||block.timestamp>=uint256(catalogue.protectionInfo(modelId).openedAt)+1 days){vm.prank(alice);_approveProtection(modelId, bytes32(0));}
        if(catalogue.protectionInfo(modelId).approvals==1){vm.prank(bob);_approveProtection(modelId, bytes32(0));}
        for(uint256 i;catalogue.protectionInfo(modelId).approvals<50;++i){vm.prank(_fixtureWallet(i));_approveProtection(modelId, bytes32(0));}
        for(uint256 i;i<4&&!gov.electorateSnapshots().snapshot(catalogue.protectionInfo(modelId).snapshotId).complete;++i)_processProtection(modelId,32, bytes32(0));
    }
    function _protect(bytes32 modelId) internal {
        _primeProtection(modelId);vm.prank(_fixtureWallet(60));_approveProtection(modelId, bytes32(0));
    }























    function _assertStartedInstallationSurvivesModelVote(T.Profile profile) internal {
        _prepareModel(MODEL, profile);
        _prepareModel(bytes32("REPLACEMENT"), profile);
        _activateModel(bytes32("REPLACEMENT"));
        _authorize(bytes32("pinned"), MODEL, 500);
        factory.reserve(bytes32("pinned"), bytes32("suite"), address(source));
        uint64 began = catalogue.authorization(bytes32("pinned")).startedAt;
        vm.prank(founder); catalogue.retireModel(MODEL, bytes32(0));
        assertEq(uint8(catalogue.authorization(bytes32("pinned")).state), uint8(T.InstanceState.Installing));
        catalogue.assertCanContinue(bytes32("pinned"));
        assertEq(catalogue.authorization(bytes32("pinned")).startedAt, began);
        factory.activate(bytes32("pinned"), address(source), bytes32("installationhash"));
        assertEq(uint8(catalogue.authorization(bytes32("pinned")).state), uint8(T.InstanceState.Activated));
        vm.expectRevert(); catalogue.assertCanStart(bytes32("pinned"));
    }












}

contract CatalogueTest is CatalogueFixture {
    function _collectProtectionMajority(bytes32 alternative) private {
        for (uint256 i; i < 51; ++i) {
            vm.prank(_fixtureWallet(i));
            _approveProtection(MODEL, alternative);
        }
        uint256 snapshot = catalogue.protectionInfo(MODEL).snapshotId;
        while (!gov.electorateSnapshots().snapshot(snapshot).complete)
            gov.electorateSnapshots().process(snapshot, 32);
    }

    function _witnessFeedKey(bytes32 model) private view returns (bytes32) {
        bytes32 instance = catalogue.protectionWitness(model);
        bytes32 configuration = catalogue.authorization(instance).request.configurationHash;
        (D.Dependency[] memory list,) = addressReview.dependencies(model, configuration);
        for (uint256 i; i < list.length; ++i) {
            if (list[i].kind == 1 && list[i].related == address(uint160(uint256(configuration)))) return list[i].key;
        }
        revert("missing configuration-specific oracle");
    }

    function testProtectionReplacementNamedRechecksCurrentDependencies() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 alternative = bytes32("REPLACEMENT");
        _prepareDistinctModel(alternative, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("OTHER"), T.Profile.EXPOSED);
        _collectProtectionMajority(alternative);

        bytes32 key = _witnessFeedKey(alternative);
        vm.prank(alice);
        vm.expectRevert(PoolExternalAddressReview.Unauthorized.selector);
        addressReview.setDependencySuspended(key, true, bytes32("incident"));
        vm.prank(founder);
        addressReview.setDependencySuspended(key, true, bytes32("incident"));
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _processProtection(MODEL, 32, alternative);
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _processProtection(MODEL, 32, bytes32("OTHER"));
        assertFalse(catalogue.protectedNow(MODEL));
        assertEq(catalogue.protectionInfo(MODEL).approvals, 51);

        vm.prank(founder);
        addressReview.setDependencySuspended(key, false, bytes32("restored"));
        _processProtection(MODEL, 32, alternative);
        assertTrue(catalogue.protectedNow(MODEL));
    }

    function testProtectionReplacementAutomaticSkipsUnavailableConfiguration() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("FIRST"), T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("SECOND"), T.Profile.EXPOSED);
        _collectProtectionMajority(bytes32(0));
        bytes32 first = _witnessFeedKey(bytes32("FIRST"));
        bytes32 second = _witnessFeedKey(bytes32("SECOND"));
        vm.startPrank(founder);
        addressReview.setDependencySuspended(first, true, bytes32("incident"));
        addressReview.setDependencySuspended(second, true, bytes32("incident"));
        vm.stopPrank();
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _processProtection(MODEL, 32, bytes32(0));
        vm.prank(founder);
        addressReview.setDependencySuspended(second, false, bytes32("restored"));
        _processProtection(MODEL, 32, bytes32(0));
        assertTrue(catalogue.protectedNow(MODEL));
        assertTrue(addressReview.suspendedDependencies(first));
    }

    function testProtectionReplacementRechecksLocalMarket() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 alternative = bytes32("REPLACEMENT");
        _prepareDistinctModel(alternative, T.Profile.EXPOSED);
        _collectProtectionMajority(alternative);
        bytes32 instance = catalogue.protectionWitness(alternative);
        bytes32 configuration = catalogue.authorization(instance).request.configurationHash;
        validator.setMarketUnavailable(configuration, true);
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _processProtection(MODEL, 32, alternative);
        validator.setMarketUnavailable(configuration, false);
        _processProtection(MODEL, 32, alternative);
        assertTrue(catalogue.protectedNow(MODEL));
    }

    function testRemoteProtectionWitnessRequiresFreshExactValidatorObservation() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 alternative = bytes32("REMOTE_REPLACEMENT");
        _prepareDistinctModel(alternative, T.Profile.EXPOSED);
        bytes32 instance = catalogue.protectionWitness(alternative);
        T.InstanceRequest memory request = catalogue.authorization(instance).request;
        bytes memory raw = catalogue.configuration(request.configurationHash);
        bytes memory descriptor = validator.dependencyDescriptor(raw, T.Profile.EXPOSED);
        // Move the reader to the other chain; preserve the source validator's exact descriptor.
        vm.mockCall(address(validator), abi.encodeWithSelector(ValidatorMock.dependencyDescriptor.selector, raw, T.Profile.EXPOSED),
            abi.encode(descriptor));
        vm.chainId(request.chainId == 8453 ? 42161 : 8453);
        assertNotEq(block.chainid, request.chainId);
        address receiver = address(validator);
        bytes memory query = abi.encodeWithSignature("protectionMarketObservedAt(bytes32,uint8)", request.configurationHash, T.Profile.EXPOSED);
        address directory = address(new ValidatorMock());
        vm.mockCall(address(catalogue.admissionRegistry()), abi.encodeWithSignature("networkAdmissions()"), abi.encode(directory));
        bytes memory membership = abi.encodeWithSignature("mirrors(address)", receiver);
        vm.mockCall(directory, membership, abi.encode(false));
        vm.mockCall(receiver, query, abi.encode(uint64(block.timestamp)));
        vm.expectRevert(PoolExternalAddressReview.InvalidReview.selector);
        addressReview.assertProtectionWitness(alternative, instance);
        vm.mockCall(directory, membership, abi.encode(true));
        vm.mockCall(receiver, query, abi.encode(uint64(0)));
        vm.expectRevert(PoolExternalAddressReview.InvalidReview.selector);
        addressReview.assertProtectionWitness(alternative, instance);
        uint64 observed = uint64(block.timestamp);
        vm.mockCall(receiver, query, abi.encode(observed));
        vm.warp(uint256(observed) + 24 hours - 1);
        addressReview.assertProtectionWitness(alternative, instance);
        vm.warp(uint256(observed) + 24 hours);
        vm.expectRevert(PoolExternalAddressReview.InvalidReview.selector);
        addressReview.assertProtectionWitness(alternative, instance);
    }

    function testProtectionReplacementCanSelectAnotherFinalizedConfiguration() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 alternative = bytes32("REPLACEMENT");
        _prepareDistinctModel(alternative, T.Profile.EXPOSED);
        bytes32 second = bytes32("SECOND_INSTANCE");
        _authorize(second, alternative, 500);
        address vault = address(new ValidatorMock());
        factory.reserve(second, bytes32("suite"), vault);
        factory.activate(second, vault, bytes32("installationhash"));
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        catalogue.refreshProtectionWitness(second);
        vm.prank(address(gov));
        catalogue.recordFinalizedInstallation(second, vault);
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        catalogue.refreshProtectionWitness(second);

        _collectProtectionMajority(alternative);
        bytes32 key = _witnessFeedKey(alternative);
        vm.prank(founder);
        addressReview.setDependencySuspended(key, true, bytes32("incident"));
        vm.prank(address(0x1234));
        catalogue.refreshProtectionWitness(second);
        assertEq(catalogue.protectionWitness(alternative), second);
        _processProtection(MODEL, 32, alternative);
        assertTrue(catalogue.protectedNow(MODEL));
        assertTrue(addressReview.suspendedDependencies(key));
    }

    function testProtectionSupportsOneExactIncidentPerSeat() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        _primeProtection(MODEL);
        address otherPool = address(new ValidatorMock());
        registry.setProtectionModel(otherPool, MODEL);
        bytes32 otherSubject = bytes32(uint256(uint160(otherPool)));
        vm.prank(_fixtureWallet(60));
        catalogue.approveProtection(MODEL, bytes32(0), otherSubject, 1, bytes32("fault"));
        assertFalse(catalogue.protectedNow(MODEL));
        assertEq(catalogue.protectionInfo(MODEL).approvals, 50);
        vm.prank(_fixtureWallet(61));
        _approveProtection(MODEL, bytes32(0));
        assertTrue(catalogue.protectedNow(MODEL));
    }

    function testProcessingMustMatchSupportedReasonEvidenceAndNamedAlternative() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 alternative = bytes32("REPLACEMENT");
        _prepareDistinctModel(alternative, T.Profile.EXPOSED);
        for (uint256 i; i < 51; ++i) {
            vm.prank(_fixtureWallet(i));
            _approveProtection(MODEL, alternative);
        }
        uint256 snapshot = catalogue.protectionInfo(MODEL).snapshotId;
        while (!gov.electorateSnapshots().snapshot(snapshot).complete) gov.electorateSnapshots().process(snapshot,32);
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        catalogue.processProtection(MODEL,32,alternative,_proofSubject(MODEL),2,bytes32("fault"));
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        catalogue.processProtection(MODEL,32,alternative,_proofSubject(MODEL),1,bytes32("other evidence"));
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _processProtection(MODEL,32,bytes32(0));
        _processProtection(MODEL,32,alternative);
        assertTrue(catalogue.protectedNow(MODEL));
    }

    function testProtectionRequiresCurrentIncidentForExactModel() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        _primeProtection(MODEL);
        (T.ModelPublication memory published,,) = catalogue.model(MODEL);
        catalogue.reportRisk(published.technicalFingerprint, bytes32("claimed fault"));
        ObjectiveSafetyMock verifier = ObjectiveSafetyMock(address(gov.safetyVerifier()));
        verifier.setAllowed(false);
        vm.prank(_fixtureWallet(60)); vm.expectRevert(ObjectiveSafetyMock.InvalidEvidence.selector);
        _approveProtection(MODEL, bytes32(0));
        assertFalse(catalogue.protectedNow(MODEL));
        verifier.setAllowed(true);
        registry.setProtectionModel(proofVault[MODEL], bytes32("REPLACEMENT"));
        vm.prank(_fixtureWallet(60)); vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _approveProtection(MODEL, bytes32(0));
        registry.setProtectionModel(proofVault[MODEL], MODEL);
        vm.prank(_fixtureWallet(60)); _approveProtection(MODEL, bytes32(0));
        assertTrue(catalogue.protectedNow(MODEL));
    }

    function testRetirementAlternativeMustKeepConfigurationDomain() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        ValidatorMock other = new ValidatorMock();
        other.setConfigurationDomain(bytes32("another dependency domain"));
        validator = other;
        T.ModelPublication memory p = _publication(bytes32("OTHER_DOMAIN"), T.Profile.EXPOSED);
        p.configurationDomain = other.configurationDomain();
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
        vm.prank(founder); catalogue.publishModel(p);
        _activateModel(p.modelId);
        vm.prank(founder); vm.expectRevert(); catalogue.retireModel(MODEL, p.modelId);
        (, bool admitted,) = catalogue.model(MODEL);
        assertTrue(admitted);
    }

    function testExpiredInstanceCanBeMaterializedButValidOneCannotBeCancelled() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("expired"), MODEL, 500);
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        catalogue.validateAction(T.Action.CancelInstance, abi.encode(bytes32("expired")));
        _advance(30 days);
        catalogue.validateAction(T.Action.CancelInstance, abi.encode(bytes32("expired")));
        assertTrue(catalogue.materializeExpiry(bytes32("expired")));
        assertEq(uint8(catalogue.authorization(bytes32("expired")).state), uint8(T.InstanceState.Expired));
    }

    function testAdministrativeCancellationPreservesMemberWithFourMisses() public {
        bytes32 instance = bytes32("expired attendance");
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(instance, MODEL, 500);
        _confirmFixtureActivity();
        _advance(30 days);
        assertTrue(gov.settleAttendance(gov.proposalCount(), 32));

        uint256 seat = gov.memberSeat(alice);
        for (uint256 i; i < 4; ++i) {
            if (i != 0) _advance(23 days);
            _confirmFixtureActivity();
            uint256 id = _retirementBallot(6000 + i);
            vm.prank(bob); gov.castVote(id, 1);
            vm.prank(founderVoter); gov.castVote(id, 1);
            _finalize(id);
            _advance(48 hours);
            gov.execute(id);
            for (uint256 page; page < 4 && gov.closedTechnicalCount() < gov.proposal(id).order; ++page) {
                assertTrue(gov.settleAttendance(id, 32));
            }
            assertEq(gov.closedTechnicalCount(), gov.proposal(id).order);
        }
        assertEq(gov.missedVotesForSeat(seat), 4);

        _confirmFixtureActivity();
        uint256 cancellation = _technical(T.Action.CancelInstance, abi.encode(instance));
        vm.prank(bob); gov.castVote(cancellation, 1);
        vm.prank(founderVoter); gov.castVote(cancellation, 1);
        _finalize(cancellation);
        _advance(48 hours);
        gov.execute(cancellation);
        for (uint256 page; page < 4 && gov.closedTechnicalCount() < gov.proposal(cancellation).order; ++page) {
            assertTrue(gov.settleAttendance(cancellation, 32));
        }
        assertEq(gov.closedTechnicalCount(), gov.proposal(cancellation).order);
        assertEq(uint8(catalogue.authorization(instance).state), uint8(T.InstanceState.Cancelled));
        assertEq(gov.missedVotesForSeat(seat), 4);
        assertTrue(gov.isEligibleMember(alice));
    }

    function testLastModelAndFactoryCannotBeRemovedEvenWithMajority() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.RetireModel, abi.encode(MODEL, bytes32(0)), bytes32("remove last"));
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.RetireFactory, abi.encode(address(factory)), bytes32("remove factory"));
        assertEq(catalogue.supportedProfiles(block.chainid), 1);
    }

    function testAdmittedButUnprovenReplacementCannotRetireLastRoute() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _activateModel(MODEL);
        _prepareModel(bytes32("UNPROVEN"), T.Profile.EXPOSED);
        vm.prank(alice); vm.expectRevert(); catalogue.retireModel(MODEL, bytes32(0));
        (bytes32 instance, address vault) = _activateWithoutFinalize(bytes32("UNPROVEN"));
        vm.prank(founder); vm.expectRevert(); catalogue.retireModel(MODEL, bytes32(0));
        vm.prank(address(gov)); catalogue.recordFinalizedInstallation(instance, vault);
        vm.prank(founder); catalogue.retireModel(MODEL, bytes32(0));
        (, bool admitted,) = catalogue.model(MODEL);
        assertFalse(admitted);
    }

    function testUnactivatedModelCannotBeReplacedByDifferentUnprovenEconomics() public {
        for (uint8 profile; profile < 3; ++profile) {
            T.Profile kind = T.Profile(profile);
            bytes32 original = keccak256(abi.encode("original", kind));
            bytes32 replacement = keccak256(abi.encode("unproven replacement", kind));
            _prepareModel(original, kind);
            T.ModelPublication memory p = _publication(replacement, kind);
            p.economicHash = keccak256(abi.encode("unreachable economics", kind));
            p.technicalFingerprint = catalogue.publicationFingerprint(p);
            vm.prank(founder);
            catalogue.publishModel(p);

            vm.prank(founder);
            vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
            catalogue.retireModel(original, replacement);
            vm.prank(founder);
            vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
            catalogue.retireModel(original, bytes32(0));
            (, bool admitted,) = catalogue.model(original);
            assertTrue(admitted);
        }
    }

    function testEquivalentUnactivatedReplacementPreservesRetirement() public {
        for (uint8 profile; profile < 3; ++profile) {
            T.Profile kind = T.Profile(profile);
            bytes32 original = keccak256(abi.encode("equivalent original", kind));
            bytes32 replacement = keccak256(abi.encode("equivalent replacement", kind));
            _prepareModel(original, kind);
            _prepareModel(replacement, kind);
            vm.prank(founder);
            catalogue.retireModel(original, replacement);
            (, bool admitted,) = catalogue.model(replacement);
            assertTrue(admitted);
        }
    }

    function testSameEconomicsWithDifferentTemplateCannotReplaceUninstalledModel() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        T.ModelPublication memory p = _publication(bytes32("NEW_TEMPLATE"), T.Profile.EXPOSED);
        p.templateRoot = keccak256("different template");
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
        vm.prank(founder);
        catalogue.publishModel(p);
        vm.prank(founder);
        vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        catalogue.retireModel(MODEL, p.modelId);
    }

    function testFinalizedDNReplacementMayUseDifferentEconomics() public {
        bytes32 replacement = bytes32("FINALIZED_DN");
        _prepareModel(replacement, T.Profile.DN);
        _activateModel(replacement);
        bytes32 original = bytes32("UNPROVEN_DN");
        T.ModelPublication memory p = _publication(original, T.Profile.DN);
        p.economicHash = keccak256("different DN economics");
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
        vm.prank(founder);
        catalogue.publishModel(p);
        vm.prank(founder);
        catalogue.retireModel(original, replacement);
        (, bool admitted,) = catalogue.model(original);
        assertFalse(admitted);
    }

    function testFactoryRetirementRequiresEconomicContinuityBeforeInstallation() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        address originalFactory = address(factory);
        factory = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
        validator = new ValidatorMock();
        vm.prank(founder);
        catalogue.publishFactory(address(factory));
        T.ModelPublication memory bad = _publication(bytes32("DIFFERENT_ECONOMICS"), T.Profile.EXPOSED);
        bad.economicHash = keccak256("unreachable economics");
        bad.technicalFingerprint = catalogue.publicationFingerprint(bad);
        vm.prank(founder);
        catalogue.publishModel(bad);
        vm.prank(founder);
        vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        catalogue.retireFactory(originalFactory);

        T.ModelPublication memory good = _publication(bytes32("EQUIVALENT_ECONOMICS"), T.Profile.EXPOSED);
        vm.prank(founder);
        catalogue.publishModel(good);
        vm.prank(founder);
        vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        catalogue.retireFactory(originalFactory);
        _activateModel(good.modelId);
        vm.prank(founder);
        catalogue.retireFactory(originalFactory);
        (,,, bool admitted,) = catalogue.factories(originalFactory);
        assertFalse(admitted);
    }

    function testWrongConfigurationDomainCannotOccupyACatalogueSlot() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        validator.setConfigurationDomain(bytes32("different domain"));
        T.ModelPublication memory p = _publication(bytes32("UNSTARTABLE"), T.Profile.EXPOSED);
        vm.prank(founder);
        vm.expectRevert();
        catalogue.publishModel(p);
    }

    function testModelAdmissionBeyondOldCatalogueLimitAndBoundedRetirement() public {
        bytes32[] memory ids = new bytes32[](33);
        for (uint256 i; i < ids.length; ++i) {
            ids[i] = keccak256(abi.encode("catalogue model", i));
            _prepareModel(ids[i], T.Profile.EXPOSED);
        }
        T.ModelPublication memory next = _publication(bytes32("RECOVERY_MODEL"), T.Profile.EXPOSED);
        vm.prank(founder);
        catalogue.publishModel(next);
        vm.prank(founder);
        vm.expectRevert();
        catalogue.retireModel(ids[0], bytes32(0));
        vm.prank(founder);
        catalogue.retireModel(ids[0], ids[1]);
        (, bool admitted,) = catalogue.model(next.modelId);
        assertTrue(admitted);
        (, admitted,) = catalogue.model(ids[0]);
        assertFalse(admitted);
    }

    function testExplicitRetirementAlternativeMustBeLiveInTheSameFamily() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _activateModel(MODEL);
        bytes32 alternative = bytes32("ALTERNATIVE");
        _prepareModel(alternative, T.Profile.EXPOSED);
        bytes32 wrongProfile = bytes32("DN_ALTERNATIVE");
        _prepareModel(wrongProfile, T.Profile.DN);

        vm.prank(founder);
        vm.expectRevert();
        catalogue.retireModel(MODEL, wrongProfile);
        vm.prank(founder);
        vm.expectRevert();
        catalogue.retireModel(MODEL, alternative);

        _activateModel(alternative);
        vm.prank(founder);
        catalogue.setModelQuarantine(alternative, true, 1, bytes32("review"));
        vm.prank(founder);
        vm.expectRevert();
        catalogue.retireModel(MODEL, alternative);
        vm.prank(founder);
        catalogue.setModelQuarantine(alternative, false, 1, bytes32("cleared"));
        vm.prank(founder);
        catalogue.retireModel(MODEL, alternative);
    }

    function testLargeCatalogueProtectionNeedsAUsableExplicitAlternative() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 alternative = bytes32("DISTINCT_ROUTE");
        _prepareDistinctModel(alternative, T.Profile.EXPOSED);
        for (uint256 i; i < 31; ++i) {
            _prepareModel(keccak256(abi.encode("other model", i)), T.Profile.EXPOSED);
        }
        _primeProtection(MODEL);
        vm.prank(_fixtureWallet(60));
        _approveProtection(MODEL, bytes32(0));
        assertFalse(catalogue.protectedNow(MODEL));
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _processProtection(MODEL, 32, keccak256(abi.encode("other model", uint256(0))));
        _processProtection(MODEL, 32, alternative);
        assertTrue(catalogue.protectedNow(MODEL));
    }

    function testConcurrentRetirementsCannotRemoveBothRemainingModels() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _activateModel(MODEL);
        _prepareModel(bytes32("ALTERNATE"), T.Profile.EXPOSED);
        _activateModel(bytes32("ALTERNATE"));
        vm.prank(founder); catalogue.retireModel(MODEL, bytes32(0));
        vm.prank(founder); vm.expectRevert(); catalogue.retireModel(bytes32("ALTERNATE"), bytes32(0));
        (, bool admitted,) = catalogue.model(bytes32("ALTERNATE"));
        assertTrue(admitted);
    }

    function testBadOrQuarantinedAlternativeDoesNotSatisfyContinuity() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareModel(bytes32("ALTERNATE"), T.Profile.EXPOSED);
        _activateModel(bytes32("ALTERNATE"));
        vm.prank(alice);
        vm.expectRevert();
        catalogue.setModelQuarantine(bytes32("ALTERNATE"), true, 1, bytes32("incident"));
        vm.prank(founder);
        catalogue.setModelQuarantine(bytes32("ALTERNATE"), true, 1, bytes32("incident"));
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.RetireModel, abi.encode(MODEL, bytes32(0)), bytes32("no valid alternate"));
        vm.prank(founder);
        catalogue.setModelQuarantine(bytes32("ALTERNATE"), false, 1, bytes32("reviewed safe"));
        vm.etch(address(validator), hex"00");
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.RetireModel, abi.encode(MODEL, bytes32(0)), bytes32("invalid code"));
    }

    function testProtectedAlternativeCannotJustifyLastUsableModelRetirement() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _activateModel(MODEL);
        _prepareDistinctModel(bytes32("ALTERNATE"), T.Profile.EXPOSED);
        _protect(bytes32("ALTERNATE"));
        vm.prank(founder); vm.expectRevert(); catalogue.retireModel(MODEL, bytes32(0));
        (, bool admitted,) = catalogue.model(MODEL);
        assertTrue(admitted);
    }

    function testOtherDexCannotReplaceLastModelOrFactory() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _otherDex(T.Profile.EXPOSED);
        vm.prank(alice); vm.expectRevert();
        gov.propose(T.Action.RetireModel, abi.encode(MODEL, bytes32(0)), bytes32("different DEX"));
        vm.prank(alice); vm.expectRevert();
        gov.propose(T.Action.RetireFactory, abi.encode(address(factory)), bytes32("different DEX"));
    }

    function testSameDexReplacementCannotRemoveOtherProfile() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareModel(bytes32("DN"), T.Profile.DN);
        _prepareModel(bytes32("ALTERNATE"), T.Profile.EXPOSED);
        _activateModel(bytes32("ALTERNATE"));
        _otherDex(T.Profile.DN);
        _decision(T.Action.RetireModel, abi.encode(MODEL, bytes32(0)));
        vm.prank(alice); vm.expectRevert();
        gov.propose(T.Action.RetireModel, abi.encode(bytes32("DN"), bytes32(0)), bytes32("preserve DN on original DEX"));
    }

    function testOtherDexCannotRescueConcurrentLastModelRetirement() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _activateModel(MODEL);
        _prepareModel(bytes32("ALTERNATE"), T.Profile.EXPOSED);
        _activateModel(bytes32("ALTERNATE"));
        _otherDex(T.Profile.EXPOSED);
        vm.prank(founder); catalogue.retireModel(MODEL, bytes32(0));
        vm.prank(founder); vm.expectRevert(); catalogue.retireModel(bytes32("ALTERNATE"), bytes32(0));
    }

    function testSameDexFactoryReplacementMustCoverEveryProfile() public {
        _prepareModel(MODEL,T.Profile.EXPOSED);
        _prepareModel(bytes32("ORIGINAL_DN"),T.Profile.DN);
        address original = address(factory);
        factory = new ApprovedFactoryMock(address(gov),address(catalogue),founder);
        validator = new ValidatorMock();
        vm.prank(founder); catalogue.publishFactory(address(factory));
        _decision(T.Action.AdmitFactory,abi.encode(address(factory)));
        T.ModelPublication memory p = _publication(bytes32("REPLACEMENT_EXPOSED"),T.Profile.EXPOSED);
        vm.prank(founder); catalogue.publishModel(p);
        _decision(T.Action.AdmitModel,abi.encode(p.modelId));
        _activateModel(p.modelId);
        vm.prank(alice); vm.expectRevert();
        gov.propose(T.Action.RetireFactory,abi.encode(original),bytes32("DN still missing"));
        p = _publication(bytes32("REPLACEMENT_DN"),T.Profile.DN);
        vm.prank(founder); catalogue.publishModel(p);
        _decision(T.Action.AdmitModel,abi.encode(p.modelId));
        _activateModel(p.modelId);
        _decision(T.Action.RetireFactory,abi.encode(original));
        (,,,bool admitted,bool retired) = catalogue.factories(original);
        assertFalse(admitted); assertTrue(retired);
    }

    function testDexIdentityIsBoundToBothReceivedRuntimesAndFingerprint() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        T.ModelPublication memory p = _publication(bytes32("alias DEX"), T.Profile.EXPOSED);
        bytes32 originalFingerprint = p.technicalFingerprint;
        p.protocolId = bytes32("DEX_B");
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
        assertTrue(originalFingerprint != p.technicalFingerprint);
        vm.prank(founder); vm.expectRevert(); catalogue.publishModel(p);
        factory.setProtocolId(bytes32("DEX_B"));
        vm.prank(founder); vm.expectRevert(); catalogue.publishModel(p);
        validator.setProtocolId(bytes32("DEX_B"));
        vm.prank(founder); catalogue.publishModel(p);
        p = _publication(bytes32("empty DEX"), T.Profile.EXPOSED);
        p.protocolId = 0; p.technicalFingerprint = catalogue.publicationFingerprint(p);
        factory.setProtocolId(0); validator.setProtocolId(0);
        vm.prank(founder); vm.expectRevert(); catalogue.publishModel(p);
    }

    function testActiveBallotReservesPairAcrossInstanceIdsAndReleasesAfterRejection() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 original=bytes32("original author pool");
        bytes32 copy=bytes32("waiting-pool");
        T.InstanceRequest memory a=_request(original,MODEL,500);
        T.InstanceRequest memory b=_request(copy,MODEL,500);
        catalogue.publishConfiguration(_unitConfiguration(original,MODEL,500));
        catalogue.publishConfiguration(_unitConfiguration(copy,MODEL,500));
        validator.setPairOverride(a.configurationHash,address(120));
        validator.setPairOverride(b.configurationHash,address(120));
        _approveExternalAddresses(founder,original,MODEL,a.configurationHash);
        _approveExternalAddresses(founder,copy,MODEL,b.configurationHash);
        vm.prank(alice);uint256 first=gov.propose(T.Action.AuthorizeInstance,abi.encode(a),bytes32("original"));
        vm.prank(_fixtureWallet(2));uint256 second=gov.propose(T.Action.AuthorizeInstance,abi.encode(b),bytes32("other author"));
        _advance(48 hours);
        assertEq(_openReady(),first);
        _openReady();
        assertEq(gov.proposal(second).start,0);
        GovernanceTreasuryInstallationGuard guard = catalogue.admissionRegistry().treasuryInstallationGuard();
        bytes32 identity=addressReview.identityOf(a);
        assertEq(identity,addressReview.identityOf(b));
        assertEq(guard.reservedInstance(gov,identity),original);
        uint256 snapshot = gov.proposalSnapshots(first);
        uint256 authorSeat = gov.memberSeat(alice);
        assertEq(gov.proposal(first).recusedSeat, authorSeat);
        assertFalse(gov.electorateSnapshots().eligibleSeat(snapshot, authorSeat));
        assertEq(gov.electorateSnapshots().capitalSnapshots().weight(snapshot, authorSeat), 0);
        assertGt(gov.electorateSnapshots().capitalSnapshots().weight(snapshot, gov.memberSeat(bob)), 0);
        vm.expectRevert(TechnicalGovernance.NotEligible.selector);
        vm.prank(alice);gov.castVote(first,1);
        vm.prank(bob);gov.castVote(first,2);
        _finalize(first);
        assertEq(uint8(gov.proposal(first).result),uint8(TechnicalGovernance.Result.Rejected));
        assertEq(guard.reservedInstance(gov,identity),bytes32(0));
    }

    function testPoolDiscussionNeeds48HoursButNoSecondSupport() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        catalogue.publishConfiguration(_unitConfiguration(bytes32("discussion"),MODEL,500));
        vm.prank(alice);
        uint256 id = gov.propose(T.Action.AuthorizeInstance, abi.encode(_request(bytes32("discussion"), MODEL, 500)), bytes32("first signed dossier"));
        TechnicalGovernance.Proposal memory p = gov.proposal(id);
        assertEq(p.supportCount, 1);
        assertTrue(p.queued);
        assertEq(p.createdAt, block.timestamp);
        vm.expectRevert();gov.processElectorate(id,32);
        vm.prank(bob);vm.expectRevert();gov.support(id);
        _advance(48 hours - 1);
        assertEq(gov.openNextTechnical(), 0);
        assertEq(gov.proposal(id).start, 0);
        vm.expectRevert();gov.processElectorate(id,64);
        _approveExternalAddresses(founder, bytes32("discussion"), MODEL, _request(bytes32("discussion"), MODEL, 500).configurationHash);
        _advance(1);
        assertEq(_openReady(), id);
        assertEq(gov.proposal(id).start, block.timestamp);
    }

    function testAdvisoryBallotsCannotOccupyEveryPoolOpeningSlot() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        catalogue.publishConfiguration(_unitConfiguration(bytes32("pool-behind-advisory"),MODEL,500));
        bytes32 instance = bytes32("pool-behind-advisory");
        vm.prank(alice);
        uint256 poolId = gov.propose(
            T.Action.AuthorizeInstance,
            abi.encode(_request(instance, MODEL, 500)),
            bytes32("pool dossier")
        );
        _approveExternalAddresses(founder, instance, MODEL, _request(instance, MODEL, 500).configurationHash);

        address[4] memory authors = [bob, founderVoter, _fixtureWallet(0), _fixtureWallet(2)];
        uint256[4] memory advisories;
        for (uint256 i; i < 4; ++i) {
            vm.prank(authors[i]);
            advisories[i] = gov.propose(
                T.Action.Orientation,
                abi.encode(bytes32(i + 1)),
                keccak256(abi.encode("advisory", i))
            );
            vm.prank(_fixtureWallet(1));
            gov.support(advisories[i]);
        }
        assertEq(gov.openNextTechnical(), 0, "pool still needs its 48-hour discussion");
        for (uint256 i; i < 3; ++i) assertEq(_openReady(), advisories[i]);
        assertEq(_openReady(), advisories[3]);
        assertEq(gov.proposal(advisories[3]).start, 0, "ordinary ballots cannot use the reserved slot");
        _advance(48 hours);
        assertEq(_openReady(), poolId);
        assertTrue(gov.proposal(poolId).start != 0, "advisories must leave room for the pool vote");
    }

    function testPoolOpeningKeepsThreeOrdinarySlotsAvailable() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        catalogue.publishConfiguration(_unitConfiguration(bytes32("pool-before-advisory"),MODEL,500));
        bytes32 instance = bytes32("pool-before-advisory");
        vm.prank(alice);
        uint256 poolId = gov.propose(
            T.Action.AuthorizeInstance,
            abi.encode(_request(instance, MODEL, 500)),
            bytes32("pool first dossier")
        );
        _approveExternalAddresses(founder, instance, MODEL, _request(instance, MODEL, 500).configurationHash);
        _advance(48 hours);
        assertEq(_openReady(), poolId);
        assertTrue(gov.proposal(poolId).start != 0);

        address[3] memory authors = [bob, founderVoter, _fixtureWallet(0)];
        for (uint256 i; i < 3; ++i) {
            vm.prank(authors[i]);
            uint256 advisory = gov.propose(
                T.Action.Orientation,
                abi.encode(bytes32(i + 30)),
                keccak256(abi.encode("later advisory", i))
            );
            vm.prank(_fixtureWallet(1));
            gov.support(advisory);
            assertEq(_openReady(), advisory);
            assertTrue(gov.proposal(advisory).start != 0, "pool must use its reserved slot first");
        }
    }

    function testPreparedPoolBallotSurvivesBusySlotsPastDiscussionDeadline() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        catalogue.publishConfiguration(_unitConfiguration(bytes32("first-busy-pool"),MODEL,500));
        bytes32 firstInstance = bytes32("first-busy-pool");
        bytes32 waitingInstance = bytes32("waiting-pool");
        catalogue.publishConfiguration(_unitConfiguration(waitingInstance,MODEL,500));
        vm.prank(alice);
        uint256 first = gov.propose(
            T.Action.AuthorizeInstance,
            abi.encode(_request(firstInstance, MODEL, 500)),
            bytes32("first pool dossier")
        );
        vm.prank(_fixtureWallet(2));
        uint256 waiting = gov.propose(
            T.Action.AuthorizeInstance,
            abi.encode(_request(waitingInstance, MODEL, 500)),
            bytes32("waiting pool dossier")
        );
        bytes32 configurationHash = _request(firstInstance, MODEL, 500).configurationHash;
        _approveExternalAddresses(founder, firstInstance, MODEL, configurationHash);
        _approveExternalAddresses(founder, waitingInstance, MODEL, _request(waitingInstance,MODEL,500).configurationHash);

        address[3] memory authors = [bob, founderVoter, _fixtureWallet(0)];
        uint256[3] memory advisories;
        for (uint256 i; i < 3; ++i) {
            vm.prank(authors[i]);
            advisories[i] = gov.propose(
                T.Action.Orientation,
                abi.encode(bytes32(i + 20)),
                keccak256(abi.encode("busy advisory", i))
            );
            vm.prank(_fixtureWallet(1));
            gov.support(advisories[i]);
        }
        assertEq(gov.openNextTechnical(), 0);
        assertEq(gov.openNextTechnical(), 0);
        for (uint256 i; i < 3; ++i) assertEq(_openReady(), advisories[i]);

        _advance(48 hours);
        assertEq(_openReady(), first);
        assertTrue(gov.proposal(first).start != 0);
        assertEq(_openReady(), waiting);
        assertEq(gov.proposal(waiting).start, 0, "all live slots are occupied");
        assertTrue(gov.proposalSnapshots(waiting) != 0, "validity was checked before the deadline");

        _advance(7 days);
        journal.refresh(alice);
        journal.refresh(bob);
        for (uint256 i; i < 97; ++i) journal.refresh(_fixtureWallet(i));
        _observeFixtureKeeper(MODEL,_request(waitingInstance,MODEL,500).configurationHash);
        gov.processElectorate(waiting, 32);
        assertEq(uint256(gov.proposal(waiting).result), uint256(TechnicalGovernance.Result.Pending));
        for (uint256 i; i < 10 && gov.proposal(waiting).start == 0; ++i) {
            gov.processElectorate(waiting, 32);
        }
        assertTrue(gov.proposal(waiting).start != 0, "a free slot opens the already checked pool vote");
    }

    function testPoolWithoutOpeningChecksStillExpiresAtDiscussionDeadline() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        catalogue.publishConfiguration(_unitConfiguration(bytes32("unreviewed-pool"),MODEL,500));
        vm.prank(alice);
        uint256 id = gov.propose(
            T.Action.AuthorizeInstance,
            abi.encode(_request(bytes32("unreviewed-pool"), MODEL, 500)),
            bytes32("unreviewed dossier")
        );
        _advance(7 days);
        assertEq(gov.openNextTechnical(), 0);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Cancelled));
        assertEq(gov.proposalSnapshots(id), 0);
    }

    function testSafeDependencyApprovalGatesPoolBallotAndIsPermanent() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("reviewed pool");
        bytes32 original = catalogue.publishConfiguration(_unitConfiguration(instance,MODEL,500));
        bytes32 altered = catalogue.publishConfiguration(bytes("CHANGED_EXTERNAL_ROUTE"));
        vm.prank(alice);
        uint256 ballot = gov.propose(T.Action.AuthorizeInstance, abi.encode(_request(instance, MODEL, 500)), bytes32("signed review dossier"));
        vm.expectRevert();
        _approveExternalAddresses(alice, instance, MODEL, original);
        vm.expectRevert();
        _approveExternalAddresses(founder, instance, MODEL, bytes32("unpublished"));
        _approveExternalAddresses(founder, instance, MODEL, altered);
        vm.expectRevert(PoolExternalAddressReview.DependencyApprovalPending.selector);
        gov.assertDecisionValid(ballot);
        vm.expectRevert();
        gov.invalidateProposal(ballot);
        assertEq(uint8(gov.proposal(ballot).result), uint8(TechnicalGovernance.Result.Pending));
        _advance(48 hours);
        assertEq(_openReady(), 0, "approval of another configuration cannot open the ballot");
        _approveExternalAddresses(founder, instance, MODEL, original);
        assertEq(_openReady(), ballot);
        vm.expectRevert();
        _revokeExternalAddresses(founder, instance);
        addressReview.assertApproved(instance, MODEL, original);
        _approveExternalAddresses(founder, instance, MODEL, original);
        _yes(ballot);
        _finalize(ballot);
        _advance(48 hours);
        gov.execute(ballot);
        catalogue.assertCanStart(instance);
        vm.expectRevert();
        _revokeExternalAddresses(founder, instance);
        catalogue.assertCanStart(instance);
    }

    function _collectivePoolAttendance(bytes32 instance) private returns (uint256 id) {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        catalogue.publishConfiguration(_unitConfiguration(instance,MODEL,500));
        id = _technical(T.Action.AuthorizeInstance, abi.encode(_request(instance, MODEL, 500)));
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        _finalize(id);
        _advance(48 hours);
        gov.execute(id);
        assertFalse(gov.proposal(id).founderFactory);
        assertFalse(gov.settleAttendance(id, 32));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(bob)), 0);
    }

    function testPoolAttendanceRequiresFinalInstallationReceipt() public {
        bytes32 instance = keccak256("installed attendance");
        uint256 id = _collectivePoolAttendance(instance);
        address vault = address(new ValidatorMock());
        factory.reserve(instance, bytes32("suite"), vault);
        factory.activate(instance, vault, bytes32("installationhash"));
        assertFalse(gov.settleAttendance(id, 32));
        vm.prank(address(gov));
        catalogue.recordFinalizedInstallation(instance, vault);
        assertTrue(gov.settleAttendance(id, 32));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(bob)), 1);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertFalse(gov.settleAttendance(id, 32));
    }

    function testExpiredInstallationClosesOrderWithoutAttendanceDebt() public {
        uint256 id = _collectivePoolAttendance(keccak256("expired attendance"));
        _advance(30 days);
        for (uint256 i; i < 4; ++i) gov.settleAttendance(id, 32);
        assertEq(gov.closedTechnicalCount(), gov.proposal(id).order);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(bob)), 0);
    }

    function testLaterOrderCanSettleBeforeUnfinishedFactoryInstallationExpires() public {
        bytes32 instance = keccak256("late receipt");
        uint256 id = _collectivePoolAttendance(instance);
        vm.prank(bob);
        uint256 next = gov.propose(T.Action.Orientation, abi.encode(bytes32("next topic")), bytes32("public discussion"));
        vm.prank(alice);
        gov.support(next);
        assertEq(_openReady(), next);
        _yes(next);
        _finalize(next);
        address vault = address(new ValidatorMock());
        _advance(1);
        factory.reserve(instance, bytes32("suite"), vault);
        factory.activate(instance, vault, bytes32("installationhash"));
        vm.prank(address(gov));
        catalogue.recordFinalizedInstallation(instance, vault);
        for (uint256 i; i < 4; ++i) gov.settleAttendance(id, 32);
        gov.settleAttendance(next, 32);
        assertEq(gov.closedTechnicalCount(), gov.proposal(next).order);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(bob)), 0);
    }

    function testSuspendedDependencyAfterPoolBallotOpeningCanBeInvalidatedPublicly() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("pool after incident");
        bytes32 hash = catalogue.publishConfiguration(_unitConfiguration(instance,MODEL,500));
        vm.prank(alice);
        uint256 ballot = gov.propose(T.Action.AuthorizeInstance, abi.encode(_request(instance, MODEL, 500)), bytes32("incident dossier"));
        _approveExternalAddresses(founder, instance, MODEL, hash);
        _advance(48 hours);
        assertEq(_openReady(), ballot);
        (D.Dependency[] memory list,) = addressReview.dependencies(MODEL, hash);
        vm.prank(founder);
        addressReview.setDependencySuspended(list[0].key, true, keccak256("service incident"));
        vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        gov.assertDecisionValid(ballot);
        gov.invalidateProposal(ballot);
        assertEq(uint8(gov.proposal(ballot).result), uint8(TechnicalGovernance.Result.Invalidated));
    }

    function testQuarantinedModelReleasesAnAdoptedPoolBallot() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("quarantine after adoption");
        T.InstanceRequest memory request = _request(instance, MODEL, 500);
        catalogue.publishConfiguration(_unitConfiguration(instance, MODEL, 500));
        uint256 ballot = _technical(T.Action.AuthorizeInstance, abi.encode(request));
        _yes(ballot);
        _finalize(ballot);
        assertEq(uint8(gov.proposal(ballot).result), uint8(TechnicalGovernance.Result.Adopted));
        vm.prank(founder);
        catalogue.setModelQuarantine(MODEL, true, 1, keccak256("emergency"));
        gov.invalidateProposal(ballot);
        assertEq(uint8(gov.proposal(ballot).result), uint8(TechnicalGovernance.Result.Invalidated));
        assertEq(uint8(catalogue.authorization(instance).state), uint8(T.InstanceState.None));
    }

    function testDirectPoolRequestMatchesEveryPublishedDossierField() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("exact dossier");
        for (uint256 i; i < 6; ++i) {
            T.InstanceRequest memory r = _request(instance, MODEL, 500);
            bytes memory raw = abi.encode(i == 0 ? bytes32("other instance") : instance,
                i == 1 ? bytes32("other model") : MODEL, uint24(i == 2 ? 100 : 500),
                i == 3 ? bytes32("other calibration") : r.evidenceDigest,
                i == 4 ? bytes32("other economics") : r.economicHash);
            r.configurationHash = catalogue.publishConfiguration(raw);
            if (i == 5) r.installationHash = bytes32("other installation");
            vm.prank(alice);
            vm.expectRevert(PoolCatalogue.InvalidPublication.selector);
            gov.propose(T.Action.AuthorizeInstance, abi.encode(r), keccak256(raw));
            assertEq(uint8(catalogue.authorization(instance).state), uint8(T.InstanceState.None));
        }
    }

    function testNativeAuthorizationDossierRechecksInstallationAndCanRetry() public {
        _prepareModel(MODEL,T.Profile.EXPOSED);
        bytes32 instance = keccak256("local installation preflight");
        bytes memory raw = _unitConfiguration(instance,MODEL,500);
        catalogue.publishConfiguration(raw);
        uint256 ballot = _technical(T.Action.AuthorizeInstance,abi.encode(_request(instance,MODEL,500)));
        _yes(ballot);
        _finalize(ballot);
        _advance(48 hours);
        bytes memory failure = abi.encodeWithSignature("MarketTemporarilyUnavailable()");
        vm.mockCallRevert(address(validator),abi.encodeCall(validator.validateConfiguration,(raw,T.Profile.EXPOSED)),failure);
        vm.expectRevert(failure);
        gov.execute(ballot);
        assertEq(uint8(catalogue.authorization(instance).state),uint8(T.InstanceState.None));
        assertEq(uint8(gov.proposal(ballot).result),uint8(TechnicalGovernance.Result.Adopted));
        vm.clearMockedCalls();
        gov.execute(ballot);
        assertEq(uint8(catalogue.authorization(instance).state),uint8(T.InstanceState.Available));
    }

    function testDossierTemplateRefusalPreservesInstanceAndAdmissionRights() public {
        _prepareModel(MODEL,T.Profile.EXPOSED);
        bytes32 instance = keccak256("source-validation");
        bytes memory raw = _unitConfiguration(instance,MODEL,500);
        T.InstanceRequest memory request = _request(instance,MODEL,500);
        catalogue.publishConfiguration(raw);
        vm.mockCall(address(validator),abi.encodeCall(validator.dossierConfigurationValid,(raw,T.Profile.EXPOSED)),abi.encode(false));
        vm.expectRevert(PoolCatalogue.InvalidPublication.selector);
        vm.prank(alice);
        gov.propose(T.Action.AuthorizeInstance,abi.encode(request),keccak256(raw));
        assertEq(uint8(catalogue.authorization(instance).state),uint8(T.InstanceState.None));
        vm.clearMockedCalls();
        vm.prank(alice);
        uint256 id = gov.propose(T.Action.AuthorizeInstance,abi.encode(request),keccak256(raw));
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Pending));
    }

    function testUnknownDependencyReadFailureCannotInvalidatePoolBallot() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("pool with failed read");
        bytes32 hash = catalogue.publishConfiguration(_unitConfiguration(instance,MODEL,500));
        vm.prank(alice);
        uint256 ballot = gov.propose(T.Action.AuthorizeInstance, abi.encode(_request(instance, MODEL, 500)), bytes32("read dossier"));
        _approveExternalAddresses(founder, instance, MODEL, hash);
        _advance(48 hours);
        assertEq(_openReady(), ballot);
        vm.mockCallRevert(address(factory), abi.encodeWithSelector(factory.previewInstallationHash.selector),
            abi.encodeWithSignature("ServiceUnavailable()"));
        vm.expectRevert();
        gov.invalidateProposal(ballot);
        assertEq(uint8(gov.proposal(ballot).result), uint8(TechnicalGovernance.Result.Pending));
        vm.clearMockedCalls();
        vm.mockCallRevert(
            address(addressReview),
            abi.encodeWithSelector(addressReview.assertApproved.selector, instance, MODEL, hash),
            abi.encodeWithSignature("DependencyReadUnavailable()")
        );
        vm.expectRevert();
        gov.invalidateProposal(ballot);
        assertEq(uint8(gov.proposal(ballot).result), uint8(TechnicalGovernance.Result.Pending));
        vm.clearMockedCalls();
        vm.mockCallRevert(address(validator), abi.encodeWithSignature("dependencyDescriptor(bytes,uint8)", _unitConfiguration(instance,MODEL,500), uint8(T.Profile.EXPOSED)),
            abi.encodeWithSignature("ServiceUnavailable()"));
        vm.expectRevert(PoolExternalAddressReview.DependencyReadUnavailable.selector);
        addressReview.assertApproved(instance, MODEL, hash);
    }

    function testPermanentDependencyApprovalSurvivesElectoratePreparation() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("review during snapshot");
        bytes32 hash = catalogue.publishConfiguration(_unitConfiguration(instance,MODEL,500));
        vm.prank(alice);
        uint256 ballot = gov.propose(T.Action.AuthorizeInstance, abi.encode(_request(instance, MODEL, 500)), bytes32("reviewed dossier"));
        _approveExternalAddresses(founder, instance, MODEL, hash);
        _advance(48 hours);
        for(uint256 i;i<97;++i)members.observe(_fixtureWallet(i));
        members.observe(alice);members.observe(bob);
        assertEq(gov.openNextTechnical(), ballot);
        assertEq(gov.proposal(ballot).start, 0, "the first electorate page must not open the ballot");
        vm.expectRevert();
        _revokeExternalAddresses(founder, instance);
        for (uint256 i; i < 5; ++i) gov.processElectorate(ballot, 32);
        assertGt(gov.proposal(ballot).start, 0, "approved dependencies need no new signature after preparation");
    }

    function testPoolDiscussionExpiresAfterSevenDaysAndMayBeRevised() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        catalogue.publishConfiguration(_unitConfiguration(bytes32("revision"),MODEL,500));
        bytes memory request = abi.encode(_request(bytes32("revision"), MODEL, 500));
        vm.prank(alice);uint256 oldId = gov.propose(T.Action.AuthorizeInstance, request, bytes32("first signed dossier"));
        vm.prank(alice);gov.withdrawProposal(oldId);
        vm.prank(alice);uint256 revised = gov.propose(T.Action.AuthorizeInstance, request, bytes32("revised signed dossier"));
        assertEq(uint8(gov.proposal(oldId).result), uint8(TechnicalGovernance.Result.Withdrawn));
        _advance(7 days);
        assertEq(_openReady(), 0);
        assertEq(uint8(gov.proposal(revised).result), uint8(TechnicalGovernance.Result.Cancelled));
        assertEq(gov.activeTechnicalProposal(gov.memberSeat(alice)), 0);
    }

    function testPoolVersionWithdrawRecreateWithdrawRecreateAndMemberVote() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        bytes32 instance = bytes32("versioned pool");
        T.InstanceRequest memory request = _request(instance, MODEL, 500);
        bytes32[] memory hashes = new bytes32[](3);
        uint256[] memory ids = new uint256[](3);

        for (uint256 i; i < 3; ++i) {
            request.evidenceDigest = keccak256(abi.encode("calibration revision", i + 1));
            request.configurationHash = catalogue.publishConfiguration(
                abi.encode(instance, MODEL, uint24(500), request.evidenceDigest, request.economicHash,alice,alice,uint256(1 ether),keccak256("LIQUIDHUB_POOL_AUTHOR_V1"))
            );
            hashes[i] = keccak256(abi.encode("SIGNED_DOSSIER_VERSION", i + 1));
            vm.prank(alice);
            ids[i] = gov.propose(T.Action.AuthorizeInstance, abi.encode(request), hashes[i]);
            TechnicalGovernance.Proposal memory pending = gov.proposal(ids[i]);
            assertEq(pending.dossierHash, hashes[i]);
            assertEq(pending.supportCount, 1);
            assertTrue(pending.queued);
            assertEq(pending.start, 0);
            assertEq(uint8(catalogue.authorization(instance).state), uint8(T.InstanceState.None));
            vm.prank(bob);
            vm.expectRevert();
            gov.support(ids[i]); // This pool category never needs a second supporter.

            if (i < 2) {
                _advance(48 hours - 1);
                assertEq(_openReady(), 0);
                assertEq(gov.proposal(ids[i]).start, 0);
                vm.prank(alice);
                gov.withdrawProposal(ids[i]);
                TechnicalGovernance.Proposal memory withdrawn = gov.proposal(ids[i]);
                assertEq(uint8(withdrawn.result), uint8(TechnicalGovernance.Result.Withdrawn));
                assertFalse(withdrawn.queued);
                assertEq(gov.activeTechnicalProposal(gov.memberSeat(alice)), 0);
                vm.prank(alice);
                vm.expectRevert();
                gov.castVote(ids[i], 1);
                vm.expectRevert();
                gov.execute(ids[i]);
            }
        }

        assertTrue(ids[0] != ids[1] && ids[1] != ids[2]);
        assertTrue(hashes[0] != hashes[1] && hashes[1] != hashes[2]);
        _advance(48 hours - 1);
        assertEq(_openReady(), 0);
        assertEq(gov.proposal(ids[2]).start, 0);
        _approveExternalAddresses(founder, instance, MODEL, request.configurationHash);
        _advance(1);
        assertEq(_openReady(), ids[2]);
        vm.prank(alice);
        vm.expectRevert();
        gov.withdrawProposal(ids[2]); // An opened ballot cannot be replaced.
        _yes(ids[2]); // Two of the three seats satisfy the 60% sensitive quorum.
        assertEq(gov.proposal(ids[2]).yes, 2);
        assertEq(gov.proposal(ids[2]).no, 0);
        _finalize(ids[2]);
        assertEq(uint8(gov.proposal(ids[2]).result), uint8(TechnicalGovernance.Result.Adopted));
        assertEq(uint8(catalogue.authorization(instance).state), uint8(T.InstanceState.None));
        _advance(48 hours);
        gov.execute(ids[2]);
        T.InstanceAuthorization memory authorized = catalogue.authorization(instance);
        assertEq(uint8(authorized.state), uint8(T.InstanceState.Available));
        assertEq(authorized.request.configurationHash, request.configurationHash);
        assertEq(uint8(gov.proposal(ids[2]).result), uint8(TechnicalGovernance.Result.Executed));
        assertEq(uint8(gov.proposal(ids[0]).result), uint8(TechnicalGovernance.Result.Withdrawn));
        assertEq(uint8(gov.proposal(ids[1]).result), uint8(TechnicalGovernance.Result.Withdrawn));
    }

    function _tiedPoolBallot() internal returns (uint256 id) {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        catalogue.publishConfiguration(_unitConfiguration(bytes32("tie"),MODEL,500));
        vm.prank(alice);
        id = gov.propose(T.Action.AuthorizeInstance, abi.encode(_request(bytes32("tie"), MODEL, 500)), bytes32("signed pool dossier"));
        _approveExternalAddresses(founder, bytes32("tie"), MODEL, _request(bytes32("tie"), MODEL, 500).configurationHash);
        _advance(48 hours);
        assertEq(_openReady(), id);
        vm.prank(founderVoter);gov.castVote(id, 1);
        vm.prank(bob);gov.castVote(id, 2);
        _finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Tie));
        assertEq(gov.decisionDeadline(id), gov.proposal(id).start + 37 days);
        assertEq(_tieReservation(), bytes32("tie"));
    }

    function _tieReservation() internal view returns (bytes32) {
        bytes32 key = addressReview.identityOf(_request(bytes32("tie"), MODEL, 500));
        return catalogue.admissionRegistry().treasuryInstallationGuard().reservedInstance(gov,key);
    }

    function testTiedPoolExpiresEvenWithoutARestartOrKeeper() public {
        uint256 id = _tiedPoolBallot();
        uint64 cutoff = gov.decisionDeadline(id);
        vm.warp(cutoff - 1);
        assertEq(_tieReservation(), bytes32("tie"));
        vm.warp(cutoff);
        assertEq(_tieReservation(), bytes32(0));
        vm.expectRevert(); gov.restartTied(id);
        uint256 paid = bounty.paid();
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Expired));
        assertEq(gov.activeTechnicalProposal(gov.memberSeat(alice)),0);
        assertEq(bounty.paid(), paid);
    }

    function testTiedPoolWithdrawalReleasesIdentityImmediately() public {
        uint256 id = _tiedPoolBallot();
        uint256 next = gov.restartTied(id);
        assertEq(gov.decisionDeadline(next),gov.decisionDeadline(id));
        assertEq(_tieReservation(),bytes32("tie"));
        vm.prank(alice);gov.withdrawProposal(next);
        assertEq(_tieReservation(),bytes32(0));
        vm.expectRevert();gov.restartTied(id);
        vm.expectRevert();gov.invalidateProposal(id);
        assertEq(gov.readyCount(),0);
    }

    function testTiedPoolQueuedSuccessorDoesNotExtendCutoff() public {
        uint256 id = _tiedPoolBallot();
        _authorReady(alice);
        _observeFixtureKeeper(MODEL,_request(bytes32("tie"),MODEL,500).configurationHash);
        uint256 next = gov.restartTied(id);
        uint64 cutoff = gov.decisionDeadline(id);
        vm.warp(cutoff);
        _observeFixtureKeeper(MODEL,_request(bytes32("tie"),MODEL,500).configurationHash);
        assertEq(_tieReservation(),bytes32(0));
        vm.expectRevert();gov.assertDecisionValidForOpening(next);
        _openReady();
        assertEq(gov.proposal(next).start,0);
        gov.invalidateProposal(next);
        assertEq(gov.readyCount(),0);
        assertEq(gov.activeTechnicalProposal(gov.memberSeat(alice)),0);
    }

    function testTiedPoolSecondTieCannotRenewTheReservation() public {
        uint256 id = _tiedPoolBallot();
        uint256 next = gov.restartTied(id);
        _authorReady(alice);
        _observeFixtureKeeper(MODEL,_request(bytes32("tie"),MODEL,500).configurationHash);
        assertEq(_openReady(), next);
        vm.prank(founderVoter);gov.castVote(next,1);
        vm.prank(bob);gov.castVote(next,2);
        _finalize(next);
        assertEq(uint8(gov.proposal(next).result),uint8(TechnicalGovernance.Result.Tie));
        assertEq(gov.decisionDeadline(next),gov.proposal(next).finalizedAt);
        assertEq(_tieReservation(),bytes32(0));
        vm.expectRevert();gov.restartTied(next);
        gov.invalidateProposal(next);
        assertEq(gov.activeTechnicalProposal(gov.memberSeat(alice)),0);
    }

    function testTiedPoolBallotKeepsItsOriginalDiscussionAfterAuthorInterval() public {
        uint256 id = _tiedPoolBallot();
        uint256 next = gov.restartTied(id);
        assertTrue(gov.proposal(next).continuation);
        _authorReady(alice);
        _observeFixtureKeeper(MODEL,_request(bytes32("tie"),MODEL,500).configurationHash);
        assertEq(_openReady(), next);
        assertGt(gov.proposal(next).start, gov.proposal(next).createdAt + 7 days);
        assertGt(gov.decisionDeadline(next),gov.decisionDeadline(id));
        _yes(next);
        _finalize(next);
        assertEq(uint8(gov.proposal(next).result),uint8(TechnicalGovernance.Result.Adopted));
        assertEq(_tieReservation(),bytes32("tie"));
        _advance(48 hours);
        gov.execute(next);
        assertEq(_tieReservation(),bytes32("tie"));
    }

    function testPublicationOnlyCompanyAndImmutable() public {
        factory = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
        validator = new ValidatorMock();
        vm.expectRevert();
        catalogue.publishFactory(address(factory));
        vm.prank(founder);
        catalogue.publishFactory(address(factory));
        (,,bool published,bool factoryAdmitted,) = catalogue.factories(address(factory));
        assertTrue(published && factoryAdmitted);
        T.ModelPublication memory p = _publication(MODEL, T.Profile.EXPOSED);
        vm.expectRevert();
        catalogue.publishModel(p);
        vm.prank(founder);
        catalogue.publishModel(p);
        (, bool modelAdmitted,) = catalogue.model(MODEL);
        assertTrue(modelAdmitted);
        vm.prank(founder);
        vm.expectRevert();
        catalogue.publishModel(p);
        for (uint8 action = 7; action <= 10; ++action) {
            vm.prank(alice); vm.expectRevert();
            gov.propose(T.Action(action), abi.encode(MODEL), bytes32(uint256(action)));
            vm.prank(address(gov)); vm.expectRevert();
            catalogue.applyGovernanceAction(T.Action(action), abi.encode(MODEL), bytes32(uint256(action)), uint64(block.timestamp));
        }
        vm.prank(alice); vm.expectRevert(); catalogue.retireModel(MODEL, bytes32(0));
        vm.prank(alice); vm.expectRevert(); catalogue.retireFactory(address(factory));
    }

    function testProfileFingerprintCannotBeAliased() public {
        factory = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
        validator = new ValidatorMock();
        vm.prank(founder);
        catalogue.publishFactory(address(factory));
        T.ModelPublication memory p = _publication(MODEL, T.Profile.EXPOSED);
        p.profile = T.Profile.STABLE;
        vm.prank(founder);
        vm.expectRevert();
        catalogue.publishModel(p);
    }

    function testExposed3000AcceptedButHigherRejected() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("a"), MODEL, 3000);
        assertEq(catalogue.authorization(bytes32("a")).request.dexFeePips, 3000);
        _rejectRequest(_request(bytes32("b"), MODEL, 3001));
    }

    function testDN1000AcceptedAnd3000Rejected() public {
        _prepareModel(bytes32("DN"), T.Profile.DN);
        _authorize(bytes32("dn1"), bytes32("DN"), 1000);
        _rejectRequest(_request(bytes32("dn2"), bytes32("DN"), 3000));
    }

    function testStable1000AcceptedAnd1001Rejected() public {
        _prepareModel(bytes32("stable"), T.Profile.STABLE);
        _authorize(bytes32("s1"), bytes32("stable"), 1000);
        _rejectRequest(_request(bytes32("s2"), bytes32("stable"), 1001));
    }

    function testNoEconomicBeneficiaryOrFeeHashOverride() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        T.InstanceRequest memory r = _request(bytes32("bad"), MODEL, 500);
        r.economicHash = bytes32("attacker");
        _rejectRequest(r);
    }

    function testOneSuiteAndPublicResumeWithFactoryOrigin() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("one"), MODEL, 500);
        vm.expectRevert();
        catalogue.reserve(bytes32("one"), bytes32("suite"), address(source));
        factory.reserve(bytes32("one"), bytes32("suite"), address(source));
        vm.expectRevert();
        factory.reserve(bytes32("one"), bytes32("suite2"), address(source));
        factory.activate(bytes32("one"), address(source), bytes32("installationhash"));
        assertEq(uint256(catalogue.authorization(bytes32("one")).state), uint256(T.InstanceState.Activated));
        _advance(100 days);
        assertEq(uint256(catalogue.authorization(bytes32("one")).state), uint256(T.InstanceState.Activated));
    }

    function testReservationRequiresRealComponentAndFactoryProof() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("a"), MODEL, 500);
        vm.expectRevert();
        factory.reserve(bytes32("a"), bytes32("suite"), address(0x123));
        factory.setComponentValid(false);
        vm.expectRevert();
        factory.reserve(bytes32("a"), bytes32("suite"), address(source));
    }

    function testStartAndInstallStrictDeadlinesAndNoHeartbeatReset() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("a"), MODEL, 500);
        T.InstanceAuthorization memory a = catalogue.authorization(bytes32("a"));
        vm.warp(uint256(a.eta) + 30 days);
        assertEq(uint256(catalogue.authorization(bytes32("a")).state), uint256(T.InstanceState.Expired));
        vm.expectRevert();
        factory.reserve(bytes32("a"), bytes32("suite"), address(source));
        assertTrue(catalogue.materializeExpiry(bytes32("a")));
        assertFalse(catalogue.materializeExpiry(bytes32("a")));
    }

    function testSevenDayInstallExpiration() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("a"), MODEL, 500);
        factory.reserve(bytes32("a"), bytes32("suite"), address(source));
        assertEq(catalogue.instanceDeadline(bytes32("a")), vm.getBlockTimestamp() + 7 days);
        _advance(7 days);
        vm.expectRevert();
        factory.activate(bytes32("a"), address(source), bytes32("installationhash"));
        assertEq(uint256(catalogue.authorization(bytes32("a")).state), uint256(T.InstanceState.Expired));
    }

    function testCollectiveProtectionNoFounderApprovalAndUniqueFingerprint() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        _authorize(bytes32("a"), MODEL, 500);
        bytes32[] memory keys=addressReview.installationDependencyKeys(MODEL,catalogue.authorization(bytes32("a")).request.configurationHash);
        bytes32 collectiveHold=keys[keys.length-1];
        vm.prank(alice);
        _approveProtection(MODEL, bytes32(0));
        assertFalse(catalogue.protectedNow(MODEL));
        vm.prank(bob);
        _approveProtection(MODEL, bytes32(0));
        if(!catalogue.protectedNow(MODEL))_protect(MODEL);
        assertTrue(catalogue.protectedNow(MODEL));
        assertTrue(addressReview.suspendedDependencies(collectiveHold));
        uint64 eta = catalogue.authorization(bytes32("a")).eta;
        assertEq(catalogue.startDeadline(MODEL, eta), eta + 40 days);
        assertEq(catalogue.instanceDeadline(bytes32("a")), eta + 40 days);
        vm.expectRevert();
        factory.reserve(bytes32("a"), bytes32("suite"), address(source));
        T.ModelPublication memory aliasPublication = _publication(bytes32("alias"), T.Profile.EXPOSED);
        vm.prank(founder);
        catalogue.publishModel(aliasPublication);
        vm.prank(alice);
        vm.expectRevert();
        _approveProtection(bytes32("alias"), bytes32(0));
        _advance(10 days);
        assertFalse(catalogue.protectedNow(MODEL));
        assertFalse(addressReview.suspendedDependencies(collectiveHold));
        factory.reserve(bytes32("a"), bytes32("suite"), address(source));
    }

    function testProtectionCannotSwitchToAnUnadmittedOrDifferentModel() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        T.ModelPublication memory aliasPublication = _publication(bytes32("ALIAS"), T.Profile.EXPOSED);
        vm.prank(founder); catalogue.publishModel(aliasPublication);
        vm.prank(alice); _approveProtection(MODEL, bytes32(0));
        vm.prank(bob); vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _approveProtection(bytes32("ALIAS"), bytes32(0));
        vm.prank(bob); _approveProtection(MODEL, bytes32(0));
        if(!catalogue.protectedNow(MODEL))_protect(MODEL);
        assertTrue(catalogue.protectedNow(MODEL));
    }

    function testProtectionRetirementHonorsThreeBallotCapAndFifoWithoutExtendingStop() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        _orientation(9001);
        vm.prank(bob);
        uint256 second = gov.propose(T.Action.Orientation, abi.encode(bytes32("busy-two")), bytes32("busy-two"));
        vm.prank(founderVoter); gov.support(second); _openReady();
        vm.prank(founderVoter);
        uint256 third = gov.propose(T.Action.Orientation, abi.encode(bytes32("busy-three")), bytes32("busy-three"));
        vm.prank(bob); gov.support(third); _openReady();
        uint256 beforeCount = gov.proposalCount();
        _protect(MODEL);
        if(!catalogue.protectedNow(MODEL))_protect(MODEL);
        assertTrue(catalogue.protectedNow(MODEL));
        assertEq(gov.proposalCount(), beforeCount);
        uint64 stopEnds = catalogue.protectionInfo(MODEL).endedAt;
        vm.warp(stopEnds);
        assertFalse(catalogue.protectedNow(MODEL));
    }

    function testProtectionQueuesEquivalentUnsupportedWithdrawalExactlyOnce() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        uint256 beforeCount = gov.proposalCount();
        _protect(MODEL);
        assertEq(gov.proposalCount(), beforeCount);
        vm.prank(alice); vm.expectRevert();
        gov.propose(T.Action.RetireModel, abi.encode(MODEL, bytes32(0)), bytes32("not votable"));
    }

    function testProtectionKeepsExistingQueuedWithdrawalPositionAndRemovesAuthorVeto() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        uint256 orientation = _orientation(9002);
        uint256 beforeCount = gov.proposalCount();
        _protect(MODEL);
        assertEq(gov.proposalCount(), beforeCount);
        assertEq(uint256(gov.proposal(orientation).action), uint256(T.Action.Orientation));
    }

    function testProtectionDoesNotBlockFounderRetirementWithValidReplacement() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        _protect(MODEL);
        vm.prank(founder); catalogue.retireModel(MODEL, bytes32(0));
        if(!catalogue.protectedNow(MODEL))_protect(MODEL);
        assertTrue(catalogue.protectedNow(MODEL));
        (, bool admitted,) = catalogue.model(MODEL);
        assertFalse(admitted);
    }

    function testProtectionQueuesCurrentCorrectedUnstartedRetirementBallot() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        uint256 beforeCount = gov.proposalCount();
        _protect(MODEL);
        assertEq(gov.proposalCount(), beforeCount);
        assertEq(gov.readyCount(), 0);
    }

    function testProtectionDoesNotReplaceTiedRetirementBallot() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        _protect(MODEL);
        uint64 ended = catalogue.protectionInfo(MODEL).endedAt;
        vm.prank(alice); vm.expectRevert(); _approveProtection(MODEL, bytes32(0));
        assertEq(catalogue.protectionInfo(MODEL).endedAt, ended);
    }

    function testCollectiveProtectionCannotStopTheLastUsableModel() public {
        _prepareModel(MODEL,T.Profile.EXPOSED);_primeProtection(MODEL);
        vm.prank(_fixtureWallet(60));vm.expectRevert(PoolCatalogue.InvalidState.selector);_approveProtection(MODEL, bytes32(0));
        assertFalse(catalogue.protectedNow(MODEL));_prepareDistinctModel(bytes32("REPLACEMENT"),T.Profile.EXPOSED);
        _primeProtection(MODEL);vm.prank(_fixtureWallet(60));_approveProtection(MODEL, bytes32(0));assertTrue(catalogue.protectedNow(MODEL));
        _primeProtection(bytes32("REPLACEMENT"));vm.prank(_fixtureWallet(60));vm.expectRevert(PoolCatalogue.InvalidState.selector);_approveProtection(bytes32("REPLACEMENT"), bytes32(0));
    }

    function testAliasesAndAnotherDexDoNotCountAsIndependentProtectionRoutes() public {
        _prepareModel(MODEL,T.Profile.EXPOSED);_prepareModel(bytes32("SAME_FINGERPRINT"),T.Profile.EXPOSED);_otherDex(T.Profile.EXPOSED);_primeProtection(MODEL);
        vm.prank(_fixtureWallet(60));vm.expectRevert(PoolCatalogue.InvalidState.selector);_approveProtection(MODEL, bytes32(0));
        _prepareDistinctModel(bytes32("SAME_DEX_REPLACEMENT"),T.Profile.EXPOSED);vm.prank(founder);catalogue.setModelQuarantine(bytes32("SAME_DEX_REPLACEMENT"),true,1,bytes32("fault"));_primeProtection(MODEL);
        vm.prank(_fixtureWallet(60));vm.expectRevert(PoolCatalogue.InvalidState.selector);_approveProtection(MODEL, bytes32(0));
        vm.prank(founder);catalogue.setModelQuarantine(bytes32("SAME_DEX_REPLACEMENT"),false,1,bytes32("cleared"));vm.prank(_fixtureWallet(60));_approveProtection(MODEL, bytes32(0));assertTrue(catalogue.protectedNow(MODEL));
    }

    function testProtectionCannotReviveExpiredAuthorization() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareDistinctModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        _authorize(bytes32("a"), MODEL, 500);
        _confirmFixtureActivity();
        _advance(30 days);
        vm.prank(alice);
        _approveProtection(MODEL, bytes32(0));
        vm.prank(bob);
        _approveProtection(MODEL, bytes32(0));
        _advance(10 days);
        assertEq(uint256(catalogue.authorization(bytes32("a")).state), uint256(T.InstanceState.Expired));
    }

    function testRetirementPreservesPendingApprovedInstance() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _prepareModel(bytes32("REPLACEMENT"), T.Profile.EXPOSED);
        _activateModel(bytes32("REPLACEMENT"));
        _authorize(bytes32("a"), MODEL, 500);
        factory.reserve(bytes32("a"), bytes32("suite"), address(source));
        factory.activate(bytes32("a"), address(source), bytes32("installationhash"));
        _confirmFixtureActivity();
        _authorize(bytes32("b"), MODEL, 500);
        _decision(T.Action.RetireModel, abi.encode(MODEL, bytes32(0)));
        assertEq(uint256(catalogue.authorization(bytes32("a")).state), uint256(T.InstanceState.Activated));
        assertEq(uint256(catalogue.authorization(bytes32("b")).state), uint256(T.InstanceState.Available));
        factory.reserve(bytes32("b"), bytes32("suite"), address(source));
        catalogue.assertCanContinue(bytes32("b"));
    }

    function testModelAndFactoryCodeMutationFailClosed() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("a"), MODEL, 500);
        vm.etch(address(factory), hex"00");
        assertEq(uint256(catalogue.authorization(bytes32("a")).state), uint256(T.InstanceState.Invalidated));
    }

    function testStartedExposedInstallationSurvivesModelRetirement() public { _assertStartedInstallationSurvivesModelVote(T.Profile.EXPOSED); }

    function testStartedDnInstallationSurvivesModelRetirement() public { _assertStartedInstallationSurvivesModelVote(T.Profile.DN); }

    function testStartedStableInstallationSurvivesModelRetirement() public { _assertStartedInstallationSurvivesModelVote(T.Profile.STABLE); }

    function testUsableApprovedInstanceCannotBeCancelled() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("race"), MODEL, 500);
        vm.prank(alice); vm.expectRevert();
        gov.propose(T.Action.CancelInstance, abi.encode(bytes32("race")), bytes32("political cancellation"));
        vm.prank(address(gov)); vm.expectRevert();
        catalogue.applyGovernanceAction(T.Action.CancelInstance, abi.encode(bytes32("race")), bytes32("bypass"), uint64(block.timestamp));
        factory.reserve(bytes32("race"), bytes32("suite"), address(source));
        catalogue.assertCanContinue(bytes32("race"));
    }

    function testStartedInstallationSurvivesFactoryRetirement() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        ApprovedFactoryMock original = factory;
        ValidatorMock originalValidator = validator;
        factory = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
        validator = new ValidatorMock();
        vm.prank(founder); catalogue.publishFactory(address(factory));
        _prepareModel(bytes32("REPLACEMENT_FACTORY_MODEL"), T.Profile.EXPOSED);
        _activateModel(bytes32("REPLACEMENT_FACTORY_MODEL"));
        factory = original; validator = originalValidator;
        _authorize(bytes32("pinned-factory"), MODEL, 500);
        _advance(6 days);
        factory.reserve(bytes32("pinned-factory"), bytes32("suite"), address(source));
        vm.prank(founder); catalogue.retireFactory(address(original));
        catalogue.assertCanContinue(bytes32("pinned-factory"));
        factory.activate(bytes32("pinned-factory"), address(source), bytes32("installationhash"));
        assertEq(uint8(catalogue.authorization(bytes32("pinned-factory")).state), uint8(T.InstanceState.Activated));
    }

    function testSafeDependencySuspensionGuardsEveryLocalInstallationStage() public {
        assertEq(addressReview.catalogue(),address(catalogue));
        assertEq(address(addressReview),vm.computeCreateAddress(address(catalogue),2));
        _prepareModel(MODEL,T.Profile.EXPOSED);
        bytes32 id=bytes32("dependency safety");
        _authorize(id,MODEL,500);
        bytes32 configurationHash=catalogue.authorization(id).request.configurationHash;
        bytes32 key=addressReview.installationDependencyKeys(MODEL,configurationHash)[0];
        vm.prank(founder);addressReview.setDependencySuspended(key,true,bytes32("incident"));
        vm.expectRevert();catalogue.assertCanStart(id);
        vm.expectRevert();factory.reserve(id,bytes32("suite"),address(source));
        vm.prank(founder);addressReview.setDependencySuspended(key,false,bytes32("resolved"));
        factory.reserve(id,bytes32("suite"),address(source));
        vm.prank(founder);addressReview.setDependencySuspended(key,true,bytes32("incident"));
        vm.expectRevert();catalogue.assertCanContinue(id);
        vm.expectRevert();factory.activate(id,address(source),bytes32("installationhash"));
        vm.prank(founder);addressReview.setDependencySuspended(key,false,bytes32("resolved"));
        factory.activate(id,address(source),bytes32("installationhash"));
        vm.prank(founder);addressReview.setDependencySuspended(key,true,bytes32("incident"));
        vm.prank(address(gov));catalogue.recordFinalizedInstallation(id,address(source));
        assertTrue(catalogue.isActivatedVault(address(source)));
    }

    function testStartedInstallationStillObeysEmergencyQuarantineAndCodeIntegrity() public {
        _prepareModel(MODEL, T.Profile.EXPOSED);
        _authorize(bytes32("secured"), MODEL, 500);
        factory.reserve(bytes32("secured"), bytes32("suite"), address(source));
        vm.prank(founder); catalogue.setModelQuarantine(MODEL, true, 1, bytes32("security fault"));
        vm.expectRevert(); catalogue.assertCanContinue(bytes32("secured"));
        vm.prank(founder); catalogue.setModelQuarantine(MODEL, false, 1, bytes32("resolved"));
        catalogue.assertCanContinue(bytes32("secured"));
        vm.etch(address(validator), hex"00");
        assertEq(uint8(catalogue.authorization(bytes32("secured")).state), uint8(T.InstanceState.Invalidated));
        assertTrue(catalogue.materializeExpiry(bytes32("secured")));
        assertFalse(catalogue.materializeExpiry(bytes32("secured")));
        vm.expectRevert(); factory.activate(bytes32("secured"), address(source), bytes32("installationhash"));
    }

    function testModelPublicationDoesNotRequireAuditReference() public {
        factory = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
        validator = new ValidatorMock();
        vm.prank(founder);
        catalogue.publishFactory(address(factory));
        T.ModelPublication memory p = _publication(MODEL, T.Profile.EXPOSED);
        p.auditDigest = bytes32(0);
        vm.prank(founder);
        catalogue.publishModel(p);
        (T.ModelPublication memory published, bool admitted,) = catalogue.model(MODEL);
        assertEq(published.auditDigest, bytes32(0));
        assertTrue(admitted);
        _decision(T.Action.AdmitFactory, abi.encode(address(factory)));
        _decision(T.Action.AdmitModel, abi.encode(MODEL));
        (, admitted,) = catalogue.model(MODEL);
        assertTrue(admitted);
    }
    function testPoolPreparationBelowHundredCannotOpenAfterDiscussionExpires() public {
        _prepareModel(MODEL,T.Profile.EXPOSED);
        vm.prank(_fixtureWallet(96));members.resign();
        catalogue.publishConfiguration(_unitConfiguration(bytes32("pending"),MODEL,500));
        uint256 id=_technical(T.Action.AuthorizeInstance,abi.encode(_request(bytes32("pending"),MODEL,500)));
        assertEq(gov.proposal(id).start,0);
        vm.warp(uint256(gov.proposal(id).createdAt)+7 days);
        gov.processElectorate(id,32);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Cancelled));
        assertEq(gov.activeTechnicalProposal(gov.memberSeat(alice)),0);
        assertEq(gov.technicalOpenedCount(),0);
    }
}

contract CatalogueReceiverStub {
    address public immutable gateway;
    uint256 public immutable remoteChainId;

    constructor(address gateway_, uint256 remoteChainId_) {
        gateway = gateway_;
        remoteChainId = remoteChainId_;
    }
}

contract CatalogueRemoteContinuityTest is CatalogueFixture {
    uint256 private constant REMOTE_CHAIN = 8453;
    address private remoteGateway;

    function _configureCatalogueExtensions() internal override {
        remoteGateway = address(new ValidatorMock());
        vm.prank(address(gov));
        catalogue.configureChainGateway(remoteGateway);
    }

    function testUninstalledRemoteModelIdCloneCannotJustifyRetirement() public {
        CatalogueReceiverStub receiver = new CatalogueReceiverStub(remoteGateway, REMOTE_CHAIN);
        vm.prank(founder);
        catalogue.publishChainReceiver(REMOTE_CHAIN, address(receiver), address(receiver).codehash);
        factory = new ApprovedFactoryMock(address(gov), address(catalogue), founder);
        validator = new ValidatorMock();
        vm.prank(founder);
        catalogue.publishFactory(address(factory));
        T.ModelPublication memory original = _publication(bytes32("REMOTE_MODEL"), T.Profile.EXPOSED);
        original.chainId = REMOTE_CHAIN;
        original.technicalFingerprint = catalogue.publicationFingerprint(original);
        vm.prank(founder);
        catalogue.publishModel(original);
        T.ModelPublication memory clone = abi.decode(abi.encode(original), (T.ModelPublication));
        clone.modelId = bytes32("REMOTE_CLONE");
        assertTrue(original.modelId != clone.modelId);
        vm.prank(founder);
        catalogue.publishModel(clone);

        vm.prank(founder);
        vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        catalogue.retireModel(original.modelId, clone.modelId);
        vm.prank(founder);
        vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        catalogue.retireModel(original.modelId, bytes32(0));
    }
}

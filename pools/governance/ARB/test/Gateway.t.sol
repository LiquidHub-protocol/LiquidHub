// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceAdmissionRegistry} from "../src/GovernanceAdmissionRegistry.sol";
import {GovernanceExtensionRegistry} from "../src/GovernanceExtensionRegistry.sol";
import {GovernanceTreasuryInstallationGuard}from "../src/GovernanceTreasuryInstallationGuard.sol";
import {Test} from "forge-std/Test.sol";
import {GovernanceChainGateway as Gateway} from "../src/GovernanceChainGateway.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {GovernanceTypes as G} from "../src/GovernanceTypes.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {GovernanceExecutionLib} from "../src/GovernanceExecutionLib.sol";
import {IRemoteNetworkAdmissions}from "../src/GovernanceAdmissionRegistry.sol";
import {IGovernanceLifecycleRegistry} from "../src/interfaces/IGovernanceIntegration.sol";
import {GovernanceCommandJournal,ICommandCatalogue,ICommandShadowFactory,ICommandDependencyRegistry} from "../src/multichain/GovernanceCommandJournal.sol";
import {RemoteNetworkTypes as N} from "../src/multichain/RemoteNetworkTypes.sol";

contract PortCodeFixture {
    bytes32 public constant protocolId = bytes32("UNISWAP_V3");
    bytes32 public constant configurationDomain = bytes32("domain");
    function dossierConfigurationValid(bytes calldata raw,G.Profile) external pure returns(bool) { return raw.length == 32; }
    function configurationSummary(bytes calldata raw) external pure returns(bytes32,bytes32,uint24,bytes32,bytes32) {
        return (bytes32(abi.decode(raw,(uint256))+100),bytes32("REMOTE_TEMPLATE"),500,bytes32("calibration"),bytes32("economics"));
    }
    function dependencyDescriptor(bytes calldata, G.Profile profile) external pure returns (bytes memory) {
        G.AssetDependencies memory d;
        d.schema="LIQUIDHUB_ASSETS_V1";d.chainId=8453;d.profile=profile;
        d.token0=address(11);d.token1=address(12);d.feed0=address(13);d.feed1=address(14);
        d.maxAge0=1 days;d.maxAge1=1 days;d.decimals0=18;d.decimals1=6;
        return abi.encode(d);
    }
}
/// @dev Only the independently received adapter directory is a fixture here;
/// the separate ProofChainReceiver suite tests its real MPT authentication.
contract FinalizedAdapterDirectoryBoundary {
    mapping(uint256=>address)public canonicalReceiptAdapters;
    constructor(uint256 chain,address adapter){canonicalReceiptAdapters[chain]=adapter;}
}

contract RemoteFactoryFixture {
    function previewInstallationHash(bytes32 id,address,bytes32,G.Profile,bytes calldata) external pure returns(bytes32) {
        return keccak256(abi.encode("installation",id));
    }
    bytes32 public constant protocolId = bytes32("UNISWAP_V3");
    address public immutable governance;
    address public immutable catalogue;
    address public immutable founder;

    constructor(address g, address c, address f) {
        governance = g;
        catalogue = c;
        founder = f;
    }
}

/// @dev Transport is explicitly a proof fixture, not a received bridge adapter.
contract ReceivedAdapterFixture {
    address public gateway;
    uint256 public remoteChainId;
    bool public proofs = true;
    uint256 public dispatches;
    mapping(bytes32 => bytes32) public recoveryState;
    mapping(bytes32 => bytes32) public installationRecoveryState;

    constructor(address g, uint256 c) {
        gateway = g;
        remoteChainId = c;
    }

    function setBindings(address g, uint256 c) external {
        gateway = g;
        remoteChainId = c;
    }

    /// @dev Explicit mock transport seam, not a live remote incident proof.
    function verifyObjectiveIncident(bytes32,uint8 category,bytes32 evidence) external view returns(bool){
        return proofs&&category>=1&&category<=3&&evidence!=bytes32(0);
    }
    function currentObjectiveIncident(bytes32,uint8 category) external view returns(bytes32){
        return proofs&&category>=1&&category<=3?bytes32("incident"):bytes32(0);
    }

    function dispatch(bytes calldata, address) external payable {
        require(msg.sender == gateway);
        ++dispatches;
    }

    function verifyReceipt(bytes32, bytes32, bytes calldata proof) external view returns (bool) {
        return proofs && keccak256(proof) == keccak256(hex"01");
    }

    function verifyCompanyInstallation(
        uint256 chain,
        address vault,
        bytes32 modelId,
        bytes32 installationHash,
        bytes calldata proof
    ) external view returns (bool) {
        return chain == remoteChainId && vault != address(0) && modelId != 0 && installationHash != 0 && proofs
            && keccak256(proof) == keccak256(hex"01");
    }

    function companyStarted(bytes32 poolId) external {
        Gateway(gateway).markCompanyRemotePoolStarted(poolId, hex"01");
    }

    function verifySafety(bytes32, uint64, bytes32, bytes calldata proof) external view returns (bool) {
        return proofs && keccak256(proof) == keccak256(hex"01");
    }

    bool private _clearance;
    function setClearance(bool yes) external { _clearance=yes; }
    function verifyObjectiveClearance(bytes32,uint8,bytes32) external view returns(bool){return _clearance;}
    function setProofs(bool b) external {
        proofs = b;
    }

    function recoveryProofVersion() external pure returns(bytes32) { return keccak256("LIQUIDHUB_RECEIVER_RECOVERY_V2"); }

    function verifyReceiverRecovery(uint8 kind,bytes32 subject,bytes32 stateHash,address replacement,bytes calldata proof) external view returns(bool) {
        if(kind>1||replacement==address(0)||stateHash==0)return false;
        bytes32 recorded=kind==0?recoveryState[subject]:installationRecoveryState[subject];
        return proofs&&recorded==stateHash&&keccak256(proof)==keccak256(hex"02");
    }

    function anchorRecovery(bytes32 poolId, bytes32 stateHash) external {
        recoveryState[poolId] = stateHash;
    }

    function verifyPoolRecovery(bytes32 poolId, bytes32 stateHash, bytes calldata proof) external view returns (bool) {
        // Only a state-machine fixture. The production adapter must use a
        // finalized message from the authenticated source-chain endpoint.
        return proofs && recoveryState[poolId] == stateHash && stateHash != bytes32(0)
            && keccak256(proof) == keccak256(hex"02");
    }

    function anchorInstallationRecovery(bytes32 digest, bytes32 stateHash) external {
        installationRecoveryState[digest] = stateHash;
    }

    function verifyInstallationRecovery(bytes32 digest, bytes32 stateHash, bytes calldata proof)
        external view returns (bool)
    {
        return proofs && installationRecoveryState[digest] == stateHash && stateHash != bytes32(0)
            && keccak256(proof) == keccak256(hex"02");
    }

    function deliver(bytes32 id, Gateway.Receipt calldata receipt) external {
        Gateway(gateway).deliverReceipt(id, receipt, hex"01");
    }

    function safety(bytes32 id, uint64 revision, bytes32 evidence) external {
        Gateway(gateway).reportRemoteSafety(id, revision, evidence, hex"01");
    }
}

/// @notice Typed future ports against the real Catalogue, Gateway and Registry.
/// Governor authority and transport finality are fixtures; this suite never
/// claims that another blockchain/bridge is deployed, audited or active.
contract GatewayPortsTest is Test {
    function founder() external view returns (address) {
        return address(this);
    }
    uint256 private constant REMOTE = 8453;
    PoolCatalogue private catalogue;
    LiquidHubVaultRegistry private registry;
    Gateway private gateway;
    ReceivedAdapterFixture private adapter;
    mapping(uint256 => ReceivedAdapterFixture) private recoveryAuthority;

    function _pinRecoveryAuthority(uint256 chain) private {
        ReceivedAdapterFixture authority = new ReceivedAdapterFixture(address(gateway), chain);
        catalogue.admissionRegistry().registerRecoveryAuthority(chain,address(authority),address(authority).codehash);
        recoveryAuthority[chain]=authority;
    }

    RemoteFactoryFixture private factory;
    PortCodeFixture private validator;
    bytes32 private constant MODEL = bytes32("REMOTE_TEMPLATE");
    uint256 private decisions;

    function testCompanyRemoteLaneDoesNotNeedCatalogueAdmission() public {
        uint256 chain = 10;
        ReceivedAdapterFixture receiver = new ReceivedAdapterFixture(address(gateway), chain);
        vm.prank(address(0xBAD));
        vm.expectRevert();
        gateway.configureCompanyReceiver(chain, address(receiver));
        gateway.configureCompanyReceiver(chain, address(receiver));
        vm.prank(address(0xBAD));
        vm.expectRevert();
        gateway.registerCompanyRemotePool(chain, address(0xCAFE), MODEL, bytes32("installation"), hex"01");
        bytes32 id = gateway.registerCompanyRemotePool(chain, address(0xCAFE), MODEL, bytes32("installation"), hex"01");
        assertEq(registry.remotePoolChain(id), chain);
        uint256 beforeCount = registry.activeVaultCount();
        receiver.companyStarted(id);
        receiver.companyStarted(id);
        assertEq(registry.activeVaultCount(), beforeCount + 1);
        vm.expectRevert();
        gateway.registerCompanyRemotePool(chain, address(0xCAFE), MODEL, bytes32("another installation"), hex"01");
        (address admitted,) = catalogue.receivedChainReceiver(chain);
        assertEq(admitted, address(0));
    }

    function testCanAddIndependentRemoteChainAfterSealedBootstrap() public {
        uint256 ethereum = 1;
        ReceivedAdapterFixture ethereumReceiver = new ReceivedAdapterFixture(address(gateway), ethereum);
        vm.expectRevert();
        catalogue.publishChainReceiver(ethereum, address(adapter), address(adapter).codehash);
        catalogue.publishChainReceiver(ethereum, address(ethereumReceiver), address(ethereumReceiver).codehash);
        vm.expectRevert();
        catalogue.validateAction(G.Action.AdmitChainReceiver,
            abi.encode(ethereum, address(ethereumReceiver), address(ethereumReceiver).codehash));
        vm.expectRevert();
        catalogue.validateAction(G.Action.RetireChainReceiver, abi.encode(ethereum));
        _action(G.Action.AdmitChainReceiver,
            abi.encode(ethereum, address(ethereumReceiver), address(ethereumReceiver).codehash));
        (address admittedBase,) = catalogue.receivedChainReceiver(REMOTE);
        (address admittedEthereum,) = catalogue.receivedChainReceiver(ethereum);
        assertEq(admittedBase, address(adapter));
        assertEq(admittedEthereum, address(ethereumReceiver));

        gateway.configureCompanyReceiver(ethereum, address(ethereumReceiver));
        bytes32 id = gateway.registerCompanyRemotePool(
            ethereum, address(0xE771), bytes32("ETHEREUM_TEMPLATE"), bytes32("installation"), hex"01"
        );
        assertEq(registry.remotePoolChain(id), ethereum);
        ethereumReceiver.companyStarted(id);
        assertEq(registry.activeVaultCount(), 1);
    }

    function testCompanyRemoteProofAndFrozenAuthorityCannotBeBypassed() public {
        uint256 chain = 10;
        ReceivedAdapterFixture first = new ReceivedAdapterFixture(address(gateway), chain);
        gateway.configureCompanyReceiver(chain, address(first));
        first.setProofs(false);
        vm.expectRevert();
        gateway.registerCompanyRemotePool(chain, address(0xCAFE), MODEL, bytes32("installation"), hex"01");
        first.setProofs(true);
        bytes32 id = gateway.registerCompanyRemotePool(chain, address(0xCAFE), MODEL, bytes32("installation"), hex"01");
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), chain);
        gateway.configureCompanyReceiver(chain, address(next));
        assertEq(gateway.companyPoolReceiver(id), address(first));
        vm.expectRevert();
        next.companyStarted(id);
        first.companyStarted(id);
        vm.etch(address(first), hex"00");
        vm.expectRevert();
        gateway.markCompanyRemotePoolStarted(id, hex"01");
    }

    function testChangedCompanyReceiverBindingsCannotReserveAnUnrelayableRetirement() public {
        _six();
        uint256 chain = 10;
        ReceivedAdapterFixture receiver = new ReceivedAdapterFixture(address(gateway), chain);
        gateway.configureCompanyReceiver(chain, address(receiver));
        bytes32 id = gateway.registerCompanyRemotePool(
            chain, address(0xCAFE), MODEL, bytes32("installation"), hex"01"
        );
        receiver.companyStarted(id);
        receiver.setBindings(address(0xBAD), chain);
        vm.expectRevert();
        gateway.requestRetirement(id, bytes32("closure"), 1, bytes32("incident"), uint64(block.timestamp));
        assertEq(registry.remoteReservedClosures(), 0);
    }

    function setUp() public {
        vm.warp(100 days);
        vm.chainId(42161);
        catalogue = new PoolCatalogue(address(this), address(this),new GovernanceTreasuryInstallationGuard());
        vm.mockCall(address(this), abi.encodeWithSignature("catalogue()"), abi.encode(address(catalogue)));
        catalogue.configureGovernance(address(this));
        registry = new LiquidHubVaultRegistry(address(this));
        PortCodeFixture voting = new PortCodeFixture();
        PortCodeFixture journal = new PortCodeFixture();
        registry.configureProtocol(address(voting), address(catalogue), address(journal));
        gateway = new Gateway(address(this), address(catalogue), address(registry));
        registry.configureChainGateway(address(gateway));
        catalogue.configureChainGateway(address(gateway));
        _pinRecoveryAuthority(REMOTE);
        _pinRecoveryAuthority(1);
        _pinRecoveryAuthority(10);
        adapter = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(adapter), address(adapter).codehash);
        catalogue.sealInstallation();
        registry.sealProtocolBootstrap();
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(adapter), address(adapter).codehash));
        factory = new RemoteFactoryFixture(address(this), address(catalogue), address(this));
        validator = new PortCodeFixture();
        catalogue.publishFactory(address(factory));
        G.ModelPublication memory p = G.ModelPublication(
            MODEL,
            REMOTE,
            bytes32("UNISWAP_V3"),
            address(factory),
            address(factory).codehash,
            address(validator),
            address(validator).codehash,
            bytes32("root"),
            bytes32("economics"),
            bytes32("domain"),
            bytes32(0),
            bytes32("audit"),
            G.Profile.EXPOSED
        );
        p.technicalFingerprint = catalogue.publicationFingerprint(p);
        catalogue.publishModel(p);
        _action(G.Action.AdmitFactory, abi.encode(address(factory)));
        _action(G.Action.AdmitModel, abi.encode(MODEL));
    }

    function _action(G.Action action, bytes memory payload) private {
        if (action == G.Action.AdmitFactory || action == G.Action.AdmitModel || action == G.Action.AdmitChainReceiver) return;
        if (action == G.Action.RetireChainReceiver) {
            catalogue.retireChainReceiver(abi.decode(payload, (uint256)));
            return;
        }
        catalogue.applyGovernanceAction(action, payload, bytes32(++decisions), uint64(vm.getBlockTimestamp()));
    }

    function _authorization(uint256 number) private returns (bytes32 id) {
        id = bytes32(number + 100);
        bytes memory raw = abi.encode(number);
        bytes32 hash = catalogue.publishConfiguration(raw);
        G.InstanceRequest memory r = G.InstanceRequest(
            id,
            MODEL,
            hash,
            bytes32("economics"),
            keccak256(abi.encode("installation", id)),
            bytes32("calibration"),
            REMOTE,
            500, bytes32(0)
        );
        if(address(catalogue.admissionRegistry().extensions())==address(0))
            catalogue.admissionRegistry().configureExtensions(new GovernanceExtensionRegistry(address(catalogue.admissionRegistry())));
        vm.prank(address(this));catalogue.externalAddressReview().approveExternalAddresses(id,MODEL,hash);
        _action(G.Action.AuthorizeInstance, abi.encode(r));
    }

    function _request(uint256 number) private returns (bytes32 id, bytes32 digest) {
        id = _authorization(number);
        digest = gateway.requestInstallation(id);
        gateway.relayEnvelope(digest);
    }

    function _receipt(bytes32 id, address vault, uint8 status) private view returns (Gateway.Receipt memory) {
        return Gateway.Receipt(
            status,
            vault,
            keccak256(abi.encode("suite", id)),
            keccak256(abi.encode("installation", id)),
            uint64(vm.getBlockTimestamp()),
            1
        );
    }

    function _activate(uint256 number) private returns (bytes32 poolId) {
        (bytes32 id, bytes32 digest) = _request(number);
        address vault = address(uint160(number + 0x10000));
        Gateway.Receipt memory r = _receipt(id, vault, 0);
        adapter.deliver(digest, r);
        r.status = 1;
        adapter.deliver(digest, r);
        r.status = 2;
        adapter.deliver(digest, r);
        poolId = gateway.canonicalPoolId(REMOTE, vault, id);
    }

    function _six() private returns (bytes32 first, bytes32 second) {
        for (uint256 i; i < 6; ++i) {
            bytes32 id = _activate(i);
            if (i == 0) first = id;
            if (i == 1) second = id;
        }
        assertEq(registry.activeVaultCount(), 6);
    }

    function testUnsupportedReceiverAndCompanyPublicationBindingsFailClosed() public {
        vm.expectRevert();
        catalogue.publishChainReceiver(REMOTE + 1, address(adapter), address(adapter).codehash);
        vm.expectRevert();
        catalogue.validateAction(G.Action.AdmitChainReceiver, abi.encode(REMOTE + 1, address(adapter), address(adapter).codehash));
        vm.expectRevert();
        gateway.requestRetirement(bytes32("unknown"), bytes32("decision"), 1, keccak256("security evidence"), uint64(block.timestamp));
    }

    function testSuspendedDependencyStopsRemoteDispatchAndCommandPublication() public {
        bytes32 id=_authorization(49);
        bytes32 hash=catalogue.authorization(id).request.configurationHash;
        bytes32 key=catalogue.externalAddressReview().installationDependencyKeys(MODEL,hash)[0];
        catalogue.externalAddressReview().setDependencySuspended(key,true,bytes32("incident"));
        vm.expectRevert();gateway.requestInstallation(id);
        catalogue.externalAddressReview().setDependencySuspended(key,false,bytes32("restored"));
        bytes32 digest=gateway.requestInstallation(id);
        gateway.relayEnvelope(digest);
        catalogue.externalAddressReview().setDependencySuspended(key,true,bytes32("new incident"));
        GovernanceCommandJournal journal=new GovernanceCommandJournal(gateway,ICommandCatalogue(address(catalogue)));
        assertFalse(gateway.authorizationStillValid(digest));
        vm.expectRevert();journal.publishInstallation(digest);
        catalogue.externalAddressReview().setDependencySuspended(key,false,bytes32("recovered"));
        (G.ModelPublication memory model,,)=catalogue.model(MODEL);
        bytes memory config=catalogue.configuration(hash);
        bytes memory descriptor=validator.dependencyDescriptor(config,model.profile);
        // Only the remote mirror's received configuration and asset admission
        // are fixtures. The journal, Safe registry, catalogue and gateway are real.
        vm.mockCall(address(factory),abi.encodeCall(ICommandShadowFactory.remoteModel,(MODEL)),abi.encode(model));
        vm.mockCall(address(factory),abi.encodeCall(ICommandShadowFactory.remoteProgram,(MODEL)),abi.encode(address(0),bytes32(0)));
        vm.mockCall(address(factory),abi.encodeCall(ICommandShadowFactory.dependencyDescriptor,(config,model.profile)),abi.encode(descriptor));
        vm.mockCall(address(catalogue.admissionRegistry()),abi.encodeCall(ICommandDependencyRegistry.admittedDependencies,(keccak256(descriptor))),abi.encode(true));
        N.DependencyReview memory review=journal.installationDependencyReview(MODEL,hash);
        assertEq(review.registry,address(catalogue.externalAddressReview()));
        assertEq(review.registryCodeHash,review.registry.codehash);
        assertEq(review.keys[0],key);
        assertEq(review.suspensionSlot,catalogue.externalAddressReview().suspensionMappingSlot());
        N.Installation memory command=N.Installation(gateway.getEnvelope(digest),model,catalogue.authorization(id),config,
            address(0),bytes32(0),keccak256(descriptor),keccak256(abi.encode(review)));
        assertEq(journal.publishInstallation(digest),keccak256(abi.encode(command)));
    }

    function testRemoteQuarantineBlocksExistingAuthorizationAndResumesOnlyAfterRelease() public {
        bytes32 id = _authorization(42);
        catalogue.setModelQuarantine(MODEL, true, 2, bytes32("dependency incident"));
        vm.expectRevert();
        catalogue.assertRemoteAuthorization(id, false);
        vm.expectRevert();
        gateway.requestInstallation(id);
        catalogue.setModelQuarantine(MODEL, false, 2, bytes32("dependency restored"));
        bytes32 digest = gateway.requestInstallation(id);
        catalogue.setModelQuarantine(MODEL, true, 2, bytes32("new incident"));
        assertFalse(gateway.authorizationStillValid(digest));
        vm.expectRevert();
        gateway.relayEnvelope(digest);
    }

    function testObjectiveRemoteRetirementValidationRejectsUnknownInactiveOrBelowFloor() public {
        GovernanceExecutionLib.Dependencies memory d;
        d.registry = IGovernanceLifecycleRegistry(address(registry));
        d.gateway = address(gateway);
        vm.expectRevert();
        GovernanceExecutionLib.validateAction(
            d, G.Action.RetireRemotePool, abi.encode(bytes32("unknown"), uint8(1), bytes32("incident")), 0
        );
        (bytes32 first,) = _six();
        GovernanceExecutionLib.validateAction(
            d, G.Action.RetireRemotePool, abi.encode(first, uint8(1), bytes32("incident")), 0
        );
        adapter.safety(first, 1, bytes32("confirmed security closure"));
        vm.expectRevert();
        GovernanceExecutionLib.validateAction(
            d, G.Action.RetireRemotePool, abi.encode(first, uint8(1), bytes32("incident")), 0
        );
    }

    function testFirstCreateActivationAndMintAreOrderedAndOneUse() public {
        (bytes32 id, bytes32 digest) = _request(1);
        Gateway.Receipt memory r = _receipt(id, address(0x10001), 1);
        vm.expectRevert();
        adapter.deliver(digest, r);
        r.status = 0;
        adapter.deliver(digest, r);
        vm.expectRevert();
        adapter.deliver(digest, r);
        r.status = 1;
        r.vault = address(0x999);
        vm.expectRevert();
        adapter.deliver(digest, r);
        r.vault = address(0x10001);
        r.suiteId = bytes32("wrong");
        vm.expectRevert();
        adapter.deliver(digest, r);
        r = _receipt(id, address(0x10001), 1);
        adapter.deliver(digest, r);
        r.status = 2;
        adapter.deliver(digest, r);
        assertEq(registry.activeVaultCount(), 1);
        vm.expectRevert();
        adapter.deliver(digest, r);
    }

    function testSameRemoteVaultCannotBeCountedTwice() public {
        _activate(1);
        (bytes32 id, bytes32 digest) = _request(2);
        Gateway.Receipt memory r = _receipt(id, address(0x10001), 0);
        adapter.deliver(digest, r);
        r.status = 1;
        vm.expectRevert();
        adapter.deliver(digest, r);
        assertEq(registry.activeVaultCount(), 1);
    }

    function testInvalidProofAndUnsentFirstCreateNeverReserve() public {
        bytes32 id = _authorization(4);
        bytes32 digest = gateway.requestInstallation(id);
        Gateway.Receipt memory r = _receipt(id, address(0x104), 0);
        vm.expectRevert();
        adapter.deliver(digest, r);
        gateway.relayEnvelope(digest);
        adapter.setProofs(false);
        vm.expectRevert();
        adapter.deliver(digest, r);
        assertEq(uint8(catalogue.authorization(id).state), uint8(G.InstanceState.Available));
    }

    function testCancellationAndExpirationCannotBeBypassedByReceipt() public {
        bytes32 id = _authorization(5);
        bytes32 digest = gateway.requestInstallation(id);
        vm.expectRevert(PoolCatalogue.InvalidState.selector);
        _action(G.Action.CancelInstance, abi.encode(id));
        vm.warp(vm.getBlockTimestamp() + 31 days);
        _action(G.Action.CancelInstance, abi.encode(id));
        Gateway.Receipt memory r = _receipt(id, address(0x105), 0);
        vm.expectRevert();
        adapter.deliver(digest, r);
        (id, digest) = _request(6);
        r = _receipt(id, address(0x106), 0);
        vm.warp(vm.getBlockTimestamp() + 38 days);
        vm.expectRevert();
        adapter.deliver(digest, r);
    }

    function testDelayedFirstCreateCannotResetTheDispatchBudget() public {
        (bytes32 id, bytes32 digest) = _request(7);
        uint256 eta = vm.getBlockTimestamp();
        vm.warp(eta + 5 days);
        Gateway.Receipt memory r = _receipt(id, address(0x107), 0);
        vm.warp(eta + 6 days);
        adapter.deliver(digest, r);
        assertEq(catalogue.authorization(id).startedAt, eta);
        r.status = 1;
        adapter.deliver(digest, r);
        assertEq(uint8(catalogue.authorization(id).state), uint8(G.InstanceState.Activated));
    }
    function testFinalizedSourceExecutedOnTimeCanBeIndexedAfterItsProofDelay()public{
        FinalizedAdapterDirectoryBoundary directory=new FinalizedAdapterDirectoryBoundary(REMOTE,address(adapter));
        catalogue.admissionRegistry().configureNetworkAdmissions(IRemoteNetworkAdmissions(address(directory)));
        (bytes32 id,bytes32 digest)=_request(280);uint256 eta=vm.getBlockTimestamp();
        Gateway.Receipt memory r=_receipt(id,address(0x1280),0);r.createdAt=uint64(eta+6 days);
        vm.warp(eta+57 days-1);assertFalse(catalogue.materializeExpiry(id));
        vm.warp(eta+57 days);assertTrue(catalogue.materializeExpiry(id));
        assertEq(uint8(catalogue.authorization(id).state),uint8(G.InstanceState.Expired));
        adapter.deliver(digest,r);r.status=1;adapter.deliver(digest,r);
        assertEq(uint8(catalogue.authorization(id).state),uint8(G.InstanceState.Activated));
        assertEq(catalogue.authorization(id).startedAt,eta);vm.expectRevert();adapter.deliver(digest,r);
    }
    function testFinalizedReceiptStillCannotCreateOutsideTheAuthenticatedSourceWindow()public{
        catalogue.admissionRegistry().configureNetworkAdmissions(IRemoteNetworkAdmissions(address(new FinalizedAdapterDirectoryBoundary(REMOTE,address(adapter)))));
        (bytes32 id,bytes32 digest)=_request(281);Gateway.Receipt memory r=_receipt(id,address(0x1281),0);
        uint256 eta=vm.getBlockTimestamp();
        assertEq(gateway.getEnvelope(digest).expiresAt,eta+57 days-1);
        assertEq(catalogue.instanceDeadline(id),eta+57 days);
        vm.warp(eta+59 days);
        r.createdAt=uint64(eta+57 days);vm.expectRevert();adapter.deliver(digest,r);
        r.createdAt=uint64(eta-1);vm.expectRevert();adapter.deliver(digest,r);
        r.createdAt=uint64(eta+57 days-1);adapter.deliver(digest,r);
        assertEq(gateway.createdAt(digest),r.createdAt);
    }

    function testFirstRemoteDispatchPreventsCancellationBeforeCreateAcknowledgement() public {
        (bytes32 id,) = _request(70);
        vm.expectRevert(); catalogue.validateAction(G.Action.CancelInstance, abi.encode(id));
        vm.expectRevert(); _action(G.Action.CancelInstance, abi.encode(id));
        assertEq(catalogue.authorization(id).startedAt, block.timestamp);
        assertEq(uint8(catalogue.authorization(id).state), uint8(G.InstanceState.Available));
    }

    function testStartedRemoteInstallationKeepsItsApprovedProofAuthority() public {
        (bytes32 id, bytes32 digest) = _request(71);
        uint64 began = catalogue.authorization(id).startedAt;
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        assertTrue(gateway.authorizationStillValid(digest));
        gateway.relayEnvelope(digest);
        assertEq(adapter.dispatches(), 2);
        assertEq(next.dispatches(), 0);
        assertEq(catalogue.authorization(id).startedAt, began);
        Gateway.Receipt memory r = _receipt(id, address(0x171), 0);
        vm.expectRevert(); next.deliver(digest, r);
        adapter.deliver(digest, r);
        r.status = 1;
        vm.expectRevert(); next.deliver(digest, r);
        adapter.deliver(digest, r);
        r.status = 2; adapter.deliver(digest, r);
        assertEq(registry.activeVaultCount(), 1);
        assertEq(uint8(catalogue.authorization(id).state), uint8(G.InstanceState.Activated));
    }

    function testDispatchedRemoteInstallationStillFailsClosedOnPinnedReceiverCodeChange() public {
        (bytes32 id, bytes32 digest) = _request(72);
        vm.etch(address(adapter), hex"00");
        assertFalse(gateway.authorizationStillValid(digest));
        assertEq(uint8(catalogue.authorization(id).state), uint8(G.InstanceState.Invalidated));
        vm.expectRevert(); gateway.relayEnvelope(digest);
    }

    function testLateCreateAcknowledgementCannotReviveAnExpiredDispatch() public {
        (bytes32 id, bytes32 digest) = _request(73);
        Gateway.Receipt memory r = _receipt(id, address(0x173), 0);
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(); adapter.deliver(digest, r);
        assertEq(uint8(catalogue.authorization(id).state), uint8(G.InstanceState.Expired));
    }

    function testInFlightRetirementReservationSurvivesTimeoutAndSafeRevision() public {
        (bytes32 first, bytes32 second) = _six();
        bytes32 digest = gateway.requestRetirement(first, bytes32("close"), 1, keccak256("security evidence"), uint64(block.timestamp));
        gateway.relayEnvelope(digest);
        assertTrue(registry.remoteClosureCommitted(first));
        adapter.safety(second, 1, bytes32("danger"));
        assertEq(registry.activeVaultCount(), 4);
        assertEq(registry.reservedClosures(), 0);
        vm.warp(vm.getBlockTimestamp() + 31 days);
        vm.expectRevert();
        gateway.relayEnvelope(digest);
        assertTrue(registry.remoteClosureCommitted(first));
        Gateway.Receipt memory r =
            Gateway.Receipt(5, address(0), bytes32(0), bytes32(0), uint64(vm.getBlockTimestamp()), 1);
        adapter.setProofs(false);
        vm.expectRevert();
        adapter.deliver(digest, r);
        assertTrue(registry.remoteClosureCommitted(first));
        assertEq(gateway.receiptStage(digest), 0);
        adapter.setProofs(true);
        adapter.deliver(digest, r);
        assertEq(registry.remoteReservedClosures(), 0);
        assertEq(registry.reservedClosures(), 0);
        assertEq(registry.activeVaultCount(), 5);
        vm.expectRevert();
        adapter.deliver(digest, r);
    }

    function testUnrelayedRecoveredIncidentCanReleaseClosureSlotWithoutRemoteReceipt() public {
        (bytes32 first,) = _six();
        bytes32 digest = gateway.requestRetirement(first, bytes32("close"), 2, bytes32("reversible fault"), uint64(block.timestamp));
        assertEq(registry.remoteReservedClosures(), 1);
        vm.expectRevert();
        gateway.cancelUnrelayedRetirement(digest);
        adapter.setProofs(false);
        vm.expectRevert(); gateway.cancelUnrelayedRetirement(digest);
        assertEq(registry.remoteReservedClosures(),1);
        adapter.setClearance(true);
        gateway.cancelUnrelayedRetirement(digest);
        assertEq(registry.remoteReservedClosures(), 0);
        assertEq(gateway.receiptStage(digest), 3);
        vm.expectRevert();
        gateway.relayEnvelope(digest);
        GovernanceCommandJournal journal = new GovernanceCommandJournal(gateway, ICommandCatalogue(address(catalogue)));
        vm.expectRevert();
        journal.publishRetirement(digest);
    }

    function testDispatchedRecoveredIncidentKeepsFrozenCommandForProvenNonexecution() public {
        (bytes32 first,) = _six();
        bytes32 digest = gateway.requestRetirement(first, bytes32("close"), 2, bytes32("reversible fault"), uint64(block.timestamp));
        gateway.relayEnvelope(digest);
        adapter.setProofs(false);
        assertFalse(gateway.authorizationStillValid(digest));
        vm.expectRevert();
        gateway.cancelUnrelayedRetirement(digest);
        GovernanceCommandJournal journal = new GovernanceCommandJournal(gateway, ICommandCatalogue(address(catalogue)));
        assertTrue(journal.publishRetirement(digest) != bytes32(0));
        assertTrue(registry.remoteClosureCommitted(first));
        adapter.setProofs(true);
        Gateway.Receipt memory r = Gateway.Receipt(5, address(0), bytes32(0), bytes32(0), uint64(block.timestamp), 1);
        adapter.deliver(digest, r);
        assertEq(registry.remoteReservedClosures(), 0);
        assertEq(gateway.retirementAttendance(bytes32("close"), 0), 2);
    }

    function testUnsentClosureCanReleaseAfterSafeAndDuplicateNotificationPreservesRevision() public {
        (bytes32 first, bytes32 second) = _six();
        bytes32 digest=gateway.requestRetirement(first,bytes32("pending"),2,bytes32("strategy incident"), uint64(block.timestamp));
        adapter.safety(second,1,bytes32("first safety receipt"));
        uint64 revision=registry.closureRevision();
        adapter.safety(second,2,bytes32("later notification"));
        assertEq(registry.closureRevision(),revision);
        gateway.cancelUnrelayedRetirement(digest);
        assertEq(registry.reservedClosures(),0);
        assertEq(registry.activeVaultCount(),5);
    }

    function testSixthPoolOnAnotherChainCannotFinanceARetirement() public {
        (bytes32 first,) = _six();
        uint256 other = REMOTE + 1;
        bytes32 target;
        for (uint256 i=1; i<=5; ++i) {
            address vault = address(uint160(0x4200+i));
            target = keccak256(abi.encode(other, vault, bytes32(i)));
            vm.startPrank(address(gateway));
            registry.registerRemotePool(target, other, vault, bytes32(i), bytes32("approved model"));
            registry.markRemotePoolStarted(target);
            vm.stopPrank();
        }
        assertEq(registry.activeVaultCount(), 11);
        assertEq(registry.activePoolsOnChain(other), 5);
        vm.prank(address(gateway)); vm.expectRevert(LiquidHubVaultRegistry.ActivePoolFloor.selector);
        registry.reserveRemoteClosure(target, bytes32("different chain"));
        gateway.requestRetirement(first, bytes32("six to five"), 1, keccak256("security evidence"), uint64(block.timestamp));
        assertEq(registry.reservedRemoteOnChain(REMOTE), 1);
        assertEq(registry.reservedRemoteOnChain(other), 0);
    }

    function testFloorConservativeAcrossPendingRemoteClosures() public {
        (bytes32 first, bytes32 second) = _six();
        gateway.requestRetirement(first, bytes32("one"), 1, keccak256("security evidence"), uint64(block.timestamp));
        vm.expectRevert();
        gateway.requestRetirement(second, bytes32("two"), 1, keccak256("security evidence"), uint64(block.timestamp));
        assertEq(registry.reservedClosures(), 1);
    }

    function testLateActualRetirementAckReconcilesCountsWithoutNewPermit() public {
        (bytes32 first, bytes32 second) = _six();
        bytes32 digest = gateway.requestRetirement(first, bytes32("close"), 1, keccak256("security evidence"), uint64(block.timestamp));
        gateway.relayEnvelope(digest);
        uint64 executedAt = uint64(vm.getBlockTimestamp());
        adapter.safety(second, 1, bytes32("danger"));
        assertFalse(gateway.authorizationStillValid(digest));
        Gateway.Receipt memory r = Gateway.Receipt(3, address(0), bytes32(0), bytes32(0), executedAt, 1);
        adapter.deliver(digest, r);
        assertEq(registry.activeVaultCount(), 4);
        assertEq(registry.reservedClosures(), 0);
        r.status = 4;
        adapter.deliver(digest, r);
        vm.expectRevert();
        adapter.deliver(digest, r);
    }

    function testDecisionDeadlineRemoteOrderAndUnusedReservation() public {
        (bytes32 first,) = _six();
        uint64 eta = uint64(block.timestamp);
        vm.warp(eta + 7 days);
        vm.expectRevert(Gateway.InvalidEnvelope.selector);
        gateway.requestRetirement(first, bytes32("late"), 1, bytes32("evidence"), eta);
        assertEq(registry.reservedClosures(), 0);
        bytes32 digest = gateway.requestRetirement(first, bytes32("queued"), 1, bytes32("evidence"), eta + 7 days);
        assertEq(registry.reservedClosures(), 1);
        vm.warp(eta + 37 days);
        vm.expectRevert();
        gateway.relayEnvelope(digest);
        gateway.cancelUnrelayedRetirement(digest);
        assertEq(registry.reservedClosures(), 0);
    }

    function testDecisionDeadlineRemoteDispatchNeverResetsTheClock() public {
        (bytes32 first,) = _six();
        uint64 eta = uint64(block.timestamp);
        vm.warp(eta + 7 days - 1);
        bytes32 decision = bytes32("late relay");
        bytes32 digest = gateway.requestRetirement(first, decision, 1, bytes32("evidence"), eta);
        assertEq(gateway.getEnvelope(digest).expiresAt, eta + 30 days - 1);
        (bytes32 key, uint64 cutoff, bool sent, uint8 stage) = gateway.retirementProgress(decision);
        assertEq(key, digest);
        assertEq(cutoff, eta + 30 days);
        assertFalse(sent);
        assertEq(stage, 0);
        gateway.relayEnvelope(digest);
        vm.warp(eta + 30 days);
        assertFalse(gateway.authorizationStillValid(digest));
        assertEq(gateway.retirementAttendance(decision, 0), 2);
        vm.expectRevert();
        gateway.cancelUnrelayedRetirement(digest);
        Gateway.Receipt memory receipt = Gateway.Receipt(3, address(0), 0, 0, eta + 30 days, 1);
        vm.expectRevert();
        adapter.deliver(digest, receipt);
        receipt.createdAt -= 1;
        adapter.deliver(digest, receipt);
        assertEq(gateway.retirementAttendance(decision, 0), 2);
        assertEq(registry.reservedClosures(), 0);
    }

    function testRetirementAttendanceRequiresAuthenticatedEffectAndRespectsDeadline() public {
        (bytes32 first,) = _six();
        bytes32 decision = bytes32("attendance");
        bytes32 digest = gateway.requestRetirement(first, decision, 1, bytes32("evidence"), uint64(block.timestamp));
        uint64 deadline = uint64(block.timestamp + 7 days);
        assertEq(gateway.retirementAttendance(decision, deadline), 0);
        gateway.relayEnvelope(digest);
        assertEq(gateway.retirementAttendance(decision, deadline), 0);
        Gateway.Receipt memory receipt = Gateway.Receipt(3, address(0), 0, 0, uint64(block.timestamp), 1);
        vm.warp(deadline);
        assertEq(gateway.retirementAttendance(decision, deadline), 2);
        adapter.deliver(digest, receipt);
        assertEq(gateway.retirementAttendance(decision, deadline), 2);
        assertEq(gateway.retirementAttendance(decision, 0), 1);
        receipt.status = 4;
        adapter.deliver(digest, receipt);
        assertEq(gateway.retirementAttendance(decision, 0), 1);
    }

    function testOnlyGovernorCanRequestRetirementAndNoArbitraryCallPort() public {
        (bytes32 first,) = _six();
        vm.prank(address(0x123));
        vm.expectRevert();
        gateway.requestRetirement(first, bytes32("no"), 1, keccak256("security evidence"), uint64(block.timestamp));
        (bool ok,) =
            address(gateway).call(abi.encodeWithSignature("execute(address,bytes)", address(registry), bytes("")));
        assertFalse(ok);
    }

    function testReceiverRetirementInvalidatesPendingAndNewVersionDoesNotReviveIt() public {
        bytes32 id = _authorization(12);
        bytes32 digest = gateway.requestInstallation(id);
        vm.expectRevert();
        catalogue.retireChainReceiver(REMOTE);
        Gateway.Receipt memory r = _receipt(id, address(0x112), 0);
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        assertEq(uint8(catalogue.authorization(id).state), uint8(G.InstanceState.Invalidated));
        vm.expectRevert();
        adapter.deliver(digest, r);
        vm.expectRevert();
        next.deliver(digest, r);
        vm.expectRevert();
        catalogue.publishChainReceiver(REMOTE, address(adapter), address(adapter).codehash);
    }

    function testCanonicalReceiverMigrationPreservesPendingApprovalsAndUsesNewReceiverForNewDossiers() public {
        bytes32 preparedId=_authorization(10);
        bytes32 prepared=gateway.requestInstallation(preparedId);
        bytes32 waiting=_authorization(11);
        ReceivedAdapterFixture canonical=new ReceivedAdapterFixture(address(gateway),REMOTE);
        vm.prank(address(catalogue.admissionRegistry()));
        catalogue.publishChainReceiver(REMOTE,address(canonical),address(canonical).codehash);
        assertTrue(gateway.authorizationStillValid(prepared));
        bytes32 prior=gateway.requestInstallation(waiting);
        assertEq(gateway.receiverAtRequest(prior),address(adapter));
        bytes32 current=gateway.requestInstallation(_authorization(12));
        assertEq(gateway.receiverAtRequest(current),address(canonical));
        gateway.relayEnvelope(prior);
        assertTrue(gateway.dispatched(prior));
        vm.prank(address(0xBEEF));vm.expectRevert();catalogue.revokePredecessorReceiver(REMOTE);
        catalogue.revokePredecessorReceiver(REMOTE);
        assertFalse(gateway.authorizationStillValid(prepared));
        assertTrue(gateway.authorizationStillValid(current));
    }

    function testActivatedPoolKeepsItsProofAuthorityAfterReceiverRotation() public {
        bytes32 poolId = _activate(120);
        assertEq(gateway.currentObjectiveIncident(poolId, 1), bytes32("incident"));
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        next.setProofs(false);
        gateway.assertRetirementEvidence(poolId, 1, bytes32("incident"));
        assertEq(gateway.currentObjectiveIncident(poolId, 1), bytes32("incident"));
        next.setProofs(true);
        adapter.setProofs(false);
        vm.expectRevert(); gateway.assertRetirementEvidence(poolId, 1, bytes32("incident"));
        adapter.setProofs(true);
        vm.expectRevert(); next.safety(poolId, 1, bytes32("new receiver cannot attest"));
        adapter.safety(poolId, 1, bytes32("original receiver attests"));
        vm.etch(address(adapter), hex"00");
        vm.expectRevert(); gateway.assertRetirementEvidence(poolId, 1, bytes32("incident"));
    }

    function testSafeAndAdmittedReceiverCanRecoverRegisteredPoolOnlyWithFreshSourceProof() public {
        bytes32 poolId = _activate(122);
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId, hex"02");
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        vm.prank(address(0xBAD));
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId, hex"02");
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId, hex"01");
        bytes32 state = gateway.recoveryStateHash(poolId);
        next.anchorRecovery(poolId, state);
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId, hex"02");
        recoveryAuthority[REMOTE].anchorRecovery(poolId, state);
        adapter.safety(poolId, 1, bytes32("new source revision"));
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId, hex"02");
        recoveryAuthority[REMOTE].anchorRecovery(poolId, gateway.recoveryStateHash(poolId));
        gateway.recoverPoolReceiver(poolId, hex"02");
        assertEq(gateway.recoveredPoolReceiver(poolId), address(next));
        assertEq(gateway.recoveryEpoch(poolId), 1);
        vm.expectRevert(); adapter.safety(poolId, 2, bytes32("old adapter rejected"));
        next.safety(poolId, 2, bytes32("new adapter accepted"));
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId, hex"02");
    }

    function testRecoveryRebindsPendingRetirementAndPreventsOldReceipts() public {
        (bytes32 poolId,) = _six();
        bytes32 digest = gateway.requestRetirement(poolId, bytes32("cutover"), 1, bytes32("incident"), uint64(block.timestamp));
        gateway.relayEnvelope(digest);
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        recoveryAuthority[REMOTE].anchorRecovery(poolId, gateway.recoveryStateHash(poolId));
        gateway.recoverPoolReceiver(poolId, hex"02");
        Gateway.Receipt memory r = Gateway.Receipt(5, address(0), bytes32(0), bytes32(0),
            uint64(vm.getBlockTimestamp()), 1);
        vm.expectRevert(); adapter.deliver(digest, r);
        next.deliver(digest, r);
        assertEq(registry.remoteReservedClosures(), 0);
        assertEq(gateway.poolRetirementEnvelope(poolId), bytes32(0));
    }

    function testCompanyPoolRecoveryAlsoRequiresGovernanceAdmittedReceiver() public {
        uint256 chain = 10;
        ReceivedAdapterFixture old = new ReceivedAdapterFixture(address(gateway), chain);
        gateway.configureCompanyReceiver(chain, address(old));
        bytes32 poolId = gateway.registerCompanyRemotePool(chain, address(0xCAFE), MODEL,
            bytes32("installation"), hex"01");
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), chain);
        gateway.configureCompanyReceiver(chain, address(next));
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId, hex"02");
        catalogue.publishChainReceiver(chain, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(chain, address(next), address(next).codehash));
        recoveryAuthority[chain].anchorRecovery(poolId, gateway.recoveryStateHash(poolId));
        gateway.recoverPoolReceiver(poolId, hex"02");
        vm.expectRevert(); old.companyStarted(poolId);
        next.companyStarted(poolId);
        assertEq(registry.activeVaultCount(), 1);
    }

    function testRecoveryProofCannotFollowAnotherReplacementOrChangedAuthority() public {
        bytes32 poolId = _activate(291);
        ReceivedAdapterFixture first = new ReceivedAdapterFixture(address(gateway),REMOTE);
        catalogue.publishChainReceiver(REMOTE,address(first),address(first).codehash);
        bytes32 state=gateway.recoveryStateHash(poolId);
        recoveryAuthority[REMOTE].anchorRecovery(poolId,state);
        ReceivedAdapterFixture second = new ReceivedAdapterFixture(address(gateway),REMOTE);
        catalogue.publishChainReceiver(REMOTE,address(second),address(second).codehash);
        assertNotEq(state,gateway.recoveryStateHash(poolId));
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId,hex"02");
        recoveryAuthority[REMOTE].anchorRecovery(poolId,gateway.recoveryStateHash(poolId));
        recoveryAuthority[REMOTE].setBindings(address(gateway),10);
        vm.expectRevert(); gateway.recoverPoolReceiver(poolId,hex"02");
    }

    function testManualChainRequiresIndependentImmutableAnchorBeforeFirstPool() public {
        uint256 chain=137;
        ReceivedAdapterFixture receiver=new ReceivedAdapterFixture(address(gateway),chain);
        gateway.configureCompanyReceiver(chain,address(receiver));
        vm.expectRevert(); gateway.registerCompanyRemotePool(chain,address(0xCAFE),MODEL,bytes32("installation"),hex"01");
        ReceivedAdapterFixture authority=new ReceivedAdapterFixture(address(gateway),chain);
        address admissions=address(catalogue.admissionRegistry());
        vm.prank(address(0xBAD)); vm.expectRevert();
        GovernanceAdmissionRegistry(admissions).registerRecoveryAuthority(chain,address(authority),address(authority).codehash);
        vm.expectRevert(); GovernanceAdmissionRegistry(admissions).registerRecoveryAuthority(chain,address(authority),bytes32("wrong runtime"));
        GovernanceAdmissionRegistry(admissions).registerRecoveryAuthority(chain,address(authority),address(authority).codehash);
        vm.expectRevert(); GovernanceAdmissionRegistry(admissions).registerRecoveryAuthority(chain,address(receiver),address(receiver).codehash);
        gateway.registerCompanyRemotePool(chain,address(0xCAFE),MODEL,bytes32("installation"),hex"01");
        gateway.configureCompanyReceiver(chain,address(authority));
        vm.expectRevert(); gateway.registerCompanyRemotePool(chain,address(0xBEEF),MODEL,bytes32("other"),hex"01");
    }

    function testDispatchedInstallationCanRecoverBeforeCreateAndPinsNewReceiverAtActivation() public {
        (bytes32 id, bytes32 digest) = _request(194);
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        vm.expectRevert(); gateway.recoverInstallationReceiver(id, hex"02");
        bytes32 state = gateway.installationRecoveryStateHash(id);
        next.anchorInstallationRecovery(digest, state);
        vm.expectRevert(); gateway.recoverInstallationReceiver(id, hex"02");
        recoveryAuthority[REMOTE].anchorInstallationRecovery(digest, state);
        vm.prank(address(0xBAD));
        vm.expectRevert(); gateway.recoverInstallationReceiver(id, hex"02");
        gateway.recoverInstallationReceiver(id, hex"02");
        assertEq(gateway.installationRecoveryEpoch(digest), 1);
        address vault = address(0xA194);
        Gateway.Receipt memory receipt = _receipt(id, vault, 0);
        vm.expectRevert(); adapter.deliver(digest, receipt);
        next.deliver(digest, receipt);
        receipt.status = 1;
        next.deliver(digest, receipt);
        bytes32 poolId = gateway.canonicalPoolId(REMOTE, vault, id);
        assertEq(gateway.recoveredPoolReceiver(poolId), address(next));
        receipt.status = 2;
        vm.expectRevert(); adapter.deliver(digest, receipt);
        next.deliver(digest, receipt);
        assertEq(registry.remotePoolChain(poolId), REMOTE);
    }

    function testDispatchedInstallationRecoveryBindsCreatedSuiteAndRejectsStaleProof() public {
        (bytes32 id, bytes32 digest) = _request(195);
        address vault = address(0xA195);
        Gateway.Receipt memory receipt = _receipt(id, vault, 0);
        adapter.deliver(digest, receipt);
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        bytes32 state = gateway.installationRecoveryStateHash(id);
        next.anchorInstallationRecovery(digest, state);
        vm.expectRevert(); gateway.recoverInstallationReceiver(id, hex"02");
        recoveryAuthority[REMOTE].anchorInstallationRecovery(digest, state);
        vm.expectRevert(); gateway.recoverInstallationReceiver(id, hex"01");
        gateway.recoverInstallationReceiver(id, hex"02");
        vm.expectRevert(); gateway.recoverInstallationReceiver(id, hex"02");
        receipt.status = 1;
        vm.expectRevert(); adapter.deliver(digest, receipt);
        next.deliver(digest, receipt);
        assertEq(gateway.recoveredPoolReceiver(gateway.canonicalPoolId(REMOTE, vault, id)), address(next));
    }

    function testRetirementOpenedAfterRotationStillUsesThePoolsOriginalReceiver() public {
        (bytes32 first,) = _six();
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        bytes32 digest = gateway.requestRetirement(first, bytes32("after rotation"), 1, bytes32("incident"), uint64(block.timestamp));
        assertEq(gateway.receiverAtRequest(digest), address(adapter));
        gateway.relayEnvelope(digest);
        assertEq(next.dispatches(), 0);
        Gateway.Receipt memory r = Gateway.Receipt(
            5, address(0), bytes32(0), bytes32(0), uint64(vm.getBlockTimestamp()), 1
        );
        vm.expectRevert(); next.deliver(digest, r);
        adapter.deliver(digest, r);
        assertEq(registry.remoteReservedClosures(), 0);
    }

    function testFinalAckAfterTransportReplacementRequiresOriginalReceivedProof() public {
        (bytes32 first,) = _six();
        bytes32 digest = gateway.requestRetirement(first, bytes32("oldtransport"), 1, keccak256("security evidence"), uint64(block.timestamp));
        gateway.relayEnvelope(digest);
        vm.expectRevert();
        catalogue.retireChainReceiver(REMOTE);
        assertTrue(registry.remoteClosureCommitted(first));
        Gateway.Receipt memory r =
            Gateway.Receipt(5, address(0), bytes32(0), bytes32(0), uint64(vm.getBlockTimestamp()), 1);
        ReceivedAdapterFixture next = new ReceivedAdapterFixture(address(gateway), REMOTE);
        catalogue.publishChainReceiver(REMOTE, address(next), address(next).codehash);
        _action(G.Action.AdmitChainReceiver, abi.encode(REMOTE, address(next), address(next).codehash));
        uint256 oldDispatches = adapter.dispatches();
        gateway.relayEnvelope(digest);
        assertEq(adapter.dispatches(), oldDispatches + 1);
        assertEq(next.dispatches(), 0);
        vm.expectRevert(); next.deliver(digest, r);
        adapter.deliver(digest, r);
        assertEq(registry.remoteReservedClosures(), 0);
        assertEq(gateway.receiverAtRequest(digest), address(adapter));
    }

    function testRepeatedRemoteSafetyCannotLeaveAnOrphanFinancialPause() public {
        bytes32 first = _activate(90);
        adapter.safety(first, 1, bytes32("first-danger"));
        assertTrue(registry.noInvestableSources());
        assertEq(registry.sourceAvailabilityCount(), 1);
        (uint64 closed, uint64 reopened) = registry.sourceAvailabilityPeriods(0);
        assertEq(reopened, 0);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        adapter.safety(first, 2, bytes32("updated-danger"));
        assertEq(registry.sourceAvailabilityCount(), 1);
        (uint64 sameClosed,) = registry.sourceAvailabilityPeriods(0);
        assertEq(closed, sameClosed);
        _activate(91);
        assertFalse(registry.noInvestableSources());
        (, reopened) = registry.sourceAvailabilityPeriods(0);
        assertEq(reopened, vm.getBlockTimestamp());
        adapter.safety(first, 3, bytes32("same-retiring-pool"));
        assertEq(registry.sourceAvailabilityCount(), 1);
        assertFalse(registry.noInvestableSources());
    }

    function testRetiredReceiverAndCodeMutationCannotRelayOldPermissions() public {
        (bytes32 id, bytes32 digest) = _request(95);
        vm.etch(address(adapter), hex"00");
        (address received,) = catalogue.receivedChainReceiver(REMOTE);
        assertEq(received, address(0));
        vm.expectRevert();
        gateway.relayEnvelope(digest);
        Gateway.Receipt memory r = _receipt(id, address(0x195), 0);
        vm.prank(address(adapter));
        vm.expectRevert();
        gateway.deliverReceipt(digest, r, hex"01");
        assertEq(uint8(catalogue.authorization(id).state), uint8(G.InstanceState.Invalidated));
    }
}

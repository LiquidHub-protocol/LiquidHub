// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceFixture} from "./Governance.t.sol";
import {GovernanceAdmissionRegistry, IRemoteNetworkAdmissions} from "../src/GovernanceAdmissionRegistry.sol";
import {GovernanceTypes as G} from "../src/GovernanceTypes.sol";
import {CanonicalFinalityStore} from "../src/multichain/CanonicalFinalityStore.sol";
import {FinalizedStateProofVerifier} from "../src/FinalizedStateProofVerifier.sol";
import {RollupStateOracle} from "../src/multichain/RollupStateOracle.sol";
import {ReceivedFinalityClientBoundary} from "./multichain/FinalityTransport.t.sol";
import {GovernanceBallotLib} from "../src/GovernanceBallotLib.sol";

contract MutableFinalityClient {
    CanonicalFinalityStore public immutable rootStore;
    uint256 public immutable sourceChainId;
    bytes32 public immutable configuredNetwork;
    bytes32 public constant interfaceVersion = keccak256("LIQUIDHUB_FINALITY_PROOF_CLIENT_V1");
    uint8 public mode;
    error UnknownClientState();

    constructor(CanonicalFinalityStore store, uint256 chain, bytes32 network) {
        rootStore = store;
        sourceChainId = chain;
        configuredNetwork = network;
    }

    function sourceNetwork() external view returns (bytes32) {
        if (mode == 2) revert UnknownClientState();
        if (mode == 3) revert CanonicalFinalityStore.InvalidRoot();
        if (mode == 4) {
            assembly ("memory-safe") { return(0, 65536) }
        }
        if (mode == 5) {
            assembly ("memory-safe") {
                for { let i := 0 } lt(i, 1000000) { i := add(i, 1) } { pop(i) }
            }
        }
        return mode == 1 ? bytes32(0) : configuredNetwork;
    }

    function setMode(uint8 next) external { mode = next; }
}

/// @dev Only the unrelated network-package module is a getter boundary. The
/// real Registry, Governor, 100-seat double majority, review/timelock and Store
/// execute action19. This fixture is not an arbitrary-consensus implementation.
contract FinalityAdmissionModuleBoundary {
    address public immutable finalityStore;
    address public immutable verifier;
    address private immutable admissions;
    bytes32 public installedPolicy;
    bool public policyUnavailable;
    error InvalidPublication();

    struct Policy {
        uint256 chain;
        bytes32 network;
        address router;
        bytes32 homePolicy;
        address provider;
        address pool;
        bytes32 routing;
        RollupStateOracle.Source consensus;
    }

    constructor(address store, address proof, address admissions_) {
        finalityStore = store;
        verifier = proof;
        admissions = admissions_;
    }

    function assertNetworkPolicy(bytes calldata data) public view {
        if (policyUnavailable) revert InvalidPublication();
        require(data.length == 384);
        Policy memory p = abi.decode(data, (Policy));
        require(
            p.chain == 999 && p.network == keccak256("new canonical consensus domain") && p.router != address(0)
                && p.homePolicy != 0 && p.consensus.chain == 0
        );
    }

    function setPolicyUnavailable(bool unavailable) external { policyUnavailable = unavailable; }

    function installNetworkPolicy(bytes calldata data) external {
        require(msg.sender == admissions);
        assertNetworkPolicy(data);
        installedPolicy = keccak256(data);
    }
}

contract GovernanceFinalityAdmissionTest is GovernanceFixture {
    GovernanceAdmissionRegistry private admissions;
    CanonicalFinalityStore private store;
    FinalizedStateProofVerifier private verifier;
    bytes32 private constant NETWORK = keccak256("new canonical consensus domain");
    bytes32 private constant VERSION = keccak256("LIQUIDHUB_FINALITY_PROOF_CLIENT_V1");

    function _configureCatalogueExtensions() internal override {
        admissions = catalogue.admissionRegistry();
        store = new CanonicalFinalityStore(address(this), address(0xE1), address(this));
        store.configureAdmissions(address(admissions));
        verifier = new FinalizedStateProofVerifier(store);
        bytes32[] memory roots = new bytes32[](1);
        roots[0] = keccak256("received constructors");
        bytes32[] memory versions = new bytes32[](1);
        versions[0] = address(verifier).codehash;
        bytes32[] memory venues = new bytes32[](1);
        venues[0] = keccak256("received V3 venue");
        admissions.configure(roots, versions, address(this), venues, keccak256("received USD feeds"), bytes32(0));
        admissions.configureNetworkAdmissions(
            IRemoteNetworkAdmissions(
                address(new FinalityAdmissionModuleBoundary(address(store), address(verifier), address(admissions)))
            )
        );
        vm.etch(founder, hex"00");
        vm.mockCall(address(bounty), abi.encodeWithSignature("configurationSealed()"), abi.encode(true));
        vm.mockCall(address(bounty), abi.encodeWithSignature("company()"), abi.encode(founder));
        vm.mockCall(address(bounty), abi.encodeWithSignature("rescueSafe()"), abi.encode(founder));
        vm.prank(founder);
        admissions.registerChainSafe(
            block.chainid, founder, address(bounty), keccak256("home canonical domain"), address(0)
        );
        vm.prank(founder);
        admissions.registerChainSafe(999, founder, address(bounty), NETWORK, address(verifier));
        admissions.seal();
    }

    function _client(uint256 chain, bytes32 network) private returns (ReceivedFinalityClientBoundary) {
        return new ReceivedFinalityClientBoundary(store, chain, network, keccak256("verified fixture claims"));
    }

    function testFounderCannotIrreversiblyPinRevocableOpPolicyForFutureChain() public {
        RollupStateOracle.Source memory op = RollupStateOracle.Source(
            999, NETWORK, 1, address(this), address(this).codehash
        );
        vm.prank(founder);
        vm.expectRevert(GovernanceAdmissionRegistry.Unauthorized.selector);
        admissions.registerChainConsensus(op);
        assertEq(store.policyIndex(999), 0);
    }

    function testUnregisteredChainCannotBindConsensusEvenWithZeroNetwork() public {
        RollupStateOracle.Source memory unknown = RollupStateOracle.Source(
            1000, bytes32(0), 2, address(this), address(this).codehash
        );
        vm.prank(founder);
        vm.expectRevert();
        admissions.registerChainConsensus(unknown);
        assertEq(store.policyIndex(1000), 0);
        unknown.network = NETWORK;
        vm.prank(founder);
        vm.expectRevert(GovernanceAdmissionRegistry.Unauthorized.selector);
        admissions.registerChainConsensus(unknown);
        assertEq(store.policyIndex(1000), 0);
    }

    function testUnpinnedClientCannotPassPublicationOrWriteRoots() public {
        ReceivedFinalityClientBoundary client = _client(999, NETWORK);
        bytes memory data = abi.encode(uint256(999), NETWORK, address(client), address(client).codehash,
            VERSION);
        vm.expectRevert(CanonicalFinalityStore.InvalidPublication.selector);
        admissions.assertPublication(G.Action.AdmitFinalityVerifier, data);
        vm.prank(address(client));
        vm.expectRevert(CanonicalFinalityStore.Unauthorized.selector);
        store.acceptVerifiedRoot(999, NETWORK, bytes32("block"), bytes32("root"), uint64(block.timestamp), false);
        vm.prank(alice);
        vm.expectRevert();
        store.pinVerifierPolicy(999, NETWORK, address(client), address(client).codehash,
            VERSION);
        vm.prank(founder);
        store.pinVerifierPolicy(999, NETWORK, address(client), address(client).codehash,
            VERSION);
        vm.prank(founder);
        vm.expectRevert();
        store.pinVerifierPolicy(999, NETWORK, address(client), address(client).codehash,
            VERSION);
        admissions.assertPublication(G.Action.AdmitFinalityVerifier, data);
    }

    function testActualSensitiveVoteAdmitsOnlyNewConsensusClientAfterReviewAndTimelock() public {
        ReceivedFinalityClientBoundary client = _client(999, NETWORK);
        vm.prank(founder);
        store.pinVerifierPolicy(999, NETWORK, address(client), address(client).codehash,
            VERSION);
        bytes memory data = abi.encode(
            uint256(999), NETWORK, address(client), address(client).codehash, VERSION
        );
        bytes32 candidate = admissions.publish(G.Action.AdmitFinalityVerifier, data);
        vm.expectRevert();
        catalogue.validateAction(G.Action.AdmitFinalityVerifier, abi.encode(candidate));
        _advance(7 days - 1);
        vm.expectRevert();
        catalogue.validateAction(G.Action.AdmitFinalityVerifier, abi.encode(candidate));
        _advance(1);
        catalogue.validateAction(G.Action.AdmitFinalityVerifier, abi.encode(candidate));
        bytes32 constitution = admissions.constitution();
        address originalFounder = gov.founder();
        uint256 id = _technical(G.Action.AdmitFinalityVerifier, abi.encode(candidate));
        assertEq(gov.proposal(id).end - gov.proposal(id).start, 7 days);
        _yes(id);
        _finalize(id);
        vm.expectRevert();
        gov.execute(id);
        _advance(48 hours);
        gov.execute(id);
        (address accepted, bytes32 hash, bytes32 network) = store.clients(999);
        assertEq(accepted, address(client));
        assertEq(hash, address(client).codehash);
        assertEq(network, NETWORK);
        assertTrue(admissions.consumed(candidate));
        assertEq(store.policyCount(), 1);
        assertEq(gov.founder(), originalFounder);
        assertEq(admissions.founder(), founder);
        assertEq(admissions.constitution(), constitution);
        (address safe, address treasury,,,) = admissions.chains(999);
        assertEq(safe, founder);
        assertEq(treasury, address(bounty));
        vm.expectRevert();
        admissions.assertPublication(G.Action.AdmitFinalityVerifier, data);
        ReceivedFinalityClientBoundary replacement = _client(999, NETWORK);
        bytes32 version = VERSION;
        vm.expectRevert();
        admissions.assertPublication(
            G.Action.AdmitFinalityVerifier,
            abi.encode(uint256(999), NETWORK, address(replacement), address(replacement).codehash, version)
        );
    }

    function testClientVoteCannotAdmitHomeChainUnregisteredChainWrongIdentityOrWrongCode() public {
        ReceivedFinalityClientBoundary client = _client(999, NETWORK);
        vm.prank(founder);
        store.pinVerifierPolicy(999, NETWORK, address(client), address(client).codehash,
            VERSION);
        bytes32 version = VERSION;
        for (uint256 i; i < 5; ++i) {
            uint256 chain = i == 0 ? block.chainid : i == 1 ? 1000 : 999;
            bytes32 network = i == 2 ? bytes32("another network") : NETWORK;
            vm.expectRevert();
            admissions.assertPublication(
                G.Action.AdmitFinalityVerifier,
                abi.encode(
                    chain,
                    network,
                    address(client),
                    i == 3 ? bytes32("other code") : address(client).codehash,
                    i == 4 ? bytes32("other interface") : version
                )
            );
        }
        vm.prank(alice);
        vm.expectRevert();
        store.installVerifierPolicy(999, NETWORK, address(client), address(client).codehash, version);
        vm.prank(address(gov));
        vm.expectRevert();
        store.installVerifierPolicy(999, NETWORK, address(client), address(client).codehash, version);
    }

    function testNetworkResourcePolicyUsesASeparateSensitiveVoteWithoutRootOrFounderSubstitution() public {
        RollupStateOracle.Source memory source_ =
            RollupStateOracle.Source(999, NETWORK, 1, address(this), address(this).codehash);
        vm.prank(address(admissions));
        store.installPolicy(source_);
        RollupStateOracle.Source memory empty;
        bytes memory data = abi.encode(
            uint256(999),
            NETWORK,
            address(0xCC1),
            keccak256("fixed home policy"),
            address(0),
            address(0),
            keccak256("new permitted resources"),
            empty
        );
        bytes32 candidate = admissions.publish(G.Action.AdmitNetworkPolicy, data);
        vm.expectRevert();
        catalogue.validateAction(G.Action.AdmitNetworkPolicy, abi.encode(candidate));
        _advance(7 days);
        uint256 id = _technical(G.Action.AdmitNetworkPolicy, abi.encode(candidate));
        assertEq(gov.proposal(id).end - gov.proposal(id).start, 7 days);
        _yes(id);
        _finalize(id);
        vm.expectRevert();
        gov.execute(id);
        _advance(48 hours);
        gov.execute(id);
        FinalityAdmissionModuleBoundary module_ =
            FinalityAdmissionModuleBoundary(address(admissions.networkAdmissions()));
        assertEq(module_.installedPolicy(), keccak256(data));
        assertEq(store.policyCount(), 1);
        assertEq(store.policies(999, NETWORK), keccak256(abi.encode(source_)));
        assertEq(admissions.founder(), founder);
        (address safe, address treasury,,,) = admissions.chains(999);
        assertEq(safe, founder);
        assertEq(treasury, address(bounty));
        vm.expectRevert();
        module_.installNetworkPolicy(data);
    }

    function _mutableCandidate(MutableFinalityClient client) private returns (bytes32) {
        vm.prank(founder);
        store.pinVerifierPolicy(999, NETWORK, address(client), address(client).codehash,
            VERSION);
        return admissions.publish(
            G.Action.AdmitFinalityVerifier,
            abi.encode(uint256(999), NETWORK, address(client), address(client).codehash, VERSION)
        );
    }

    function _queueCandidate(bytes32 candidate) private returns (uint256 stuck, uint256 later) {
        _ensureBindingPopulation();
        _advance(7 days);
        stuck = _fixturePrerequisite(bob,G.Action.AdmitFinalityVerifier,abi.encode(candidate),keccak256("client dossier"));
        _advance(48 hours);
        vm.prank(alice);
        later = gov.propose(G.Action.Orientation, abi.encode(bytes32("ordinary proposal")), bytes32("ordinary dossier"));
        vm.prank(bob);
        gov.support(later);
        assertEq(gov.readyCount(), 2);
    }

    function testStaleFinalityCandidateCanBeInvalidatedAndNextBallotOpens() public {
        MutableFinalityClient client = new MutableFinalityClient(store, 999, NETWORK);
        (uint256 stuck, uint256 later) = _queueCandidate(_mutableCandidate(client));
        client.setMode(1);
        assertEq(gov.openNextTechnical(), 0);
        assertEq(gov.readyCount(), 2);
        gov.invalidateProposal(stuck);
        assertEq(gov.readyCount(), 1);
        assertEq(_openReady(), later);
        assertGt(gov.proposal(later).start, 0);
    }

    function testUnknownClientFailureDefersWithoutCancellingOrBlockingNextBallot() public {
        MutableFinalityClient client = new MutableFinalityClient(store, 999, NETWORK);
        (uint256 stuck, uint256 later) = _queueCandidate(_mutableCandidate(client));
        client.setMode(2);
        // Diagnose the unavailability at its source: the candidate client
        // fails before any objective policy rejection can be established.
        vm.expectRevert(MutableFinalityClient.UnknownClientState.selector);
        client.sourceNetwork();
        bytes32 interfaceVersion = VERSION;
        vm.expectRevert(CanonicalFinalityStore.ClientUnavailable.selector);
        store.assertVerifierPolicy(
            999, NETWORK, address(client), address(client).codehash, interfaceVersion
        );
        vm.expectRevert(GovernanceBallotLib.ValidationUnavailable.selector);
        gov.invalidateProposal(stuck);
        assertEq(gov.openNextTechnical(), 0);
        assertEq(gov.readyCount(), 2);
        assertEq(_openReady(), later);
        assertGt(gov.proposal(later).start, 0);
        assertEq(gov.proposal(stuck).start, 0);
        client.setMode(0);
        assertEq(_openReady(), stuck);
        assertGt(gov.proposal(stuck).start, 0);
    }

    function testForgedObjectiveErrorAndLargeOrExpensiveGetterCannotCancelBallot() public {
        MutableFinalityClient client = new MutableFinalityClient(store, 999, NETWORK);
        (uint256 stuck, uint256 later) = _queueCandidate(_mutableCandidate(client));
        bytes32 codeHash = address(client).codehash;
        bytes32 version = VERSION;
        for (uint8 mode = 3; mode <= 5; ++mode) {
            client.setMode(mode);
            vm.expectRevert(CanonicalFinalityStore.ClientUnavailable.selector);
            store.assertVerifierPolicy(999, NETWORK, address(client), codeHash, version);
            vm.expectRevert(GovernanceBallotLib.ValidationUnavailable.selector);
            gov.invalidateProposal(stuck);
        }
        assertEq(gov.openNextTechnical(), 0);
        assertEq(_openReady(), later);
        assertGt(gov.proposal(later).start, 0);
    }

    function testInvalidCandidateAfterSnapshotPreparationDoesNotReenterOrBlockFifo() public {
        MutableFinalityClient client = new MutableFinalityClient(store, 999, NETWORK);
        (uint256 stuck, uint256 later) = _queueCandidate(_mutableCandidate(client));
        assertEq(gov.openNextTechnical(), stuck);
        assertEq(gov.proposal(stuck).start, 0);
        assertGt(gov.proposalSnapshots(stuck), 0);
        client.setMode(1);
        gov.processElectorate(stuck, 64);
        assertEq(gov.proposal(stuck).start, 0);
        assertEq(gov.readyCount(), 1);
        assertEq(_openReady(), later);
        client.setMode(0);
        for (uint256 i; gov.proposal(stuck).start == 0 && i < 40; ++i) gov.processElectorate(stuck, 32);
        assertGt(gov.proposal(stuck).start, 0);
    }

    function testMissingFinancialReferenceDefersOnlyBindingBallot() public {
        _checkUnavailableFinancialReference(false);
    }

    function testUnreadableFinancialReferenceDefersOnlyBindingBallot() public {
        _checkUnavailableFinancialReference(true);
    }

    function testDeferredFirstPageCanResumeWithOneSeatAndKeepItsCapitalQuorum() public {
        MutableFinalityClient client = new MutableFinalityClient(store, 999, NETWORK);
        (uint256 binding, uint256 advisory) = _queueCandidate(_mutableCandidate(client));
        vm.mockCallRevert(address(gov.electorateSnapshots()),
            abi.encodeWithSignature("prepare(uint256,uint256,bool,bool,uint256)", 0, 64, true, false, gov.memberSeat(bob)),
            bytes("first page unavailable"));
        assertEq(gov.openNextTechnical(), 0);
        assertEq(_openReady(), advisory);
        assertEq(gov.openNextTechnical(), binding);
        uint256 snapshotId = gov.proposalSnapshots(binding);
        assertEq(gov.electorateSnapshots().snapshot(snapshotId).cursor, 1);
        assertEq(gov.proposal(binding).start, 0);
        while (gov.proposal(binding).start == 0) gov.processElectorate(binding, 32);
        _assertBindingElectorate(binding);
    }

    function _checkUnavailableFinancialReference(bool unreadable) private {
        MutableFinalityClient client = new MutableFinalityClient(store, 999, NETWORK);
        (uint256 binding, uint256 advisory) = _queueCandidate(_mutableCandidate(client));
        bytes memory getter = abi.encodeWithSignature("snapshotTime()");
        bytes memory revisionGetter = abi.encodeWithSignature("votingRevision()");
        if (unreadable) {
            vm.mockCallRevert(address(journal), getter, bytes("no finality reference"));
            vm.mockCallRevert(address(journal), revisionGetter, bytes("no capital revision"));
        } else vm.mockCall(address(journal), getter, abi.encode(uint64(0)));

        uint256 snapshotsBefore = gov.electorateSnapshots().snapshotCount();
        assertEq(gov.openNextTechnical(), 0);
        assertEq(gov.readyCount(), 2);
        assertEq(gov.electorateSnapshots().snapshotCount(), snapshotsBefore);
        assertEq(gov.proposalSnapshots(binding), 0);
        assertEq(gov.proposal(binding).order, 0);
        assertEq(_openReady(), advisory);
        assertGt(gov.proposal(advisory).start, 0);
        assertEq(gov.openNextTechnical(), 0);
        assertEq(gov.readyCount(), 1);

        vm.mockCall(address(journal), getter, abi.encode(uint64(block.timestamp)));
        if (unreadable) vm.mockCall(address(journal), revisionGetter, abi.encode(journal.nativeVotingRevision()));
        assertEq(_openReady(), binding);
        assertGt(gov.proposal(binding).start, 0);
        _assertBindingElectorate(binding);
        assertEq(gov.readyCount(), 0);
    }

    function _assertBindingElectorate(uint256 binding) private view {
        uint256 recused = gov.memberSeat(bob);
        assertGt(recused, 0);
        assertEq(gov.proposal(binding).recusedSeat, recused);
        uint256 snapshotId = gov.proposalSnapshots(binding);
        assertEq(gov.electorateSnapshots().snapshot(snapshotId).seats, 100);
        assertFalse(gov.electorateSnapshots().eligibleSeat(snapshotId, recused));
        assertEq(gov.proposal(binding).electorate, 99);
        assertEq(gov.proposal(binding).quorum, 60);
    }

    function testInsufficientFinalValidationGasCannotCommitACompletedSnapshot() public {
        _ensureBindingPopulation();
        vm.prank(alice);
        uint256 pending = gov.propose(G.Action.Orientation, abi.encode(bytes32("gas regression")), bytes32("gas dossier"));
        vm.prank(bob);
        gov.support(pending);
        assertEq(gov.openNextTechnical(), pending);
        uint256 initialSnapshot = gov.proposalSnapshots(pending);
        assertEq(gov.proposal(pending).start, 0);
        gov.processElectorate(pending, 64);
        gov.processElectorate(pending, 64);
        (bool ok, bytes memory reason) = address(gov).call{gas: 8_300_000}(
            abi.encodeCall(gov.processElectorate, (pending, 64))
        );
        assertFalse(ok);
        assertEq(bytes4(reason), GovernanceBallotLib.ValidationUnavailable.selector);
        assertEq(gov.proposalSnapshots(pending), initialSnapshot);
        assertEq(gov.proposal(pending).start, 0);
        gov.processElectorate(pending, 64);
        assertGt(gov.proposal(pending).start, 0);
        assertEq(gov.proposalSnapshots(pending), initialSnapshot);
    }

    function testVoteCannotSelectAnUnpinnedCompetingVerifier() public {
        ReceivedFinalityClientBoundary first = _client(999, NETWORK);
        ReceivedFinalityClientBoundary second = _client(999, NETWORK);
        vm.prank(founder);
        store.pinVerifierPolicy(999, NETWORK, address(first), address(first).codehash,
            VERSION);
        bytes32 firstCandidate = admissions.publish(G.Action.AdmitFinalityVerifier,
            abi.encode(uint256(999), NETWORK, address(first), address(first).codehash, VERSION));
        bytes32 secondCandidate = admissions.publish(G.Action.AdmitFinalityVerifier,
            abi.encode(uint256(999), NETWORK, address(second), address(second).codehash, VERSION));
        _advance(7 days);
        vm.expectRevert();
        catalogue.validateAction(G.Action.AdmitFinalityVerifier, abi.encode(secondCandidate));
        uint256 adopted = _technical(G.Action.AdmitFinalityVerifier, abi.encode(firstCandidate));
        _yes(adopted);
        _finalize(adopted);
        _advance(48 hours);
        gov.execute(adopted);
        (address accepted,,) = store.clients(999);
        assertEq(accepted, address(first));
    }

    function testStaleNetworkPolicyCanBeInvalidatedWithoutChangingUnknownErrorRule() public {
        RollupStateOracle.Source memory empty;
        bytes memory data = abi.encode(
            uint256(999), NETWORK, address(0xCC1), keccak256("fixed home policy"),
            address(0), address(0), keccak256("new permitted resources"), empty
        );
        bytes32 candidate = admissions.publish(G.Action.AdmitNetworkPolicy, data);
        _advance(7 days);
        uint256 queued = _fixturePrerequisite(bob,G.Action.AdmitNetworkPolicy,abi.encode(candidate),bytes32("network dossier"));
        FinalityAdmissionModuleBoundary(address(admissions.networkAdmissions())).setPolicyUnavailable(true);
        gov.invalidateProposal(queued);
        assertEq(gov.readyCount(), 0);
    }
}

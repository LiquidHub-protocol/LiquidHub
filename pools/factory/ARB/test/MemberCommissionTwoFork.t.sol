// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceCapitalSnapshots} from "liquidhub-governance/GovernanceCapitalSnapshots.sol";
import {SecondDexFixture} from "./NativeSecondDex.t.sol";
import {StandardVault} from "./NativeFactoryFixture.sol";
import {VotedCommissionBaseFixture as Base} from "./VotedCommissionBaseFixture.sol";
import {CommissionForkRoots, CommissionForkProofs as P} from "./CommissionForkProofs.sol";
import {PoolExternalAddressReview} from "liquidhub-governance/PoolExternalAddressReview.sol";
import {PoolAuthorTerms} from "liquidhub-governance/PoolAuthorTerms.sol";
import {LiquidHubVaultRegistry as Registry} from "registry/LiquidHubVaultRegistry.sol";
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";
import {FactoryTypes as F, IPoolSuiteValidator} from "../src/FactoryTypes.sol";
import {Vm} from "forge-std/Vm.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {GovernanceChainGateway as Gateway} from "liquidhub-governance/GovernanceChainGateway.sol";
import {
    GovernanceCommandJournal as Commands,
    ICommandCatalogue
} from "liquidhub-governance/multichain/GovernanceCommandJournal.sol";
import {
    GovernanceCheckpointJournal as Checkpoints
} from "liquidhub-governance/multichain/GovernanceCheckpointJournal.sol";
import {GovernanceCrossChainTypes as C} from "liquidhub-governance/multichain/GovernanceCrossChainTypes.sol";
import {RemoteNetworkTypes as N} from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {
    GovernanceProofChainReceiver as Receiver
} from "liquidhub-governance/multichain/GovernanceProofChainReceiver.sol";
import {FinalizedStateProofVerifier as V} from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {CanonicalFinalityStore} from "liquidhub-governance/multichain/CanonicalFinalityStore.sol";
import {
    GovernanceAdmissionRegistry as Admissions,
    IRemoteNetworkAdmissions
} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {GovernanceCapitalSnapshots as Capital} from "liquidhub-governance/GovernanceCapitalSnapshots.sol";
import {TechnicalGovernance} from "liquidhub-governance/TechnicalGovernance.sol";
import {CompanyRemoteFamilyPolicy} from "../src/remote/CompanyRemoteFamilyPolicy.sol";
import {GovernanceNetworkPolicyBook as Policies} from "../src/remote/GovernanceNetworkPolicyBook.sol";
import {RemoteMirrorDeployer} from "../src/remote/GovernanceNetworkAdmissions.sol";

/// A pre-admitted Base chain and DEX are the starting state. All subsequent
/// pool-specific votes, author evidence, installation, swaps and payments are real local executions.
contract MemberCommissionTwoForkTest is SecondDexFixture {
    uint16 private constant RATE = 1750;
    // Actual Base header timestamps are eleven days and twenty seconds apart.
    // Historical headers, including Base’s transition to shorter block intervals.
    uint256 private constant BASE_ADDRESS_REVIEW_BLOCK = 52_350_022;
    uint256 private constant NATIVE_AFTER_BASE_BLOCK = 522_481_448;
    uint256 private constant BASE_AFTER_NATIVE_BLOCK = 51_226_822;
    uint256 private constant BASE_OPENING_BLOCK = 53_214_022;
    uint256 private constant BASE_EXECUTION_BLOCK = 54_887_180;
    bytes32 private constant HOME_DOMAIN = keccak256("Arbitrum canonical test network");
    Base private target;
    uint256 private homeFork;
    uint256 private targetFork;
    Gateway private gateway;
    Commands private commands;
    Checkpoints private checkpoints;
    // Directory reads for an already admitted remote network.
    Admissions public admissions;
    V public verifier;
    Policies public policyBook;
    mapping(uint256 => address) public canonicalReceiptAdapters;
    CommissionForkRoots private finalizedRoots;

    struct VoteReceipt {
        bytes data;
        N.DependencyReview review;
        bytes32 commitment;
    }

    function _configureNativeTreasury() internal override {
        gateway = new Gateway(address(gov), address(catalogue), address(registry));
        gov.configureChainGateway(address(gateway));
        commands = new Commands(gateway, ICommandCatalogue(address(catalogue)));
        checkpoints = new Checkpoints(address(journal), address(members), HOME_DOMAIN);
    }
    function _configuration(G.Profile) internal pure override {}

    function _proposalAuthor() internal view override returns (address) {
        return alice;
    }

    function _admitCatalogue(Base.Dossier memory d) private {
        admissions = catalogue.admissionRegistry();
        finalizedRoots = new CommissionForkRoots();
        verifier = new V(finalizedRoots);
        bytes32[] memory template = new bytes32[](1);
        template[0] = d.model.templateRoot;
        bytes32[] memory venues = new bytes32[](1);
        venues[0] = d.model.protocolId;
        bytes32[] memory verifiers = new bytes32[](1);
        verifiers[0] = address(verifier).codehash;
        admissions.configure(template, verifiers, address(this), venues, d.model.configurationDomain, 0);
        admissions.configureNetworkAdmissions(IRemoteNetworkAdmissions(address(this)));
        admissions.registerChainSafe(42161, founder, address(treasury), HOME_DOMAIN, address(0));
        admissions.registerChainSafe(
            8453, d.bindings.localCompanySafe, d.bindings.treasury, d.network, address(verifier)
        );
        admissions.seal();
        Receiver receiver =
            new Receiver(address(gateway), 8453, d.network, d.bindings.governance, d.destinationRuntime, verifier);
        Receiver recovery =
            new Receiver(address(gateway), 8453, d.network, d.bindings.governance, d.destinationRuntime, verifier);
        admissions.registerRecoveryAuthority(8453, address(recovery), address(recovery).codehash);
        canonicalReceiptAdapters[8453] = address(receiver);
        catalogue.publishChainReceiver(8453, address(receiver), address(receiver).codehash);
        CompanyRemoteFamilyPolicy policy = new CompanyRemoteFamilyPolicy(
            address(admissions), d.model.templateRoot, CanonicalFinalityStore(address(finalizedRoots)), HOME_DOMAIN
        );
        policyBook = policy.policyBook();
        RemoteMirrorDeployer mirrors = new RemoteMirrorDeployer(address(this), address(admissions), policy);
        mirrors.configureOwner(address(this));
        address mirror = mirrors.create(
            address(gov),
            founder,
            address(catalogue),
            d.bindings.governance,
            d.network,
            d.model,
            d.bindings,
            address(0),
            0
        );
        G.ModelPublication memory local = abi.decode(abi.encode(d.model), (G.ModelPublication));
        local.factory = mirror;
        local.validator = mirror;
        local.factoryCodeHash = mirror.codehash;
        local.validatorCodeHash = mirror.codehash;
        local.technicalFingerprint = catalogue.publicationFingerprint(local);
        catalogue.publishFactory(mirror);
        catalogue.publishModel(local);
        assertEq(catalogue.publishConfiguration(d.configuration), d.request.configurationHash);
        uint256 now_ = vm.getBlockTimestamp();
        P.Proof memory receipt = P.single(finalizedRoots, d.network, uint64(now_), d.validation);
        mirrors.mirrorConstructor()
            .proveNativeDossier(d.request.configurationHash, d.model.profile, receipt.state, receipt.storageProof);
    }

    function _seedPreviousApprovals(Base.Dossier memory d) private {
        catalogue.externalAddressReview().approveDependencies(d.model.modelId, d.request.configurationHash);
        // Seed the previously approved asset package via its ordinary review and catalogue interface.
        uint256 now_ = vm.getBlockTimestamp();
        vm.warp(now_ - 7 days);
        bytes32 candidate = admissions.publish(
            G.Action.AdmitAssetConfiguration,
            abi.encode(Admissions.AssetConfiguration(8453, d.descriptor, keccak256(d.descriptor)))
        );
        vm.warp(now_);
        vm.prank(address(catalogue));
        admissions.consume(G.Action.AdmitAssetConfiguration, abi.encode(candidate));
    }

    function _approvePool(Base.Dossier memory d) private returns (VoteReceipt memory result) {
        bytes32 identity = catalogue.externalAddressReview().identityOf(d.request);
        uint64 opening = uint64(vm.getBlockTimestamp());
        vm.selectFork(targetFork);
        (P.Account memory observed, P.Account memory empty) = target.keeperEvidence(identity, opening);
        vm.selectFork(homeFork);
        (P.Proof memory a, P.Proof memory b) = P.pair(finalizedRoots, d.network, opening, observed, empty);
        assertTrue(
            catalogue.externalAddressReview()
                .proveRemoteKeeper(d.request, a.state, a.storageProof, b.state, b.storageProof)
        );
        G.InstanceRequest memory wrongReport = abi.decode(abi.encode(d.request), (G.InstanceRequest));
        wrongReport.rpcReportDigest = keccak256("different report at the same block");
        PoolExternalAddressReview review = catalogue.externalAddressReview();
        vm.expectRevert(PoolAuthorTerms.KeeperNotReady.selector);
        review.assertBallotDependencies(wrongReport, true, alice);
        bytes32 instance = d.request.instanceId;
        assertEq(catalogue.authorization(instance).decisionId, 0);
        vm.expectRevert();
        gov.requestRemoteInstallation(instance);
        uint256 id = _proposal(G.Action.AuthorizeInstance, abi.encode(d.request));
        TechnicalGovernance.Proposal memory ballot = gov.proposal(id);
        assertFalse(ballot.founderFactory);
        assertEq(ballot.proposerSeat, gov.memberSeat(alice));
        assertEq(ballot.recusedSeat, ballot.proposerSeat);
        assertEq(ballot.yes, 99);
        assertGe(ballot.yes, ballot.quorum);
        assertEq(ballot.no + ballot.abstain, 0);
        Capital.Snapshot memory tally = gov.electorateSnapshots().capitalSnapshots().snapshot(gov.proposalSnapshots(id));
        assertTrue(tally.valid && tally.complete);
        assertGt(tally.yes, 0);
        assertEq(tally.yes, tally.total);
        emit log_named_uint("Arbitrum votes in favour", ballot.yes);
        emit log_named_uint("headcount quorum", ballot.quorum);
        emit log_named_uint("capital votes in favour (USD e8)", tally.yes);
        vm.warp(ballot.end + 1);
        vm.roll(vm.getBlockNumber() + 1);
        gov.finalize(id);
        ballot = gov.proposal(id);
        assertEq(uint8(ballot.result), uint8(TechnicalGovernance.Result.Adopted));
        assertEq(catalogue.authorization(instance).decisionId, 0);
        vm.warp(ballot.eta);
        vm.roll(vm.getBlockNumber() + 1);
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
        bytes32 decision = keccak256(abi.encode(address(gov), id, ballot.root));
        assertEq(catalogue.authorization(instance).decisionId, decision);
        if (gateway.instanceEnvelope(instance) == 0) gov.requestRemoteInstallation(instance);
        bytes32 digest = gateway.instanceEnvelope(instance);
        bytes32 key = N.installationKey(digest);
        assertEq(commands.commitments(key), 0);
        gateway.relayEnvelope(digest);
        vm.recordLogs();
        result.commitment = commands.publishInstallation(digest);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(commands) || logs[i].topics.length < 2 || logs[i].topics[1] != digest) {
                continue;
            }
            if (logs[i].topics[0] == keccak256("InstallationPublished(bytes32,bytes32,bytes)")) {
                (bytes32 hash, bytes memory data) = abi.decode(logs[i].data, (bytes32, bytes));
                result.data = data;
                assertEq(hash, keccak256(data));
            } else if (logs[i].topics[0] == keccak256("InstallationDependencyReview(bytes32,bytes32,bytes)")) {
                bytes memory raw = abi.decode(logs[i].data, (bytes));
                assertEq(keccak256(raw), logs[i].topics[2]);
                result.review = abi.decode(raw, (N.DependencyReview));
            }
        }
        N.Installation memory exported = abi.decode(result.data, (N.Installation));
        assertEq(exported.authorization.decisionId, decision);
        assertEq(exported.configuration, d.configuration);
        assertEq(result.commitment, keccak256(result.data));
        assertEq(vm.load(address(commands), keccak256(abi.encode(key, uint256(0)))), result.commitment);
        assertEq(result.review.registry, address(catalogue.externalAddressReview()));
        assertEq(result.review.registry.codehash, result.review.registryCodeHash);
        for (uint256 i; i < result.review.keys.length; ++i) {
            assertEq(
                vm.load(
                    result.review.registry, keccak256(abi.encode(result.review.keys[i], result.review.suspensionSlot))
                ),
                0
            );
        }
    }

    function _existingBaseMarket(uint256 firstBlock) private returns (Base.Dossier memory d) {
        string memory arbRpc = vm.envOr("AUDIT_FORK_RPC", string(""));
        string memory baseRpc = vm.envOr("BASE_FORK_RPC_URL", string(""));
        if (bytes(arbRpc).length == 0 || bytes(baseRpc).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "two-fork commission test requires both RPCs");
            vm.skip(true);
            return d;
        }
        vm.createSelectFork(baseRpc, firstBlock);
        uint256 baseTime = vm.getBlockTimestamp();
        homeFork = vm.createSelectFork(arbRpc, _nativeForkBlock());
        vm.warp(baseTime + 11 days);
        _prepareOnSelectedNativeFork(G.Profile.EXPOSED);
        assertEq(vm.getBlockTimestamp(), baseTime);
        return _prepareBaseDossier(firstBlock);
    }

    function _prepareBaseDossier(uint256 firstBlock) private returns (Base.Dossier memory d) {
        target = Base(vm.deployCode("VotedCommissionBaseFixture.sol:VotedCommissionBaseFixture"));
        vm.makePersistent(address(target));
        target.initialize(
            Base.Source(
                founder,
                address(gov),
                address(catalogue),
                address(gateway),
                address(commands),
                address(commands).codehash,
                address(checkpoints),
                address(checkpoints).codehash
            ),
            alice,
            RATE,
            firstBlock
        );
        targetFork = vm.activeFork();
        assertEq(vm.getBlockNumber(), firstBlock);
        d = target.dossier();
        vm.selectFork(homeFork);
        _admitCatalogue(d);
    }

    function _executeMemberBallot(uint256 id, address author) private {
        TechnicalGovernance.Proposal memory ballot = gov.proposal(id);
        assertEq(gov.proposalAuthor(id), author);
        assertFalse(ballot.founderFactory);
        assertGe(ballot.yes, ballot.quorum);
        vm.warp(ballot.end);
        vm.roll(vm.getBlockNumber() + 1);
        _stampBallotPrices();
        gov.finalize(id);
        vm.warp(gov.proposal(id).eta);
        vm.roll(vm.getBlockNumber() + 1);
        _stampBallotPrices();
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
    }

    function testMemberVotesAddressesAndInstallsExistingBaseMarketOnce() public {
        Base.Dossier memory d = _existingBaseMarket(BASE_ADDRESS_REVIEW_BLOCK);
        uint256 start = vm.getBlockTimestamp();
        PoolExternalAddressReview review = catalogue.externalAddressReview();
        vm.expectRevert(PoolExternalAddressReview.DependencyApprovalPending.selector);
        review.assertApproved(d.request.instanceId, d.request.modelId, d.request.configurationHash);
        bytes32 candidate = admissions.publish(
            G.Action.AdmitAssetConfiguration,
            abi.encode(Admissions.AssetConfiguration(8453, d.descriptor, keccak256(d.descriptor)))
        );
        catalogue.setDependencyVoting(true);
        bytes32 digest = review.dossierDependencyDigest(d.request.modelId, d.request.configurationHash);
        _executeMemberBallot(
            _proposal(
                G.Action.ApproveDossierDependencies,
                abi.encode(d.request.modelId, d.request.configurationHash, catalogue.dependencyVotingEpoch(), digest)
            ), alice
        );
        review.assertApproved(d.request.instanceId, d.request.modelId, d.request.configurationHash);
        assertFalse(admissions.admittedDependencies(keccak256(d.descriptor)));
        // Same author and configuration. Each pool step still needs its own discussion.
        assertEq(vm.getBlockTimestamp(), start + 9 days);
        uint256 assetVote = _proposal(G.Action.AdmitAssetConfiguration, abi.encode(candidate), alice, d.request);
        assertEq(gov.proposal(assetVote).start, start + 11 days);
        _executeMemberBallot(assetVote, alice);
        assertTrue(admissions.admittedDependencies(keccak256(d.descriptor)));
        assertEq(catalogue.instanceCount(), 0);
        assertEq(vm.getBlockTimestamp(), start + 20 days);
        _finishBaseInstallationAndRejectDuplicate(d, start + 20 days);
        assertEq(gov.nextTechnicalOpening(gov.memberSeat(alice)), start + 22 days + 30 days);
    }

    function _finishBaseInstallationAndRejectDuplicate(Base.Dossier memory d, uint256 earliestOpening) private {
        // Use authenticated historical blocks on both sides of the pool ballot.
        vm.selectFork(targetFork);
        vm.rollFork(BASE_OPENING_BLOCK);
        uint256 opening = vm.getBlockTimestamp();
        vm.selectFork(homeFork);
        assertGe(opening, earliestOpening);
        assertGe(opening, vm.getBlockTimestamp());
        vm.warp(opening);
        vm.roll(vm.getBlockNumber() + 1);
        VoteReceipt memory receipt = _approvePool(d);
        bytes32 identity = catalogue.externalAddressReview().identityOf(d.request);
        uint256 executedAt = vm.getBlockTimestamp();
        vm.selectFork(targetFork);
        vm.rollFork(BASE_EXECUTION_BLOCK);
        assertGe(vm.getBlockTimestamp(), executedAt);
        _installOnBase(receipt);
        assertGt(target.depositorShares(), 0, "Base depositor must receive LP shares");
        _verifyOccupiedRemoteIdentity(d, identity);
    }

    function _encodedConfig() internal view override returns (bytes memory) {
        return bytes.concat(abi.encode(config), abi.encode(alice, keeper, uint256(0.1 ether), PoolAuthorTerms.MARKER));
    }

    function _attestPoolKeeper() internal override {
        bytes memory raw = _encodedConfig();
        vm.deal(keeper, 1 ether);
        if (factory.installers(config.instanceId) != address(0)) {
            vm.prank(keeper);
            factory.attestKeeper(raw, "different report after the vote", 2);
            vm.expectRevert(PoolAuthorTerms.KeeperNotReady.selector);
            factory.finish(config.instanceId);
        }
        vm.prank(keeper);
        factory.attestKeeper(raw, "tested RPC capabilities", 2);
    }

    function _addNativeMarket(uint256 archiveTime) private returns (G.InstanceRequest memory request, bytes32 identity) {
        SecondDexFixture._configuration(G.Profile.EXPOSED);
        config.botOperator = address(0);
        _publishModelForPool(G.Profile.EXPOSED);
        _prepareBallotMarket();
        bytes32 hash = catalogue.publishConfiguration(_encodedConfig());
        PoolExternalAddressReview review = catalogue.externalAddressReview();
        catalogue.setDependencyVoting(true);
        uint256 addresses = _proposal(G.Action.ApproveDossierDependencies,
            abi.encode(config.modelId, hash, catalogue.dependencyVotingEpoch(), review.dossierDependencyDigest(config.modelId, hash)));
        _executeMemberBallot(addresses, alice);
        review.assertApproved(config.instanceId, config.modelId, hash);
        G.InstanceRequest memory proofCheck = _publishPoolDossier(G.Profile.EXPOSED);
        review.assertBallotDependencies(proofCheck, true, alice);
        proofCheck.rpcReportDigest = keccak256("different report at opening");
        vm.expectRevert(PoolAuthorTerms.KeeperNotReady.selector);
        review.assertBallotDependencies(proofCheck, true, alice);
        vm.clearMockedCalls();

        assertLe(vm.getBlockTimestamp(), archiveTime - 11 days);
        vm.warp(archiveTime - 11 days);
        uint256 ballot = _configurationReadyForExecution(G.Profile.EXPOSED, false);
        assertFalse(gov.proposal(ballot).founderFactory);
        assertEq(gov.proposal(ballot).yes, 99);
        assertEq(gov.proposalAuthor(ballot), alice);
        gov.execute(ballot);
        assertEq(vm.getBlockTimestamp(), archiveTime);
        _deploySuite();
        request = catalogue.authorization(config.instanceId).request;
        identity = review.identityOf(request);
        assertEq(registry.poolForIdentity(identity), suite.vault);
        assertTrue(gov.installationFinalized(suite.vault));
        address depositor = address(0xD390);
        _invest(depositor);
        (uint256 shares,,,,,,,,) = StandardVault(payable(suite.vault)).userInfo(depositor);
        assertGt(shares, 0);
        emit log_named_uint("Arbitrum LP shares (raw)", shares);
    }

    function testSameGovernanceInstallsWethUsdcOnArbitrumThenBaseOnceEach() public {
        string memory arbRpc = vm.envOr("AUDIT_FORK_RPC", string(""));
        string memory baseRpc = vm.envOr("BASE_FORK_RPC_URL", string(""));
        if (bytes(arbRpc).length == 0 || bytes(baseRpc).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "both forks required");
            vm.skip(true);
            return;
        }

        homeFork = vm.createSelectFork(arbRpc, _nativeForkBlock());
        uint256 nativeTime = vm.getBlockTimestamp();
        _prepareOnSelectedNativeFork(G.Profile.EXPOSED, 55 days);
        address originalGovernor = address(gov);
        (G.InstanceRequest memory nativeRequest, bytes32 nativeKey) = _addNativeMarket(nativeTime);
        bytes32 nativeDecision = catalogue.authorization(nativeRequest.instanceId).decisionId;
        assertNotEq(nativeDecision, bytes32(0));
        assertEq(catalogue.instanceCount(), 1);

        // A later Base archive precedes the October instance ballot. Keep the already
        // populated Arbitrum fork and its governor, catalogue, electorate and registry.
        uint256 sourceTime = vm.getBlockTimestamp();
        vm.createSelectFork(baseRpc, BASE_AFTER_NATIVE_BLOCK);
        uint256 reviewTime = vm.getBlockTimestamp();
        assertGt(reviewTime, sourceTime);
        vm.selectFork(homeFork);
        vm.warp(reviewTime);
        vm.roll(vm.getBlockNumber() + 1);
        Base.Dossier memory d = _prepareBaseDossier(BASE_AFTER_NATIVE_BLOCK);
        assertEq(address(gov), originalGovernor);
        assertEq(nativeRequest.chainId, 42161);
        assertEq(d.request.chainId, 8453);
        F.PoolConfig memory baseConfig = abi.decode(d.configuration, (F.PoolConfig));
        assertEq(config.token0, WETH);
        assertEq(config.token1, USDC);
        assertEq(baseConfig.token0, 0x4200000000000000000000000000000000000006);
        assertEq(baseConfig.token1, 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        assertEq(d.model.protocolId, factory.protocolId());
        assertEq(d.model.protocolId, bytes32("SUSHISWAP_V3"));
        assertEq(uint8(d.model.profile), uint8(nativeProfile));
        assertEq(uint8(nativeProfile), uint8(G.Profile.EXPOSED));
        bytes32 baseKey = catalogue.externalAddressReview().identityOf(d.request);
        assertNotEq(nativeKey, baseKey);
        _voteBaseDependenciesAfterNative(d);

        // Alice is recused on her own dossiers. The next Base header is past
        // her activity deadline, so she must confirm personally before the jump.
        uint256 authorSeat = gov.memberSeat(alice);
        uint64 previousExpiry = members.activityUntil(authorSeat);
        assertTrue(members.isEligibleMember(alice));
        vm.prank(alice);
        members.confirmActivity();
        assertEq(uint256(members.activityUntil(authorSeat)), vm.getBlockTimestamp() + members.ACTIVITY_PERIOD());

        _finishBaseInstallationAndRejectDuplicate(d, vm.getBlockTimestamp());

        assertEq(vm.activeFork(), homeFork);
        assertGt(vm.getBlockTimestamp(), uint256(previousExpiry));
        assertEq(address(gov), originalGovernor);
        // Replay the second native application after the Base pool and its duplicate.
        // This later Arbitrum header supplies current oracle rounds and market observations.
        uint256 baseCheckedAt = vm.getBlockTimestamp();
        vm.rollFork(NATIVE_AFTER_BASE_BLOCK);
        assertGt(vm.getBlockTimestamp(), baseCheckedAt);
        _assertOccupiedNativeIdentity(nativeRequest, nativeKey);
        assertEq(catalogue.instanceCount(), 2);
        assertEq(catalogue.authorization(nativeRequest.instanceId).decisionId, nativeDecision);
        bytes32 baseDecision = catalogue.authorization(d.request.instanceId).decisionId;
        assertNotEq(baseDecision, bytes32(0));
        assertNotEq(baseDecision, nativeDecision);
        assertEq(registry.poolForIdentity(nativeKey), suite.vault);
        assertTrue(registry.isCanonicalActive(suite.vault));
        assertEq(registry.poolForIdentity(baseKey), address(0));
        vm.selectFork(targetFork);
        Registry baseRegistry = Registry(d.bindings.registry);
        assertEq(baseRegistry.poolForIdentity(nativeKey), address(0));
        assertTrue(baseRegistry.isCanonicalActive(baseRegistry.poolForIdentity(baseKey)));
        emit log_named_uint("Base LP shares (raw)", target.depositorShares());
    }

    function _voteBaseDependenciesAfterNative(Base.Dossier memory d) private {
        PoolExternalAddressReview review = catalogue.externalAddressReview();
        vm.expectRevert(PoolExternalAddressReview.DependencyApprovalPending.selector);
        review.assertApproved(d.request.instanceId, d.request.modelId, d.request.configurationHash);
        bytes32 candidate = admissions.publish(G.Action.AdmitAssetConfiguration,
            abi.encode(Admissions.AssetConfiguration(8453, d.descriptor, keccak256(d.descriptor))));
        bytes memory payload = abi.encode(d.request.modelId, d.request.configurationHash,
            catalogue.dependencyVotingEpoch(), review.dossierDependencyDigest(d.request.modelId, d.request.configurationHash));
        address reviewer = address(0x60002);
        G.InstanceRequest memory unused;
        GovernanceCapitalSnapshots capital = gov.electorateSnapshots().capitalSnapshots();
        (address beneficiary,,) = capital.dependencyConsentParties(d.request.configurationHash);
        vm.prank(beneficiary); capital.setDependencyBallotConsent(reviewer,payload,keccak256(payload),true);
        uint256 ballot = _proposal(G.Action.ApproveDossierDependencies, payload, reviewer, unused);
        assertEq(gov.proposal(ballot).recusedSeat, gov.memberSeat(alice));
        assertEq(gov.voteOfSeat(ballot, gov.memberSeat(alice)), 0);
        _executeMemberBallot(ballot, reviewer);
        review.assertApproved(d.request.instanceId, d.request.modelId, d.request.configurationHash);
        uint256 next = gov.nextTechnicalOpening(gov.memberSeat(alice));
        if (vm.getBlockTimestamp() < next) vm.warp(next);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 assetVote = _proposal(G.Action.AdmitAssetConfiguration, abi.encode(candidate), alice, d.request);
        assertGe(gov.proposal(assetVote).start, next, "a different pool retains the seat interval");
        _executeMemberBallot(assetVote, alice);
        assertTrue(admissions.admittedDependencies(keccak256(d.descriptor)));
    }

    // Verify both Base accounts at one simulated finalized root. Only the new
    // instance ID changes; the registry slot still contains the first vault.
    function _verifyOccupiedRemoteIdentity(Base.Dossier memory d, bytes32 identity) private {
        Registry poolRegistry = Registry(d.bindings.registry);
        address first = poolRegistry.poolForIdentity(identity);
        assertTrue(first != address(0) && poolRegistry.isCanonicalActive(first));
        F.PoolConfig memory other = abi.decode(d.configuration, (F.PoolConfig));
        assertGt(other.dexPool.code.length, 0);
        other.instanceId = keccak256("same occupied Base market with a different instance ID");
        PoolAuthorTerms.Terms memory terms = PoolAuthorTerms.read(d.configuration);
        bytes memory raw = bytes.concat(
            abi.encode(other),
            abi.encode(terms.beneficiary, terms.keeper, terms.nativeGasBudget, PoolAuthorTerms.MARKER)
        );
        bytes32 hash = keccak256(raw);
        ApprovedPoolFactory destination = ApprovedPoolFactory(d.model.factory);
        G.InstanceRequest memory duplicate = abi.decode(abi.encode(d.request), (G.InstanceRequest));
        duplicate.installationHash = destination.previewInstallationHash(
            other.instanceId, IPoolSuiteValidator(d.model.validator), d.model.templateRoot, d.model.profile, raw
        );
        vm.prank(terms.keeper);
        destination.attestKeeper(raw, "tested RPC capabilities", 2);
        bytes32 ks = PoolAuthorTerms.proofSlot(hash, terms.keeper, keccak256("tested RPC capabilities"));
        bytes32 rs = poolRegistry.poolIdentitySlot(identity);
        P.Account memory k =
            P.Account(address(destination), address(destination).codehash, ks, vm.load(address(destination), ks));
        P.Account memory r =
            P.Account(address(poolRegistry), address(poolRegistry).codehash, rs, vm.load(address(poolRegistry), rs));
        uint64 observed = uint64(vm.getBlockTimestamp());
        assertEq(uint256(k.value), observed);
        assertEq(address(uint160(uint256(r.value))), first);
        vm.selectFork(homeFork);
        vm.warp(observed);
        vm.roll(vm.getBlockNumber() + 1);
        duplicate.instanceId = other.instanceId;
        duplicate.configurationHash = catalogue.publishConfiguration(raw);
        assertEq(duplicate.configurationHash, hash);
        PoolExternalAddressReview review = catalogue.externalAddressReview();
        assertEq(review.identityOf(duplicate), identity);
        (P.Proof memory p, P.Proof memory q) = P.pair(finalizedRoots, d.network, observed, k, r);
        // The keeper proof and registry proof are both valid; the occupied slot is what rejects it.
        (uint256 value,) = verifier.storageValue(q.state, rs, q.storageProof);
        assertEq(address(uint160(value)), first);
        vm.expectRevert(PoolExternalAddressReview.InvalidReview.selector);
        review.proveRemoteKeeper(duplicate, p.state, p.storageProof, q.state, q.storageProof);
        assertEq(catalogue.authorization(other.instanceId).decisionId, 0);
    }

    function _installOnBase(VoteReceipt memory receipt) private {
        // Each public factory step is a separate on-chain transaction.
        target.receiveVote(receipt.data, receipt.review, receipt.commitment);
        target.startInstallation();
        for (uint256 component = 1; component < 6; ++component) {
            target.advanceInstallation(component);
        }
        target.finishInstallation();
        target.deposit();
    }

    function testMemberVoteSetsBasePoolCommissionAndPaysAuthorAndTreasury() public {
        Base.Dossier memory d = _existingBaseMarket(BASE_OPENING_BLOCK);
        _seedPreviousApprovals(d);
        VoteReceipt memory receipt = _approvePool(d);
        uint256 executedAt = vm.getBlockTimestamp();
        vm.selectFork(targetFork);
        vm.rollFork(BASE_EXECUTION_BLOCK);
        assertGe(vm.getBlockTimestamp(), executedAt, "Base delivery must follow Arbitrum execution");
        _installOnBase(receipt);
        target.setAuthorRateAsChainSafe(275);
        target.generateFees();
        (address user, uint64 from, uint64 until) = target.collect();
        vm.selectFork(homeFork);
        vm.warp(until + 2);
        (bytes32 key, C.Eligibility memory eligibility) = checkpoints.publishEligibility(user, from, until);
        bytes32 membershipCommitment = vm.load(address(checkpoints), keccak256(abi.encode(key, uint256(0))));
        assertEq(membershipCommitment, checkpoints.commitments(key));
        assertFalse(eligibility.eligible);
        vm.selectFork(targetFork);
        target.settle(eligibility, membershipCommitment);
    }
}

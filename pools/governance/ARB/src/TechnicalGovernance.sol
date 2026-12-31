// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {GovernanceMembership} from "./GovernanceMembership.sol";
import {GovernanceBallotLib} from "./GovernanceBallotLib.sol";
import {GovernanceExecutionLib} from "./GovernanceExecutionLib.sol";
import {ElectorateSnapshots} from "./ElectorateSnapshots.sol";
import {PoolCatalogue} from "./PoolCatalogue.sol";
import {PoolExternalAddressReview} from "./PoolExternalAddressReview.sol";
import {IObjectivePoolSafety} from "./interfaces/IObjectivePoolSafety.sol";
import {
    IGovernanceExposureJournal,
    IGovernanceLifecycleRegistry,
    IPoolCatalogue,
    IGovernanceBountyRecipient,
    IApprovedPoolFactory
} from "./interfaces/IGovernanceIntegration.sol";

interface IExposureSourceInstaller {
    function addSource(address source, bytes32 instanceId) external;
}

interface IDepositorPoolInstaller {
    function registerPool(address vault, address engine, address hedge, bytes32 modelId) external;
}

interface IChainGatewayRegistry {
    function configureChainGateway(address gateway) external;
}

interface IChainGateway {
    function requestInstallation(bytes32 instanceId) external;
}

interface ICatalogueGovernanceViews {
    function validateAction(T.Action action, bytes calldata payload) external view;
    function activatedInstallation(bytes32 id, address vault) external view returns (bytes32 modelId, uint8 profile);
    function configureChainGateway(address gateway) external;
}

interface IClosureReservation {
    function reserveClosure(address vault, bytes32 decisionId) external;
    function releaseClosure(address vault, bytes32 decisionId) external;
}

interface IDevelopmentFundingToken {
    function usdc() external view returns (address);
}

/// @notice Binding collective decisions require a double majority of seats and matured capital.
/// The founding company holds one permanent seat. Its voting wallet must be distinct from the
/// company Safe. The seat grants no veto, authority to set economic terms or arbitrary call rights.
contract TechnicalGovernance is ReentrancyGuard {
    error ValidationUnavailable();
    uint256 public constant MIN_MEMBERS = 3;
    uint256 public constant MIN_BINDING_MEMBERS = T.MIN_BINDING_MEMBERS;
    uint256 public constant MAX_ATTENDANCE_PAGE = 32;
    uint64 public constant TECHNICAL_DURATION = 7 days;
    uint64 public constant EXECUTION_DELAY = 48 hours;
    uint256 public constant MAX_TECHNICAL_BALLOTS = 4;
    address public immutable founder;
    address public immutable bootstrap;
    GovernanceMembership public immutable membership;
    ElectorateSnapshots public immutable electorateSnapshots;
    uint256 public bootstrapElectorate;
    GovernanceExecutionLib.PolicyState private _policy;
    GovernanceBallotLib.State private _ballots;
    IGovernanceExposureJournal public immutable exposure;
    IPoolCatalogue public immutable catalogue;
    IGovernanceLifecycleRegistry public registry;
    IGovernanceBountyRecipient public bounty;
    address public localVoting;
    address public chainGateway;
    IObjectivePoolSafety public safetyVerifier;
    bool public installationSealed;
    // An exact count of live mandates. A pending financial exclusion still counts
    // until the membership contract proves it. An unavailable feed never removes a seat.
    uint256 public liveMandates = 1;
    function founderFactoryPhaseClosed() public view returns (bool) {
        return liveMandates >= MIN_BINDING_MEMBERS;
    }
    uint64 public openedAt;
    uint64 public constant RECOVERY_DELAY = 7 days;
    uint64 private constant ROTATION_CONSENT_LIFETIME = 14 days;
    struct RotationApproval { bytes32 mandate; uint64 expiresAt; }
    struct WalletRecovery {
        address owner;
        address guardian;
        address replacement;
        uint64 registeredAt;
        uint64 requestedAt;
        uint64 epoch;
    }
    mapping(uint256 => uint256) public walletRotationNonce;
    mapping(uint256 => mapping(address => RotationApproval)) private _rotationApprovals;
    mapping(uint256 => WalletRecovery) public walletRecovery;
    event RecoveryConfigured(uint256 indexed seat, address indexed guardian, uint64 readyAt);
    event RecoveryRequested(uint256 indexed seat, address indexed replacement, uint64 executableAt);
    event RecoveryCancelled(uint256 indexed seat);
    // 1 = original nominee, 2 = replacement for an actual pre-seal vacancy.
    mapping(address => uint8) private _bootstrapNominees;
    function bootstrapNominee(address wallet) public view returns (bool) { return _bootstrapNominees[wallet] != 0; }
    event BootstrapNomineeReplaced(address indexed departed, address indexed replacement);
    mapping(address => bool) public installationFinalized;
    mapping(address => bool) public companyInstalled;
    mapping(address => bytes32) public companyInstallationHash;

    enum Result {
        Pending,
        Adopted,
        Rejected,
        Tie,
        NoQuorum,
        Executed,
        Withdrawn,
        Invalidated,
        Cancelled,
        ExecutionUnavailable,
        Expired
    }

    struct Proposal {
        T.Action action;
        bytes payload;
        bytes32 dossierHash;
        bytes32 root;
        uint256 proposerSeat;
        uint256 recusedSeat;
        uint256 electorate;
        uint256 quorum;
        uint256 yes;
        uint256 no;
        uint256 abstain;
        uint64 start;
        uint64 end;
        uint64 snapshotBlock;
        uint64 eta;
        uint64 finalizedAt;
        uint64 order;
        uint64 createdAt;
        bool continuation;
        uint8 supportCount;
        Result result;
        bool queued;
        bool founderFactory;
        bytes32 founderFactoryIntent;
        bytes32 founderFactoryInstance;
    }

    struct Root {
        uint64 order;
        uint256 currentBallot;
        bool attendanceClosed;
    }
    address private _maintenanceExecutor;

    error Unauthorized();
    error InvalidProposal();
    error InvalidTiming();
    error NotEligible();
    error QuorumUnavailable();
    event InstallationSealed(uint64 openedAt);
    event FounderFactoryPhaseClosed(uint256 liveSeats);
    event FounderFactoryPhaseReopened(uint256 liveSeats);
    event FounderFactoryIntentBound(bytes32 indexed instanceId, bytes32 indexed requestHash, uint256 indexed proposalId);
    event ApplicationSubmitted(uint256 indexed applicationId, address indexed wallet, bytes32 dossierHash);
    event AdmissionQueued(uint256 indexed applicationId, uint64 sessionAt);
    event ProposalCreated(uint256 indexed proposalId, T.Action action, bytes32 indexed root, bytes32 dossierHash);
    event ProposalSupported(uint256 indexed proposalId, uint256 indexed seat, uint8 count);
    event ProposalWithdrawn(uint256 indexed proposalId, uint256 indexed proposerSeat);
    event BallotOpened(uint256 indexed proposalId, uint64 start, uint64 end, uint256 electorate, uint256 quorum);
    event VoteCast(uint256 indexed proposalId, uint256 indexed seat, address indexed wallet, uint8 choice);
    event BallotFinalized(
        uint256 indexed proposalId, Result result, uint64 eta, uint256 yes, uint256 no, uint256 abstain
    );
    event DecisionExecuted(uint256 indexed proposalId, bytes32 indexed decisionId);
    event GovernanceWork(uint8 category, bytes32 indexed key, address indexed executor);
    event ProposalInvalidated(uint256 indexed proposalId, bytes32 reason);
    event ProposalCancelled(uint256 indexed proposalId, bytes32 reason);
    event CompanyPoolIntegrated(
        address indexed vault,
        bytes32 indexed modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 version,
        bytes32 binding
    );

    constructor(
        address founder_,
        address bootstrap_,
        IGovernanceExposureJournal exposure_,
        IPoolCatalogue catalogue_,
        GovernanceMembership membership_,
        address[] memory nominees
    ) {
        require(founder_ != address(0) && bootstrap_ != address(0) && address(catalogue_).code.length != 0);
        founder = founder_;
        _ballots.lastStatutoryElectorate = 3;
        bootstrap = bootstrap_;
        exposure = exposure_;
        catalogue = catalogue_;
        require(
            membership_.founder() != address(0) && membership_.founder() != founder_
                && membership_.companySafe() == founder_
                && address(membership_.exposure()) == address(exposure_)
                && membership_.bootstrap() == bootstrap_
        );
        membership = membership_;
        electorateSnapshots = new ElectorateSnapshots(membership_);
        for (uint256 i; i < nominees.length; ++i) {
            require(
                nominees[i] != address(0) && nominees[i] != founder_
                    && nominees[i] != membership_.founder() && !bootstrapNominee(nominees[i])
            );
            _bootstrapNominees[nominees[i]] = 1;
        }
        require(nominees.length >= 2);
    }
    modifier onlyBootstrap() {
        if (msg.sender != bootstrap || installationSealed) revert Unauthorized();
        _;
    }

    function configureProtocol(
        IGovernanceLifecycleRegistry registry_,
        address localVoting_,
        IGovernanceBountyRecipient bounty_
    ) external onlyBootstrap {
        if (address(registry) != address(0) || address(registry_).code.length == 0 || localVoting_.code.length == 0) revert Unauthorized();
        registry = registry_;
        bounty = bounty_;
        localVoting = localVoting_;
        membership.installRegistry(registry_);
        registry_.configureProtocol(localVoting_, address(catalogue), address(exposure));
        // Bounties may be disabled; a missing USDC binding disables funding,
        // never other governance or maintenance actions.
        if (address(bounty_) != address(0)) {
            try IDevelopmentFundingToken(address(bounty_)).usdc() returns (address token) {
                _policy.fundingToken = token;
            } catch {}
        }
    }

    function configureChainGateway(address gateway) external onlyBootstrap {
        if (chainGateway != address(0) || gateway.code.length == 0) revert Unauthorized();
        chainGateway = gateway;
        IChainGatewayRegistry(address(registry)).configureChainGateway(gateway);
        ICatalogueGovernanceViews(address(catalogue)).configureChainGateway(gateway);
    }

    function configureSafetyVerifier(IObjectivePoolSafety verifier) external onlyBootstrap {
        if(address(safetyVerifier)!=address(0)||address(verifier).code.length==0
            ||verifier.governance()!=address(this)||verifier.interfaceVersion()!=1)revert Unauthorized();
        safetyVerifier=verifier;
    }

    function requestRemoteInstallation(bytes32 instanceId) external {
        if (chainGateway == address(0)) revert Unauthorized();
        IChainGateway(chainGateway).requestInstallation(instanceId);
    }

    function registerBootstrapVault(
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 interfaceVersion
    ) external onlyBootstrap {
        GovernanceExecutionLib.registerBootstrap(
            _dependencies(), vault, engine, hedge, modelId, profile, protocolId, interfaceVersion
        );
    }

    function registerCompanyPool(
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 version
    ) external nonReentrant {
        if (msg.sender != founder || !installationSealed || installationFinalized[vault] || companyInstalled[vault]) revert Unauthorized();
        companyInstalled[vault] = true;
        installationFinalized[vault] = true;
        bytes32 binding = GovernanceExecutionLib.installCompany(
            _dependencies(), founder, vault, engine, hedge, modelId, profile, protocolId, version
        );
        companyInstallationHash[vault] = binding;
        emit CompanyPoolIntegrated(vault, modelId, profile, protocolId, version, binding);
    }

    function claimBootstrapSeat() external {
        if (installationSealed || !bootstrapNominee(msg.sender)) {
            revert Unauthorized();
        }
        // admit checks qualification, seat activity and any carried attendance debt.
        uint256 seat = membership.admit(msg.sender);
        _startObligations(seat);
    }

    /// @notice Before sealing, a departed initial nominee may be replaced one for one.
    function replaceDepartedBootstrapNominee(address departed, address replacement) external onlyBootstrap {
        membership.timeHistory().assertBootstrapReplacement(
            departed, replacement, _bootstrapNominees[departed], _bootstrapNominees[replacement], liveMandates
        );
        delete _bootstrapNominees[departed];
        _bootstrapNominees[replacement] = 2;
        emit BootstrapNomineeReplaced(departed, replacement);
    }

    function prepareBootstrapElectorate(uint256 maximum) public {
        if (installationSealed) revert Unauthorized();
        (bootstrapElectorate,,,) = electorateSnapshots.prepare(bootstrapElectorate, maximum, true, false, 0);
    }

    function sealInstallation() external onlyBootstrap {
        if (bootstrapElectorate == 0) {
            if (membership.seatCount() > 64) revert QuorumUnavailable();
            prepareBootstrapElectorate(64);
        }
        uint256 total = electorateSnapshots.bootstrapElectorateTotal(bootstrapElectorate);
        if (
            address(registry) == address(0) || address(safetyVerifier)==address(0) || total < MIN_MEMBERS
        ) revert QuorumUnavailable();
        registry.sealProtocolBootstrap();
        installationSealed = true;
        openedAt = uint64(block.timestamp);
        _ballots.lastStatutoryElectorate = total;
        emit InstallationSealed(openedAt);
    }

    function isEligibleMember(address wallet) public view returns (bool) {
        return wallet != founder && membership.isEligibleMember(wallet);
    }

    function memberSeat(address wallet) public view returns (uint256) {
        return membership.memberSeat(wallet);
    }

    function membershipEpoch(address wallet) external view returns (uint64) {
        return membership.membershipEpoch(memberSeat(wallet));
    }

    function eligibleThroughout(address wallet, uint64 fromBlock, uint64 untilBlock) external view returns (bool) {
        return membership.eligibleThroughout(wallet, fromBlock, untilBlock);
    }

    function eligibleThroughoutPeriod(
        address wallet,
        uint64 startBlock,
        uint64 endBlock,
        uint64 startTimestamp,
        uint64 endTimestamp
    ) external view returns (bool) {
        return membership.eligibleThroughoutPeriod(wallet, startBlock, endBlock, startTimestamp, endTimestamp);
    }

    function activeMemberCount() external view returns (uint256) {
        return membership.activeMemberCount();
    }

    function missedVotesForSeat(uint256 seat) public view returns (uint256) {
        return missedVotesForEpoch(seat, membership.membershipEpoch(seat), _ballots.closedTechnicalCount);
    }

    function missedVotesForEpoch(uint256 seat, uint64 epoch, uint64 closedOrder) public view returns (uint256) {
        return electorateSnapshots.missedVotes(seat, epoch, closedOrder);
    }

    function fifthMissedAt(uint256 seat) external view returns (uint64) {
        return electorateSnapshots.fifthMissedAt(seat, membership.membershipEpoch(seat), _ballots.closedTechnicalCount);
    }

    function firstObligation(uint256 seat) external view returns (uint256) {
        return electorateSnapshots.firstObligationByEpoch(seat, membership.membershipEpoch(seat));
    }

    function onMembershipExcluded(uint256 seat, uint8 reason) external {
        if (msg.sender != address(membership) || seat <= 1) revert Unauthorized();
        if (--liveMandates == MIN_BINDING_MEMBERS - 1) emit FounderFactoryPhaseReopened(liveMandates);
        if (_maintenanceExecutor != address(0) && (reason == 1 || reason == 2)) {
            _rewardTo(1, keccak256(abi.encode("exclude", seat, membership.membershipEpoch(seat))), _maintenanceExecutor);
        }
    }
    function onMembershipAdmitted(uint256 seat) external {
        if (msg.sender != address(membership)) revert Unauthorized();
        _startObligations(seat);
    }

    function _startObligations(uint256 seat) private {
        if (++liveMandates == MIN_BINDING_MEMBERS) {
            ++_ballots.founderEpoch;
            emit FounderFactoryPhaseClosed(liveMandates);
        }
        electorateSnapshots.startObligations(seat, membership.membershipEpoch(seat), uint256(_ballots.technicalOpenedCount) + 1);
    }

    function founderFactoryPhaseActive() public view returns (bool) {
        return installationSealed && !founderFactoryPhaseClosed();
    }

    function observe(address wallet) external nonReentrant returns (bool changed) {
        _maintenanceExecutor = msg.sender;
        bool regular;
        (changed, regular) = membership.observeForGovernance(wallet);
        _maintenanceExecutor = address(0);
        _rewardRegularObservation(regular);
    }

    function observeBatch(address[] calldata wallets) external nonReentrant returns (uint256 changed) {
        _maintenanceExecutor = msg.sender;
        bool regular;
        (changed, regular) = membership.observeBatchForGovernance(wallets);
        _maintenanceExecutor = address(0);
        _rewardRegularObservation(regular);
    }

    function _rewardRegularObservation(bool regular) private {
        if (regular) _reward(0, keccak256(abi.encode("control", block.timestamp / 6 hours)));
    }

    function openAdmissionBallot(address wallet, uint256 applicationId, bytes32 dossierHash, uint64 start, uint64 end)
        external pure
        returns (uint256)
    {
        wallet; applicationId; dossierHash; start; end;
        revert InvalidProposal(); // Reserved historical ABI, never executable.
    }

    function propose(T.Action action, bytes calldata payload, bytes32 dossierHash) external returns (uint256) {
        return GovernanceBallotLib.propose(_ballots, _dependencies(), _policy, action, payload, dossierHash, _voter());
    }

    /// @notice Common dossier entry point. Only the electorate changes at the founder cutoff.
    function proposeFactoryPrerequisite(
        T.Action action, bytes calldata payload, bytes32 dossierHash, T.InstanceRequest calldata request
    ) external returns (uint256 id) {
        return GovernanceBallotLib.proposePoolPrerequisite(
            _ballots, _dependencies(), _policy, action, payload, dossierHash, request, _voter()
        );
    }

    function founderFactoryIntentByInstance(bytes32 instanceId) external view returns (bytes32) {
        return _ballots.founderIntentByInstance[instanceId];
    }

    function support(uint256 id) external {
        GovernanceBallotLib.support(_ballots, id, _voter());
    }

    function withdrawProposal(uint256 id) external {
        GovernanceBallotLib.withdrawProposal(_ballots, id, _voter());
    }

    function openNextTechnical() external returns (uint256) {
        return GovernanceBallotLib.openNextTechnical(_ballots, _dependencies(), _policy);
    }

    function processElectorate(uint256 id, uint256 maximum) external {
        GovernanceBallotLib.processElectorate(_ballots, _dependencies(), _policy, id, maximum);
    }

    function castVote(uint256 id, uint8 choice) external {
        uint256 seat = _voter();
        GovernanceBallotLib.castVote(_ballots, _dependencies(), id, choice, seat);
        if (seat > 1) membership.recordVoteActivity(seat);
    }

    function finalize(uint256 id) external nonReentrant {
        GovernanceBallotLib.finalize(_ballots, _dependencies(), _policy, id);
    }

    function restartTied(uint256 id) external returns (uint256) {
        return GovernanceBallotLib.restartTied(_ballots, id);
    }

    function execute(uint256 id) external nonReentrant {
        GovernanceBallotLib.execute(_ballots, _dependencies(), _policy, id);
    }

    function developmentToken() external view returns (address) {
        return _policy.fundingToken;
    }

    function projectCount() external view returns (uint256) {
        return _policy.projectIds.length;
    }

    function projectId(uint256 index) external view returns (bytes32) {
        return _policy.projectIds[index];
    }

    function fundedProjectCount() external view returns (uint256) {
        return _policy.fundedProjectIds.length;
    }

    function fundedProjectId(uint256 index) external view returns (bytes32) {
        return _policy.fundedProjectIds[index];
    }

    function project(bytes32 id) external view returns (GovernanceExecutionLib.Project memory) {
        return _policy.projects[id];
    }

    function fundDevelopment(bytes32 terms, address executor, uint128 budget, uint64 expiry, uint8 topic)
        external
        nonReentrant
        returns (bytes32)
    {
        _voter();
        return GovernanceExecutionLib.fundProject(_policy, terms, executor, budget, expiry, topic);
    }

    function acceptDevelopment(bytes32 id) external {
        GovernanceExecutionLib.acceptProject(_policy, id);
    }

    function refundDevelopment(bytes32 id) external nonReentrant {
        GovernanceExecutionLib.refundProject(_policy, id);
    }

    function challenge(uint256 id) external view returns (GovernanceExecutionLib.Review memory) {
        return _policy.reviews[_ballots._proposals[id].root];
    }

    function challengeVoted(uint256 id, uint256 seat) external view returns (bool) {
        return _policy.challengeVoted[_ballots._proposals[id].root][seat];
    }

    function supportChallenge(uint256 id, bytes32 reason) external {
        GovernanceBallotLib.supportChallenge(_ballots, _dependencies(), _policy, id, reason, _voter());
    }

    function castChallengeVote(uint256 id, bool cancel) external {
        uint256 seat = _voter();
        GovernanceBallotLib.castChallengeVote(_ballots, _dependencies(), _policy, id, cancel, seat);
        if (seat > 1) membership.recordVoteActivity(seat);
    }

    function resolveChallenge(uint256 id) external nonReentrant {
        GovernanceBallotLib.resolveChallenge(_ballots, _dependencies(), _policy, id);
    }

    function assertDecisionValid(uint256 id) external view {
        // Reuse the exact opening gate after a ballot starts. A subsequently
        // suspended dependency must invalidate the proposal publicly instead
        // of leaving an adopted but unexecutable authorization in the queue.
        try this.assertDecisionValidForOpening(id) {} catch (bytes memory reason) {
            if (reason.length == 4 && bytes4(reason) == PoolExternalAddressReview.DependencySuspended.selector)
                revert GovernanceExecutionLib.InvalidDecision();
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
    }

    /// @notice Opening requires every external dependency to have its permanent
    /// role-bound Safe approval. Known dependencies need no per-instance signature.
    function assertDecisionValidForOpening(uint256 id) external view {
        GovernanceBallotLib.assertDecisionValid(_ballots, _dependencies(), _policy, id);
        Proposal storage p = _ballots._proposals[id];
        if (p.action == T.Action.AuthorizeInstance) {
            T.InstanceRequest memory request = abi.decode(p.payload, (T.InstanceRequest));
            PoolCatalogue(address(catalogue)).externalAddressReview().assertBallotDependencies(
                request, p.start == 0, p.proposerSeat == 1 ? address(0) : _ballots.proposalAuthor[id]
            );
        }
    }

    function invalidateProposal(uint256 id) external nonReentrant {
        GovernanceBallotLib.invalidateProposal(_ballots, _dependencies(), _policy, id);
    }

    function settleAttendance(uint256 id, uint256 maximum) external returns (bool) {
        return GovernanceBallotLib.settleAttendance(_ballots, _dependencies(), _policy, id, maximum);
    }

    function consentRotation(uint256 seat) external {
        (address owner,,,,,,, bool active) = membership.seats(seat);
        if (seat <= 1 || !active || !isEligibleMember(owner) || !membership.canReceiveSeat(seat, msg.sender)) revert NotEligible();
        _rotationApprovals[seat][msg.sender] = RotationApproval(
            _rotationMandate(seat, owner, msg.sender), uint64(block.timestamp) + ROTATION_CONSENT_LIFETIME
        );
    }

    function rotateWallet(address replacement) external nonReentrant {
        uint256 seat = _voter();
        if (seat <= 1 || !rotationConsent(seat, replacement)) revert Unauthorized();
        _rotateMemberWallet(seat, replacement);
    }

    /// @notice Only the member can pre-authorize personal key recovery. The
    /// The founder's voting wallet follows its separate permanent-seat rules.
    function configureWalletRecovery(address guardian) external {
        uint256 seat = _voter();
        if (seat <= 1 || guardian == msg.sender) revert Unauthorized();
        ++walletRotationNonce[seat];
        walletRecovery[seat] = WalletRecovery(
            msg.sender, guardian, address(0), uint64(block.timestamp), 0, membership.membershipEpoch(seat)
        );
        emit RecoveryConfigured(seat, guardian, uint64(block.timestamp) + RECOVERY_DELAY);
    }

    function requestWalletRecovery(uint256 seat, address replacement) external {
        WalletRecovery storage r = walletRecovery[seat];
        if (!_currentRecovery(seat) || msg.sender != r.guardian || r.guardian == address(0)
            || block.timestamp < uint256(r.registeredAt) + RECOVERY_DELAY
            || !rotationConsent(seat, replacement) || !membership.qualified(replacement)) revert Unauthorized();
        r.replacement = replacement;
        r.requestedAt = uint64(block.timestamp);
        emit RecoveryRequested(seat, replacement, uint64(block.timestamp) + RECOVERY_DELAY);
    }

    function cancelWalletRecovery() external {
        uint256 seat = memberSeat(msg.sender);
        // A still-bound holder can oppose recovery even during a temporary
        // financial suspension. Cancellation does not restore eligibility.
        if (seat <= 1 || walletRecovery[seat].owner != msg.sender) revert Unauthorized();
        walletRecovery[seat].replacement = address(0);
        walletRecovery[seat].requestedAt = 0;
        ++walletRotationNonce[seat];
        emit RecoveryCancelled(seat);
    }

    function executeWalletRecovery(uint256 seat) external nonReentrant {
        WalletRecovery storage r = walletRecovery[seat];
        address replacement = r.replacement;
        if (!_currentRecovery(seat) || r.requestedAt == 0
            || block.timestamp < uint256(r.requestedAt) + RECOVERY_DELAY
            || !rotationConsent(seat, replacement)) revert Unauthorized();
        _rotateMemberWallet(seat, replacement);
    }

    function _currentRecovery(uint256 seat) private view returns (bool) {
        WalletRecovery storage r = walletRecovery[seat];
        return seat > 1 && memberSeat(r.owner) == seat && r.epoch == membership.membershipEpoch(seat)
            && isEligibleMember(r.owner);
    }

    function _rotateMemberWallet(uint256 seat, address replacement) private {
        membership.rotate(seat, replacement);
        ++walletRotationNonce[seat];
        delete _rotationApprovals[seat][replacement];
        delete walletRecovery[seat];
    }

    function _rotationMandate(uint256 seat, address owner, address replacement) private view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), seat, owner, replacement,
            membership.membershipEpoch(seat), walletRotationNonce[seat]));
    }

    /// With no active proposal, report the seat's ordinary clock. Only a
    /// current founder factory ballot or a verified linked step waives it.
    /// Discussion, eligibility and voting slots still apply.
    function nextTechnicalOpening(uint256 seat) external view returns (uint64) {
        uint256 id = _ballots.activeTechnicalProposal[seat];
        if (_ballots._proposals[id].founderFactory && _ballots.founderBallotEpoch[id] == _ballots.founderEpoch) return 0;
        return GovernanceBallotLib.authorDeadline(_ballots, seat);
    }

    function createProtectionSnapshot() external returns (uint256 id) {
        if (msg.sender != address(catalogue)) revert Unauthorized();
        id = electorateSnapshots.create(0, 0);
        electorateSnapshots.process(id, 64);
    }

    function finalizeApprovedInstallation(
        bytes32 instanceId,
        address vault,
        address engine,
        address hedge,
        bytes32 protocolId,
        uint32 interfaceVersion
    ) external nonReentrant {
        if (installationFinalized[vault]) revert InvalidProposal();
        installationFinalized[vault] = true;
        GovernanceExecutionLib.installApproved(
            _dependencies(), instanceId, vault, engine, hedge, protocolId, interfaceVersion
        );
        catalogue.recordFinalizedInstallation(instanceId, vault);
    }

    function _dependencies() private view returns (GovernanceExecutionLib.Dependencies memory) {
        return GovernanceExecutionLib.Dependencies(
            membership,
            registry,
            catalogue,
            address(exposure),
            localVoting,
            chainGateway,
            electorateSnapshots,
            bounty,
            installationSealed,
            safetyVerifier
        );
    }

    /// Exclusive deadline for reopening, finalization or execution. Zero means no binding deadline.
    function decisionDeadline(uint256 id) external view returns (uint64) {
        uint64 reopen = _ballots.poolReopenUntil[id];
        if (reopen != 0 || _ballots._proposals[id].result == Result.Tie) return reopen;
        return GovernanceExecutionLib.decisionDeadline(
            _ballots._proposals[id], _policy, GovernanceBallotLib.deadline(_ballots, electorateSnapshots, id)
        );
    }

    function proposal(uint256 id) external view returns (Proposal memory) {
        Proposal memory p = _ballots._proposals[id];
        p.end = GovernanceBallotLib.deadline(_ballots, electorateSnapshots, id);
        return p;
    }

    function readyCount() external view returns (uint256) {
        return _ballots.readyLength;
    }

    function _voter() private view returns (uint256 seat) {
        if (!installationSealed || !isEligibleMember(msg.sender)) revert NotEligible();
        return memberSeat(msg.sender);
    }

    function proposalCount() external view returns (uint256) {
        return _ballots.proposalCount;
    }

    function maintenanceProposalCount() external view returns (uint256) {
        return _ballots.maintenanceProposals.length;
    }

    function maintenanceProposalId(uint256 index) external view returns (uint256) {
        return _ballots.maintenanceProposals[index];
    }

    function technicalOpenedCount() external view returns (uint64) {
        return _ballots.technicalOpenedCount;
    }

    function finalizedTechnicalCount() external view returns (uint64) {
        return _ballots.finalizedTechnicalCount;
    }

    function ballotOrderContext(uint64 order) external view returns (uint256 id, bool underReview, uint256 prerequisiteChain) {
        id = _ballots.orderProposal[order];
        underReview = _policy.reviews[_ballots._proposals[id].root].result == 1;
        prerequisiteChain = _ballots.poolRequests[id].chainId;
    }

    function closedTechnicalCount() external view returns (uint64) {
        return _ballots.closedTechnicalCount;
    }

    function lastStatutoryElectorate() external view returns (uint256) {
        return _ballots.lastStatutoryElectorate;
    }

    function readyHead() external view returns (uint256) {
        return _ballots.readyHead;
    }

    function proposalSnapshots(uint256 id) external view returns (uint256) {
        return _ballots.proposalSnapshots[id];
    }

    function attendanceCursor(uint256 id) external view returns (uint256) {
        return _ballots.attendanceCursor[id];
    }

    function proposalAuthor(uint256 id) external view returns (address) {
        return _ballots.proposalAuthor[id];
    }

    function activeTechnicalProposal(uint256 seat) external view returns (uint256) {
        return _ballots.activeTechnicalProposal[seat];
    }

    function voteOfSeat(uint256 id, uint256 seat) external view returns (uint8) {
        return _ballots.voteOfSeat[id][seat];
    }

    function supportOfSeat(uint256 id, uint256 seat) external view returns (bool) {
        return _ballots.supportOfSeat[id][seat];
    }

    function roots(bytes32 root) external view returns (uint64 order, uint256 currentBallot, bool attendanceClosed) {
        Root storage r = _ballots.roots[root];
        return (r.order, r.currentBallot, r.attendanceClosed);
    }

    function _reward(uint8 category, bytes32 key) private {
        _rewardTo(category, key, msg.sender);
    }

    function _rewardTo(uint8 category, bytes32 key, address executor) private {
        emit GovernanceWork(category, key, executor);
        if (address(bounty) != address(0)) {
            try bounty.payGovernanceBounty(category, key, executor) returns (uint256) {} catch {}
        }
    }

    function rotationConsent(uint256 seat, address wallet) public view returns (bool) {
        (address owner,,,,,,, bool active) = membership.seats(seat);
        RotationApproval storage a = _rotationApprovals[seat][wallet];
        return seat > 1 && active && wallet != address(0) && block.timestamp < a.expiresAt
            && a.mandate == _rotationMandate(seat, owner, wallet);
    }
}

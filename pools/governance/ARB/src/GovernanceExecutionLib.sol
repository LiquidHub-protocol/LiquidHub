// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {GovernanceMembership} from "./GovernanceMembership.sol";
import {
    IGovernanceLifecycleRegistry,
    IApprovedPoolFactory,
    IPoolCatalogue,
    IGovernanceBountyRecipient
} from "./interfaces/IGovernanceIntegration.sol";
import {ElectorateSnapshots} from "./ElectorateSnapshots.sol";
import {GovernanceCapitalSnapshots} from "./GovernanceCapitalSnapshots.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {GovernanceTreasuryInstallationGuard, IPoolDossierValidator} from "./GovernanceTreasuryInstallationGuard.sol";
import {PoolCatalogue} from "./PoolCatalogue.sol";
import {TechnicalGovernance} from "./TechnicalGovernance.sol";
import {GovernanceBallotLib, IProposalValidity} from "./GovernanceBallotLib.sol";
import {IObjectivePoolSafety} from "./interfaces/IObjectivePoolSafety.sol";

interface IGovernanceChainExecution {
    function requestRetirement(bytes32 canonicalId, bytes32 decisionId, uint8 reason, bytes32 evidence, uint64 eta) external;
    function assertRetirementEvidence(bytes32 canonicalId,uint8 reason,bytes32 evidence) external view;
}

interface IClosedCatalogueValidation {
    function validateAction(T.Action action, bytes calldata payload) external view;
}

interface IGovernanceCatalogueExecution {
    function activatedInstallation(bytes32 id, address vault) external view returns (bytes32 modelId, uint8 profile);
}

interface IExposureInstallation {
    function addSource(address source, bytes32 instanceId) external;
}

interface ILocalVotingInstallation {
    function registerPool(address vault, address engine, address hedge, bytes32 modelId) external;
}

interface ICompanyVault {
    function owner() external view returns (address);
    function rangeManager() external view returns (address);
    function botModule() external view returns (address);
    function treasuryAddress() external view returns (address);
    function pauseController() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function commissionRate() external view returns (uint256);
    function totalShares() external view returns (uint256);
    function getPendingDepositsCount() external view returns (uint256);
    function feeRebate() external view returns (address);
}

interface ICompanyTreasury {
    function company() external view returns (address);
    function rescueSafe() external view returns (address);
    function configurationSealed() external view returns (bool);
    function governancePolicy() external view returns (address, address, address);
    function sourceOf(address actor) external view returns (address);
    function revenueSourceSealed(address source) external view returns (bool);
    function assetSealed(address token) external view returns (bool);
}

interface ICompanyRebate {
    function pool() external view returns (address);
    function feeCollector() external view returns (address);
    function governance() external view returns (address);
    function treasury() external view returns (address);
    function NORMAL_BPS() external view returns (uint256);
    function REBATE_BPS() external view returns (uint256);
}

interface ICapacityTier {
    function maxPoolTvlUsd() external view returns (uint64);
    function lastCapacityOrder() external view returns(uint64);
    function applyCapacityTier(uint8 tier,uint64 order) external;
}

interface ICompanyPause {
    function safe() external view returns (address);
}

interface IRemotePoolStatus {
    function activePoolsOnChain(uint256 chain) external view returns (uint256);
    function remotePoolChain(bytes32 id) external view returns (uint256);
    function isRemoteCanonicalActive(bytes32 id) external view returns (bool);
}
interface IFounderFactoryAdmission {
    function founderFactoryPhaseActive() external view returns (bool);
    function admissionRegistry() external view returns (address);
}
interface IFounderFactoryCandidate {
    function candidateChain(T.Action action, bytes calldata payload) external view returns (uint256);
}

/// @notice Linked once to the Governor: closed action vocabulary and exact
/// installation calls. No arbitrary target, selector, native value or calldata.
/// Delegate execution preserves the Governor as the only registry authority.
library GovernanceExecutionLib {
    using SafeERC20 for IERC20;
    event ProposalCreated(uint256 indexed proposalId, T.Action action, bytes32 indexed root, bytes32 dossierHash);

    /// Recheck the chain-local floor against the actual cap change, including Safe ceilings.
    function applyCapacityChange(IGovernanceLifecycleRegistry registry, address vault, uint8 tier, uint64 order)
        internal returns (address controller) {
        registry.recordCapacityChange(vault);
        controller = ICompanyVault(vault).pauseController();
        ICapacityTier capacity = ICapacityTier(controller);
        uint64 previous = capacity.maxPoolTvlUsd();
        capacity.applyCapacityTier(tier, order);
        if (capacity.maxPoolTvlUsd() < previous) registry.requireDepositFloor(vault);
    }

    function validatePoolPrerequisite(Dependencies memory d,T.Action action,bytes calldata payload,T.InstanceRequest calldata r)
        external view returns(bytes32) {
        if(!T.poolPrerequisite(action)) revert GovernanceBallotLib.InvalidProposal();
        GovernanceTreasuryInstallationGuard guard=PoolCatalogue(address(d.catalogue)).admissionRegistry().treasuryInstallationGuard();
        guard.assertPoolPrerequisite(address(d.catalogue),action,payload,r);
        return keccak256(abi.encode(r));
    }

    function createBallot(
        GovernanceBallotLib.State storage b,
        T.Action action,
        bytes memory payload,
        bytes32 dossierHash,
        uint256 proposer,
        uint256 recused,
        bool founderFactory
    ) external returns (uint256 id) {
        bytes32 base = keccak256(abi.encode(block.chainid, action, payload));
        // Both electorates may discuss the same dossier through the handover.
        // The catalogue still consumes each resource or instance only once.
        if (founderFactory) base = keccak256(abi.encode(bytes32("FOUNDER_FACTORY"), b.founderEpoch, base));
        bytes32 root = b.currentRoot[base];
        if (root == 0) root = base;
        TechnicalGovernance.Root storage previousRoot = b.roots[root];
        if (previousRoot.currentBallot != 0) {
            TechnicalGovernance.Proposal storage previous = b._proposals[previousRoot.currentBallot];
            // A local capacity change is atomic. A dispatched remote mandate can still be applied until its deadline.
            if (
                previous.result == TechnicalGovernance.Result.Pending
                    || previous.result == TechnicalGovernance.Result.Adopted
                    || (previous.result == TechnicalGovernance.Result.Executed
                        && (action != T.Action.SetPoolCapacity
                            || (abi.decode(payload, (uint256)) != block.chainid
                                && block.timestamp < T.capacityDeadline(previous.eta))))
                    || (previous.result == TechnicalGovernance.Result.Tie && previous.proposerSeat != proposer)
            ) revert GovernanceBallotLib.InvalidProposal();
            if (
                (previous.result == TechnicalGovernance.Result.Cancelled
                    || previous.result == TechnicalGovernance.Result.Invalidated
                    || previous.result == TechnicalGovernance.Result.ExecutionUnavailable)
                    && dossierHash == previous.dossierHash
            ) revert GovernanceBallotLib.InvalidProposal();
            root = keccak256(abi.encode(base, ++b.rootGeneration[base]));
            previousRoot.currentBallot = 0;
        }
        b.currentRoot[base] = root;
        TechnicalGovernance.Root storage r = b.roots[root];
        id = ++b.proposalCount;
        b.maintenanceIndex[id] = b.maintenanceProposals.length + 1;
        b.maintenanceProposals.push(id);
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        p.action = action;
        p.payload = payload;
        p.dossierHash = dossierHash;
        p.createdAt = uint64(block.timestamp);
        p.root = root;
        p.proposerSeat = proposer;
        p.founderFactory = founderFactory;
        if (founderFactory) b.founderBallotEpoch[id] = b.founderEpoch;
        if (proposer != 0) b.proposalAuthor[id] = msg.sender;
        p.recusedSeat = recused;
        r.currentBallot = id;
        emit ProposalCreated(id, action, root, dossierHash);
    }

    /// @notice Only exact, four-byte objective failures qualify. Unknown,
    /// empty, Panic, ABI or out-of-gas errors must remain unavailable evidence.
    function objectiveInvalidity(bytes calldata reason)external pure returns(bool result){
        if(reason.length!=4)return false;
        assembly("memory-safe") {
            switch shr(224,calldataload(reason.offset))
            case 0xee032808 { result:=1 } // InvalidProposal()
            case 0xc2074cbc { result:=1 } // InvalidDecision()
            case 0xbaf3f0f7 { result:=1 } // InvalidState()
            case 0x123f9418 { result:=1 } // InvalidPublication()
            case 0xc9779e3c { result:=1 } // InvalidEvidence()
            case 0x203d82d8 { result:=1 } // Expired()
            case 0x7951357e { result:=1 } // Suspended()
            case 0x82b42900 { result:=1 } // Unauthorized()
        }
    }

    function publicationFingerprint(T.ModelPublication memory p) public pure returns (bytes32) {
        return keccak256(abi.encode(p.chainId, p.protocolId, p.factoryCodeHash, p.validatorCodeHash,
            p.templateRoot, p.economicHash, p.configurationDomain, p.profile));
    }

    function recordModelPublication(
        PoolCatalogue.PublishedModel storage model, T.ModelPublication calldata p,
        bool published, bytes32 factoryHash, uint64 admission,
        mapping(bytes32 => bytes32[]) storage groups, mapping(address => bytes32[]) storage families,
        mapping(uint256 => uint8) storage profiles, bytes32[] storage modelIds
    ) external
    {
        assertModelPublication(p, published, factoryHash);
        model.publication = p;
        model.admission = admission;
        model.admitted = true;
        groups[_modelGroup(p.chainId, p.protocolId, p.profile)].push(p.modelId);
        families[p.factory].push(p.modelId);
        profiles[p.chainId] |= uint8(1 << uint8(p.profile));
        modelIds.push(p.modelId);
        emit PoolCatalogue.ModelPublished(p.modelId, p.technicalFingerprint, p.factory, p.profile);
        emit PoolCatalogue.AdmissionChanged(p.modelId, p.factory, true, admission);
    }

    function assertModelPublication(T.ModelPublication calldata p, bool published, bytes32 factoryHash)
        public view
    {
        if (!published || p.factoryCodeHash != factoryHash || p.factory.codehash != factoryHash
            || p.validator.code.length == 0 || p.validator.codehash != p.validatorCodeHash
            || p.templateRoot == 0 || p.configurationDomain == 0 || p.economicHash == 0
            || p.chainId == 0 || p.protocolId == 0
            || p.technicalFingerprint != publicationFingerprint(p)
            || IApprovedPoolFactory(p.factory).protocolId() != p.protocolId
            || IApprovedPoolFactory(p.validator).protocolId() != p.protocolId) revert PoolCatalogue.InvalidPublication();
        // The factory checks this equality when an installation starts. Check
        // it before publication too, so an unusable model cannot occupy one
        // of the bounded catalogue slots.
        if (_validatorDomain(p.validator) != p.configurationDomain) {
            revert PoolCatalogue.InvalidPublication();
        }
    }

    function _modelGroup(uint256 chainId, bytes32 protocol, T.Profile profile) private pure returns (bytes32) {
        return keccak256(abi.encode(chainId, protocol, profile));
    }

    function untrackModel(
        mapping(bytes32 => bytes32[]) storage groups, mapping(address => bytes32[]) storage families,
        T.ModelPublication storage p
    ) external {
        _removeModel(groups[_modelGroup(p.chainId, p.protocolId, p.profile)], p.modelId);
        _removeModel(families[p.factory], p.modelId);
    }

    function _removeModel(bytes32[] storage list, bytes32 id) private {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == id) {
                list[i] = list[list.length - 1];
                list.pop();
                return;
            }
        }
    }

    function _validatorDomain(address validator) private view returns (bytes32 domain) {
        bytes4 selector = bytes4(keccak256("configurationDomain()"));
        bool ok;
        uint256 size;
        assembly ("memory-safe") {
            let scratch := mload(0x40)
            mstore(scratch, selector)
            ok := staticcall(100000, validator, scratch, 4, scratch, 32)
            size := returndatasize()
            domain := mload(scratch)
        }
        if (!ok || size != 32) revert PoolCatalogue.InvalidPublication();
    }

    struct Project {
        bytes32 terms;
        address sponsor;
        address executor;
        address token;
        uint128 budget;
        uint64 expiresAt;
        uint8 topic;
        bool accepted;
        bool consumed;
    }

    struct Review {
        uint256 snapshot;
        uint256 quorum;
        uint256 yes;
        uint256 no;
        uint64 end;
        uint8 result; // 0 unused, 1 voting, 2 cancelled, 3 rejected
        bytes32 reason;
        uint256 capitalQuorum;
        uint256 capitalYes;
        uint256 capitalNo;
    }

    struct PolicyState {
        address fundingToken;
        bytes32[] projectIds;
        mapping(bytes32 => Project) projects;
        mapping(bytes32 => Review) reviews;
        mapping(bytes32 => mapping(bytes32 => uint8)) challengeSupports;
        mapping(bytes32 => mapping(bytes32 => mapping(uint256 => bool))) supportedChallenge;
        mapping(bytes32 => mapping(uint256 => bool)) challengeVoted;
        bytes32[] fundedProjectIds;
        mapping(bytes32 => uint256) fundedProjectIndex;
    }
    event DevelopmentFunded(
        bytes32 indexed projectId,
        address indexed sponsor,
        address indexed executor,
        bytes32 terms,
        uint256 budget,
        uint64 expiresAt
    );
    event DevelopmentAccepted(bytes32 indexed projectId);
    event DevelopmentSettled(bytes32 indexed projectId, address indexed recipient, uint256 amount);
    event ChallengeSupported(uint256 indexed proposalId, bytes32 indexed reason, uint256 indexed seat, uint8 count);
    event ChallengeOpened(uint256 indexed proposalId, bytes32 indexed reason, uint64 end, uint256 quorum);
    event ChallengeVote(bytes32 indexed root, uint256 indexed seat, bool cancel);
    event ChallengeResolved(bytes32 indexed root, bool cancelled);
    event RetirementSecurityReason(bytes32 indexed decision, bytes32 indexed target, uint8 reason, bytes32 evidence);

    struct Dependencies {
        GovernanceMembership membership;
        IGovernanceLifecycleRegistry registry;
        IPoolCatalogue catalogue;
        address exposure;
        address voting;
        address gateway;
        ElectorateSnapshots snapshots;
        IGovernanceBountyRecipient bounty;
        bool installed;
        IObjectivePoolSafety safety;
    }
    error InvalidDecision();

    /// @dev A waived order creates no debt. An executed decision charges the frozen electorate in bounded pages.
    function closeAttendanceRecords(GovernanceBallotLib.State storage b, ElectorateSnapshots snapshots,
        uint256 id, uint256 maximum, bool invalid) external {
        TechnicalGovernance.Proposal storage p = b._proposals[id];
        if (!invalid) {
            // A historical financial read may be temporarily unavailable. Executing an
            // adopted decision remains possible and this exact page can be retried publicly.
            try snapshots.recordMisses(b.proposalSnapshots[id], p.order, p.end, b.attendanceCursor[id], maximum)
                returns (uint256 next, bool done) {
                b.attendanceCursor[id] = next;
                if (!done) return;
            } catch { return; }
        }
        snapshots.closeOrder(p.order);
        b.closedTechnicalCount = p.order;
        b.roots[p.root].attendanceClosed = true;
    }

    function executeAction(
        Dependencies memory d,
        T.Action action,
        bytes memory payload,
        bytes32 decision,
        uint64 eta,
        uint64 order
    ) external returns (uint256 admittedSeat) {
        if (T.companyCodeAction(action)) revert InvalidDecision();
        if (action == T.Action.Admission || action == T.Action.Readmission) {
            revert InvalidDecision(); // Reserved historical enum positions.
        } else if (action == T.Action.RetirePool) {
            (address vault, uint8 reason, bytes32 evidence) = abi.decode(payload, (address, uint8, bytes32));
            if (_validateLocalRetirement(d, vault, reason, evidence)) {
                d.safety.ratifyPrincipalDrain(vault, evidence);
            } else {
                // Reserve and retire atomically, without borrowing another decision's slot.
                d.registry.reserveClosure(vault, decision);
                d.registry.governanceRetire(vault, decision);
            }
            emit RetirementSecurityReason(decision, bytes32(uint256(uint160(vault))), reason, evidence);
        } else if (
            action == T.Action.RecoverWallet || action == T.Action.RevokeAndReplace
                || action == T.Action.RetireChainReceiver
        ) {
            // Keep enum values stable. Seats use personal recovery; code
            // arbitrary receiver retirement remains unavailable.
            revert InvalidDecision();
        } else if (action == T.Action.RetireRemotePool) {
            if (d.gateway == address(0)) revert InvalidDecision();
            (bytes32 target, uint8 reason, bytes32 evidence) = abi.decode(payload, (bytes32, uint8, bytes32));
            _securityReason(reason, evidence);
            IGovernanceChainExecution(d.gateway).assertRetirementEvidence(target,reason,evidence);
            IGovernanceChainExecution(d.gateway).requestRetirement(target, decision, reason, evidence, eta);
        } else if (action == T.Action.SetPoolCapacity) {
            (uint256 chain, bytes32 pool, uint8 tier) = abi.decode(payload, (uint256, bytes32, uint8));
            if (chain == block.chainid) applyCapacityChange(d.registry, address(uint160(uint256(pool))), tier, order);
        } else if (action != T.Action.Orientation && action != T.Action.Development) {
            d.catalogue.applyGovernanceAction(action, payload, decision, eta);
        }
        return admittedSeat; // No action in the current vocabulary admits a member.
    }

    function hasEligibleSeats(address governance, uint256[100] memory ids) internal view returns (bool) {
        return TechnicalGovernance(governance).electorateSnapshots().capitalSnapshots().hasEligibleSeats(ids);
    }


    /// Verify the model's published dossier independently of dependency registration.
    function validateDependencyDossier(T.ModelPublication storage model, bytes storage raw) internal view {
        if (raw.length == 0) revert InvalidDecision();
        IPoolDossierValidator validator = IPoolDossierValidator(model.validator);
        try validator.dossierConfigurationValid(raw, model.profile) returns (bool valid) {
            if (!valid) revert InvalidDecision();
        } catch { revert GovernanceTreasuryInstallationGuard.DossierReadUnavailable(); }
        try validator.configurationSummary(raw) returns (
            bytes32 instance, bytes32 modelId, uint24 fee, bytes32 calibration, bytes32 economics
        ) {
            if (instance == 0 || modelId != model.modelId || calibration == 0 || economics == 0
                || fee == 0 || fee > (model.profile == T.Profile.EXPOSED ? 3000 : 1000)) revert InvalidDecision();
        } catch { revert GovernanceTreasuryInstallationGuard.DossierReadUnavailable(); }
    }

    function validateAction(Dependencies memory d, T.Action action, bytes calldata payload, uint64 order)
        external
        view
        returns (uint256 recused)
    {
        if (T.companyCodeAction(action)) revert InvalidDecision();
        if (
            action == T.Action.Admission || action == T.Action.Readmission
                || action == T.Action.RetireChainReceiver
        ) revert InvalidDecision();
        if (action == T.Action.RetirePool) {
            if (payload.length != 96) revert InvalidDecision();
            (address vault, uint8 reason, bytes32 evidence) = abi.decode(payload, (address, uint8, bytes32));
            _validateLocalRetirement(d, vault, reason, evidence);
        } else if (action == T.Action.RecoverWallet || action == T.Action.RevokeAndReplace) {
            revert InvalidDecision();
        } else if (action == T.Action.SetPoolCapacity) {
            d.snapshots.validateCapacity(payload, order);
        } else if (action == T.Action.Orientation) {
            if (payload.length != 32 || abi.decode(payload, (bytes32)) == bytes32(0)) revert InvalidDecision();
        } else if (action == T.Action.Development) {
            if (payload.length != 64) revert InvalidDecision();
        } else if (action == T.Action.RetireRemotePool) {
            if (payload.length != 96) revert InvalidDecision();
            (bytes32 target, uint8 reason, bytes32 evidence) = abi.decode(payload, (bytes32, uint8, bytes32));
            _securityReason(reason, evidence);
            if(d.gateway==address(0))revert InvalidDecision();
            IGovernanceChainExecution(d.gateway).assertRetirementEvidence(target,reason,evidence);
            if (
                target == bytes32(0) || IRemotePoolStatus(address(d.registry)).activePoolsOnChain(IRemotePoolStatus(address(d.registry)).remotePoolChain(target)) <= 5
                    || !IRemotePoolStatus(address(d.registry)).isRemoteCanonicalActive(target)
            ) revert InvalidDecision();
        } else {
            IClosedCatalogueValidation(address(d.catalogue)).validateAction(action, payload);
        }
        return recused; // Personal seat changes cannot be proposed.
    }

    function _securityReason(uint8 reason, bytes32 evidence) private pure {
        if (reason < 1 || reason > 3 || evidence == bytes32(0)) revert InvalidDecision();
    }

    function _validateLocalRetirement(Dependencies memory d, address vault, uint8 reason, bytes32 evidence)
        private view returns (bool ratifyDrain)
    {
        _securityReason(reason, evidence);
        if (d.registry.isCanonicalActive(vault)) {
            if (IRemotePoolStatus(address(d.registry)).activePoolsOnChain(block.chainid) <= 5) revert InvalidDecision();
        } else {
            // The registry can establish that a retirement is moot even when the stopped pool
            // cannot produce live evidence. Historical principal drains retain their proof checks.
            if (reason != 1 || !_safetyClosed(d, vault) || !d.safety.isPrincipalDrain(vault, evidence)) {
                revert InvalidDecision();
            }
            ratifyDrain = true;
        }
        d.safety.assertEvidence(vault, reason, evidence);
    }

    function _safetyClosed(Dependencies memory d,address vault) private view returns(bool){
        bytes4 selector = bytes4(keccak256("governancePools(address)"));
        address registryAddress = address(d.registry);
        bool ok;
        uint256 size;
        uint256 lifecycle;
        uint256 counted;
        uint256 safetyClosed;
        assembly ("memory-safe") {
            let scratch := mload(0x40)
            mstore(scratch, selector)
            mstore(add(scratch, 4), vault)
            ok := staticcall(gas(), registryAddress, scratch, 36, scratch, 224)
            size := returndatasize()
            lifecycle := mload(add(scratch, 128))
            counted := mload(add(scratch, 160))
            safetyClosed := mload(add(scratch, 192))
        }
        if (!ok || size != 224 || lifecycle > 2 || counted > 1 || safetyClosed > 1) {
            revert GovernanceBallotLib.ValidationUnavailable();
        }
        return safetyClosed == 1 && counted == 0 && lifecycle == 1;
    }

    /// @notice Voluntary project budget only; never withdraws pool Treasury funds.
    function fundProject(
        PolicyState storage s,
        bytes32 terms,
        address executor,
        uint128 budget,
        uint64 expiry,
        uint8 topic
    ) external returns (bytes32 id) {
        if (
            terms == 0 || executor == address(0) || topic < 1 || topic > 6 || expiry < block.timestamp + 14 days
                || expiry > block.timestamp + 365 days || s.fundingToken.code.length == 0
        ) revert InvalidDecision();
        id = keccak256(abi.encode(block.chainid, address(this), msg.sender, terms, executor, budget, topic));
        if (s.projects[id].sponsor != address(0)) revert InvalidDecision();
        IERC20 token = IERC20(s.fundingToken);
        uint256 beforeBalance = token.balanceOf(address(this));
        if (budget != 0) token.safeTransferFrom(msg.sender, address(this), budget);
        if (token.balanceOf(address(this)) != beforeBalance + budget) revert InvalidDecision();
        s.projects[id] = Project(terms, msg.sender, executor, address(token), budget, expiry, topic, false, false);
        s.projectIds.push(id);
        if (budget != 0) {
            s.fundedProjectIndex[id] = s.fundedProjectIds.length + 1;
            s.fundedProjectIds.push(id);
        }
        emit DevelopmentFunded(id, msg.sender, executor, terms, budget, expiry);
    }

    function acceptProject(PolicyState storage s, bytes32 id) external {
        Project storage p = s.projects[id];
        if (msg.sender != p.executor || p.consumed || p.accepted || block.timestamp >= p.expiresAt) {
            revert InvalidDecision();
        }
        p.accepted = true;
        emit DevelopmentAccepted(id);
    }

    function refundProject(PolicyState storage s, bytes32 id) external {
        Project storage p = s.projects[id];
        if (p.sponsor == address(0) || p.consumed || block.timestamp < p.expiresAt) revert InvalidDecision();
        p.consumed = true;
        _settleProject(s, id, p, p.sponsor);
    }

    function validatePolicy(PolicyState storage s, T.Action action, bytes calldata payload) external view {
        if (action != T.Action.Development) return;
        (bytes32 id, bytes32 terms) = abi.decode(payload, (bytes32, bytes32));
        Project storage p = s.projects[id];
        if (!p.accepted || p.consumed || p.terms != terms || block.timestamp >= p.expiresAt) revert InvalidDecision();
    }

    function settleProject(PolicyState storage s, bytes calldata payload) external {
        (bytes32 id, bytes32 terms) = abi.decode(payload, (bytes32, bytes32));
        Project storage p = s.projects[id];
        if (!p.accepted || p.consumed || p.terms != terms || block.timestamp >= p.expiresAt) revert InvalidDecision();
        p.consumed = true;
        _settleProject(s, id, p, p.executor);
    }

    function _settleProject(PolicyState storage s, bytes32 id, Project storage p, address recipient) private {
        if (p.budget != 0) {
            _removeFundedProject(s, id);
            IERC20(p.token).safeTransfer(recipient, p.budget);
        }
        emit DevelopmentSettled(id, recipient, p.budget);
    }

    function _removeFundedProject(PolicyState storage s, bytes32 id) private {
        uint256 index = s.fundedProjectIndex[id];
        if (index == 0) revert InvalidDecision();
        uint256 last = s.fundedProjectIds.length;
        if (index != last) {
            bytes32 moved = s.fundedProjectIds[last - 1];
            s.fundedProjectIds[index - 1] = moved;
            s.fundedProjectIndex[moved] = index;
        }
        s.fundedProjectIds.pop();
        delete s.fundedProjectIndex[id];
    }

    /// The notice, the voting deadline (including any extension) and a single
    /// fixed challenge window are the only clocks. Late maintenance never restarts one.
    function decisionDeadline(TechnicalGovernance.Proposal storage p, PolicyState storage s, uint64 end)
        external view returns (uint64)
    {
        if (p.action == T.Action.Orientation || end == 0) return 0;
        if (p.eta == 0) {
            uint64 reviewEnd = s.reviews[p.root].end;
            uint64 overlap = reviewEnd > end ? reviewEnd - end : 0;
            return end + 14 days + (overlap > 72 hours ? uint64(72 hours) : overlap);
        }
        if (p.action == T.Action.RetirePool || p.action == T.Action.RetireRemotePool
            || p.action == T.Action.CancelInstance) return p.eta + 7 days;
        if (p.action == T.Action.ApproveDossierDependencies) return p.eta + 14 days;
        uint64 cutoff = p.eta + 30 days;
        if (p.action == T.Action.Development) {
            (bytes32 project,) = abi.decode(p.payload, (bytes32, bytes32));
            uint64 funding = s.projects[project].expiresAt;
            if (funding < cutoff) return funding;
        }
        if (p.action == T.Action.AuthorizeInstance) {
            T.InstanceRequest memory request = abi.decode(p.payload, (T.InstanceRequest));
            return PoolCatalogue(address(TechnicalGovernance(address(this)).catalogue())).startDeadline(request.modelId, p.eta);
        }
        return cutoff;
    }

    function supportChallenge(
        PolicyState storage s,
        TechnicalGovernance.Proposal storage p,
        uint256 id,
        ElectorateSnapshots snapshots,
        uint256 snapshotId,
        uint256 seat,
        bytes32 reason
    ) external {
        if (
            p.start == 0
                || (p.result != TechnicalGovernance.Result.Pending && p.result != TechnicalGovernance.Result.Adopted)
                || (p.result == TechnicalGovernance.Result.Adopted && block.timestamp >= p.eta)
                || s.reviews[p.root].result != 0 || reason == 0 || !snapshots.eligibleSeat(snapshotId, seat)
        ) revert InvalidDecision();
        (bool complete, uint256 n,,) = snapshots.status(snapshotId);
        if (!complete || s.supportedChallenge[p.root][reason][seat]) revert InvalidDecision();
        s.supportedChallenge[p.root][reason][seat] = true;
        uint8 count = ++s.challengeSupports[p.root][reason];
        emit ChallengeSupported(id, reason, seat, count);
        if (count == 2) {
            uint256 q = (n * 60 + 99) / 100;
            uint256 cq = p.action == T.Action.Orientation ? 0 : snapshots.capitalSnapshots().quorum(snapshotId, true);
            s.reviews[p.root] = Review(snapshotId, q < 2 ? 2 : q, 0, 0, uint64(block.timestamp + 72 hours), 1, reason, cq, 0, 0);
            if (p.result == TechnicalGovernance.Result.Adopted || p.action == T.Action.ApproveDossierDependencies) snapshots.setAdoptedReview(p.order, true);
            // Fix the new notice at challenge opening so a delayed resolution cannot revive an expired mandate.
            if (p.result == TechnicalGovernance.Result.Adopted) {
                p.eta = s.reviews[p.root].end + 48 hours;
            }
            emit ChallengeOpened(id, reason, uint64(block.timestamp + 72 hours), q < 2 ? 2 : q);
        }
    }

    function voteChallenge(
        PolicyState storage s,
        bytes32 root,
        ElectorateSnapshots snapshots,
        uint256 seat,
        bool cancel
    ) external {
        Review storage r = s.reviews[root];
        if (
            r.result != 1 || block.timestamp >= r.end || s.challengeVoted[root][seat]
                || !snapshots.eligibleSeat(r.snapshot, seat)
        ) revert InvalidDecision();
        s.challengeVoted[root][seat] = true;
        if (r.capitalQuorum != 0) {
            snapshots.castCapitalVote(r.snapshot, seat, cancel ? 1 : 2, true);
            uint256 weight = snapshots.capitalSnapshots().weight(r.snapshot, seat);
            if (cancel) r.capitalYes += weight; else r.capitalNo += weight;
        }
        if (cancel) ++r.yes;
        else ++r.no;
        emit ChallengeVote(root, seat, cancel);
    }

    function resolveChallenge(PolicyState storage s, bytes32 root) external returns (bool cancelled) {
        Review storage r = s.reviews[root];
        if (r.result != 1 || block.timestamp < r.end) revert InvalidDecision();
        cancelled = r.yes + r.no >= r.quorum && r.yes > r.no
            && (r.capitalQuorum == 0 || (r.capitalYes + r.capitalNo >= r.capitalQuorum && r.capitalYes > r.capitalNo));
        r.result = cancelled ? 2 : 3;
        emit ChallengeResolved(root, cancelled);
    }

    /// @dev Kept in the already-linked execution library to retain Governor bytecode headroom.
    function finalizeResult(
        TechnicalGovernance.Proposal storage p,
        Dependencies memory d,
        bool invalid,
        uint256 snapshotId,
        uint256 proposalId
    )
        external
        returns (bool)
    {
        // The temporary founder ballot has one seat and no capital vote.
        // Its action still passes every catalogue, Safe and execution check.
        bool binding = p.action != T.Action.Orientation && !p.founderFactory;
        GovernanceCapitalSnapshots.Snapshot memory c;
        uint256 cq;
        if (binding) { c = d.snapshots.capitalSnapshots().snapshot(snapshotId); cq = d.snapshots.capitalSnapshots().quorum(snapshotId, uint8(p.action) >= uint8(T.Action.RecoverWallet)); }
        if (invalid) {
            p.result = TechnicalGovernance.Result.Rejected;
        } else if (p.yes + p.no < p.quorum || (binding && (!c.valid || !c.complete || cq == 0 || c.yes + c.no < cq))) {
            p.result = TechnicalGovernance.Result.NoQuorum;
        } else if (p.yes < p.no || (binding && c.yes < c.no)) {
            p.result = TechnicalGovernance.Result.Rejected;
        } else if (p.yes == p.no || (binding && c.yes == c.no)) {
            p.result = TechnicalGovernance.Result.Tie;
        } else if (p.yes > p.no) {
            p.result = TechnicalGovernance.Result.Adopted;
            p.eta = uint64(block.timestamp) + 48 hours;
        } else {
            p.result = TechnicalGovernance.Result.Rejected;
        }
        p.finalizedAt = uint64(block.timestamp);
        if (p.order != 0 && p.action != T.Action.Orientation
            && (p.result == TechnicalGovernance.Result.Adopted || p.result == TechnicalGovernance.Result.Tie)) {
            // Count the vote even during a validator outage. Only an affirmative validation can
            // reserve a closure or earn the finalization bounty. Execution checks again.
            bytes memory query = abi.encodeCall(IProposalValidity.assertDecisionValid, (proposalId));
            uint256 probeGas = GovernanceBallotLib.VALIDITY_GAS;
            if (gasleft() < probeGas + probeGas / 63 + 400_000) revert GovernanceBallotLib.ValidationUnavailable();
            bool available;
            assembly ("memory-safe") {
                available := staticcall(probeGas, address(), add(query, 32), mload(query), 0, 0)
            }
            if (!available) return false;
        }
        if (p.result == TechnicalGovernance.Result.Adopted && p.action == T.Action.RetirePool) {
            (address vault,,) = abi.decode(p.payload, (address, uint8, bytes32));
            try d.registry.reserveClosure(vault, keccak256(abi.encode(address(this), proposalId, p.root))) {} catch {}
        }
        return true;
    }

    function registerBootstrap(
        Dependencies memory d,
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 version
    ) external {
        d.registry.registerBootstrapVault(vault, engine, hedge, modelId, profile, protocolId, version);
        IExposureInstallation(d.exposure).addSource(vault, bytes32(0));
        ILocalVotingInstallation(d.voting).registerPool(vault, engine, hedge, modelId);
        d.safety.registerPoolForFamily(vault,engine,hedge,profile,protocolId);
    }

    function installApproved(
        Dependencies memory d,
        bytes32 instanceId,
        address vault,
        address engine,
        address hedge,
        bytes32 protocolId,
        uint32 version
    ) external {
        (bytes32 modelId, uint8 profile) =
            IGovernanceCatalogueExecution(address(d.catalogue)).activatedInstallation(instanceId, vault);
        PoolCatalogue(address(d.catalogue)).assertGovernedEconomics(
            address(d.registry),address(d.bounty),vault,engine,hedge,instanceId);
        d.registry.installApprovedVault(vault, engine, hedge, modelId, profile, protocolId, version);
        IExposureInstallation(d.exposure).addSource(vault, instanceId);
        ILocalVotingInstallation(d.voting).registerPool(vault, engine, hedge, modelId);
        d.safety.registerPoolForFamily(vault,engine,hedge,profile,protocolId);
    }

    /// @notice Permanent company path: no catalogue admission, factory or vote.
    /// Existing sources and immutable pool links cannot be overwritten.
    function installCompany(
        Dependencies memory d,
        address founder,
        address vault,
        address engine,
        address hedge,
        bytes32 modelId,
        uint8 profile,
        bytes32 protocolId,
        uint32 version
    ) external returns (bytes32 binding) {
        (address treasury, address rebate) = PoolCatalogue(address(d.catalogue)).admissionRegistry().treasuryInstallationGuard()
            .assertManualPool(TechnicalGovernance(address(this)), founder, vault, engine, hedge, protocolId, profile);
        d.registry.installApprovedVault(vault, engine, hedge, modelId, profile, protocolId, version);
        IExposureInstallation(d.exposure).addSource(vault, bytes32(0));
        ILocalVotingInstallation(d.voting).registerPool(vault, engine, hedge, modelId);
        d.safety.registerPoolForFamily(vault,engine,hedge,profile,protocolId);
        binding = keccak256(
            abi.encode(
                block.chainid,
                vault,
                vault.codehash,
                engine,
                engine.codehash,
                hedge,
                modelId,
                profile,
                protocolId,
                version,
                treasury,
                rebate
            )
        );
    }

    /// The caller validates the request and checks the slot is unused before recording it.
    function recordInstanceAuthorization(
        T.InstanceAuthorization storage authorization, T.InstanceRequest calldata request,
        bytes32 decisionId, uint64 eta, uint64 modelAdmission, uint64 factoryAdmission, uint64 receiverAdmission
    ) external {
        authorization.request = request;
        authorization.decisionId = decisionId;
        authorization.eta = eta;
        authorization.modelAdmission = modelAdmission;
        authorization.factoryAdmission = factoryAdmission;
        authorization.receiverAdmission = receiverAdmission;
        authorization.state = T.InstanceState.Available;
    }

    function validateInstanceRequest(
        mapping(bytes32 => PoolCatalogue.PublishedModel) storage models,
        mapping(address => PoolCatalogue.Factory) storage factories,
        mapping(bytes32 => T.InstanceAuthorization) storage authorizations,
        mapping(bytes32 => bytes) storage configurations,
        mapping(uint256 => address) storage receivers,
        mapping(uint256 => bytes32) storage receiverHashes,
        T.InstanceRequest memory request,
        bool active
    ) external view {
        PoolCatalogue.PublishedModel storage m = models[request.modelId];
        PoolCatalogue.Factory storage f = factories[m.publication.factory];
        if (
            authorizations[request.instanceId].state != T.InstanceState.None || request.instanceId == bytes32(0)
                || m.publication.modelId == bytes32(0) || m.retired || !f.published || f.retired
                || m.publication.validator.codehash != m.publication.validatorCodeHash
                || m.publication.factory.codehash != m.publication.factoryCodeHash
                || (active && (!m.admitted || !f.admitted))
                || request.chainId != m.publication.chainId || configurations[request.configurationHash].length == 0
                || request.configurationHash == bytes32(0) || request.economicHash != m.publication.economicHash
                || request.installationHash == bytes32(0) || PoolCatalogue(address(this)).isQuarantined(request.modelId)
                || request.evidenceDigest == bytes32(0) || request.dexFeePips == 0
                || request.dexFeePips > (m.publication.profile == T.Profile.EXPOSED ? 3000 : 1000)
                || (active && request.chainId != block.chainid
                    && (receivers[request.chainId] == address(0)
                        || receivers[request.chainId].codehash != receiverHashes[request.chainId]))
        ) revert PoolCatalogue.InvalidPublication();
        PoolCatalogue(address(this)).admissionRegistry().treasuryInstallationGuard().assertInstanceDossier(
            m.publication.validator, m.publication.factory, m.publication.templateRoot, m.publication.profile,
            configurations[request.configurationHash], request,active && request.chainId == block.chainid
        );
    }
}

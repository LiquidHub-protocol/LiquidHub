// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceTypes as T} from "./GovernanceTypes.sol";
import {PoolCatalogue,IProtectionGovernance} from "./PoolCatalogue.sol";
import {PoolExternalAddressReview} from "./PoolExternalAddressReview.sol";
import {ElectorateSnapshots} from "./ElectorateSnapshots.sol";
import {IObjectivePoolSafety} from "./interfaces/IObjectivePoolSafety.sol";

interface IModelProtectionContext {
    function registry() external view returns (address);
    function safetyVerifier() external view returns (IObjectivePoolSafety);
    function chainGateway() external view returns (address);
}

interface IModelProtectionRegistry {
    function governancePools(address vault)
        external view returns (address, address, bytes32, uint8, uint8, bool, bool);
    function remotePools(bytes32 canonicalId)
        external view returns (uint256, address, bytes32, bytes32, uint64, uint8, bool);
}

interface IModelProtectionGateway {
    function assertRetirementEvidence(bytes32 canonicalId, uint8 reason, bytes32 evidence) external view;
}

/// @notice Objective incident and route checks for a temporary collective stop.
/// @dev Kept separate from the catalogue to preserve its deployment bytecode margin.
library GovernanceCatalogueSafetyLib {
    error InvalidDecision();
    uint256 private constant MAX_CONTINUITY_SCAN = 32;
    event ProtectionStarted(bytes32 indexed fingerprint,uint64 startedAt,uint64 endedAt);

    /// @dev Called through the already linked library from the catalogue
    /// constructor. CREATE retains the catalogue as the immutable parent.
    function createExternalAddressReview(address founder) external returns(PoolExternalAddressReview){
        return new PoolExternalAddressReview(founder);
    }

    function setQuarantine(mapping(bytes32=>bool) storage quarantined,bytes32 id,bool blocked,bool governed) external {
        PoolCatalogue catalogue=PoolCatalogue(address(this));
        PoolExternalAddressReview review=catalogue.externalAddressReview();
        if(governed) {
            if(!blocked)revert PoolCatalogue.Unauthorized();
            (bytes32 family,uint64 until)=catalogue.admissionRegistry().quarantine(id);
            review.recordModelHold(1,family,until);
        }else{
            quarantined[id]=blocked;
            review.recordModelHold(0,id,blocked ? 1 : 0);
        }
    }

    function recordProtectionApproval(
        mapping(bytes32 => PoolCatalogue.PublishedModel) storage models,
        mapping(bytes32 => PoolCatalogue.Protection) storage protections,
        mapping(bytes32 => mapping(uint256 => uint256)) storage approvedEpoch,
        mapping(bytes32 => uint256) storage incidentApprovals,
        address governance, bool sealedInstallation, bytes32 modelId, uint64 window, bytes32 subject, uint8 reason, bytes32 evidence, bytes32 alternative
    ) external {
        IProtectionGovernance g = IProtectionGovernance(governance);
        if (!sealedInstallation || !g.isEligibleMember(msg.sender)) revert PoolCatalogue.Unauthorized();
        uint256 seat = g.memberSeat(msg.sender);
        PoolCatalogue.PublishedModel storage model = models[modelId];
        if (!model.admitted || model.retired) revert PoolCatalogue.InvalidPublication();
        bytes32 fingerprint = model.publication.technicalFingerprint;
        PoolCatalogue.Protection storage p = protections[fingerprint];
        if (p.used) revert PoolCatalogue.InvalidState();
        ElectorateSnapshots snapshots = ElectorateSnapshots(g.electorateSnapshots());
        // A definitive invalidation starts a new round. An unavailable proof reader
        // reverts, preserving the current round and every approval already recorded.
        if (p.openedAt == 0 || block.timestamp >= uint256(p.openedAt) + window
            || !snapshots.financialValid(p.snapshotId)) {
            p.modelId = modelId;
            p.snapshotId = g.createProtectionSnapshot();
            if (!snapshots.financialValid(p.snapshotId)) revert PoolCatalogue.InvalidState();
            p.openedAt = uint64(block.timestamp);
            p.electorate = 0;
            p.approvals = 0;
            p.snapshotBlock = uint64(block.number);
            ++p.epoch;
        }
        if (p.modelId != modelId) revert PoolCatalogue.InvalidState();
        if (!snapshots.eligibleSeat(p.snapshotId, seat))
            revert PoolCatalogue.Unauthorized();
        if (approvedEpoch[fingerprint][seat] == p.epoch) revert PoolCatalogue.InvalidState();
        approvedEpoch[fingerprint][seat] = p.epoch;
        _assertIncident(governance, model.publication.chainId, modelId, subject, reason, evidence);
        bytes32 dossier = keccak256(abi.encode(modelId, p.epoch, subject, reason, evidence, alternative));
        uint256 count = ++incidentApprovals[dossier];
        if (count > p.approvals) {
            p.approvals = count;
            p.alternative = alternative;
            p.subject = subject;
            p.reason = reason;
            p.evidence = evidence;
        }
        emit PoolCatalogue.ProtectionApproved(fingerprint, seat, count, p.electorate / 2 + 1);
    }

    function tryProtection(
        mapping(bytes32 => PoolCatalogue.PublishedModel) storage models,
        mapping(address => PoolCatalogue.Factory) storage factories,
        mapping(bytes32 => bytes32[]) storage groups,
        mapping(uint256 => address) storage receivers,
        mapping(uint256 => bytes32) storage hashes,
        mapping(bytes32 => PoolCatalogue.Protection) storage protections,
        mapping(bytes32 => bytes32) storage witnesses,
        bytes32 modelId,bytes32 alternative,address governance,bytes32 subject,uint8 reason,bytes32 evidence,uint64 duration
    ) external {
        T.ModelPublication storage target=models[modelId].publication;
        PoolCatalogue.Protection storage p=protections[target.technicalFingerprint];
        ElectorateSnapshots snapshots=ElectorateSnapshots(IProtectionGovernance(governance).electorateSnapshots());
        ElectorateSnapshots.Snapshot memory snap=snapshots.snapshot(p.snapshotId);
        if(!snap.complete)return;
        p.electorate=snap.eligible;
        if(p.used||snap.totalEligible<3||p.approvals<=p.electorate/2)return;
        if (!snapshots.financialValid(p.snapshotId)) revert PoolCatalogue.InvalidState();
        if (p.subject != subject || p.reason != reason || p.evidence != evidence
            || (p.alternative != 0 && p.alternative != alternative)) revert PoolCatalogue.InvalidState();
        bytes32 group=keccak256(abi.encode(target.chainId,target.protocolId,target.profile));
        if(alternative==0&&groups[group].length>MAX_CONTINUITY_SCAN)return;
        assertProtectionContinuity(models,factories,groups,receivers,hashes,protections,witnesses,
            modelId,alternative,governance,subject,reason,evidence);
        p.used=true;
        p.startedAt=uint64(block.timestamp);
        p.endedAt=p.startedAt+duration;
        PoolCatalogue(address(this)).externalAddressReview().recordModelHold(2,target.technicalFingerprint,p.endedAt);
        emit ProtectionStarted(target.technicalFingerprint,p.startedAt,p.endedAt);
    }

    function _usable(
        PoolCatalogue.PublishedModel storage model,
        PoolCatalogue.Factory storage factory,
        PoolCatalogue.Protection storage protection,
        bytes32 id,
        bool activated
    ) private view returns (bool) {
        T.ModelPublication storage p = model.publication;
        return model.admitted && !model.retired && activated
            && !PoolCatalogue(address(this)).isQuarantined(id)
            && (protection.startedAt == 0 || block.timestamp >= protection.endedAt)
            && factory.admitted && !factory.retired
            && p.factory.codehash == p.factoryCodeHash
            && p.validator.codehash == p.validatorCodeHash;
    }

    function _witnessUsable(bytes32 modelId, bytes32 instanceId) private view returns (bool) {
        if (instanceId == 0) return false;
        try PoolCatalogue(address(this)).externalAddressReview().assertProtectionWitness(modelId, instanceId) {
            return true;
        } catch {
            return false;
        }
    }

    function assertWitnessReplacement(bytes32 modelId, bytes32 previous, bytes32 candidate) external view {
        if (previous == candidate || _witnessUsable(modelId, previous) || !_witnessUsable(modelId, candidate))
            revert PoolCatalogue.InvalidState();
    }

    function _assertIncident(
        address governance,
        uint256 chainId,
        bytes32 modelId,
        bytes32 subject,
        uint8 reason,
        bytes32 evidence
    ) private view {
        if (subject == 0 || evidence == 0 || reason < 1 || reason > 3) revert PoolCatalogue.InvalidState();
        IModelProtectionContext g = IModelProtectionContext(governance);
        IModelProtectionRegistry registry = IModelProtectionRegistry(g.registry());
        if (chainId == block.chainid) {
            if (uint256(subject) > type(uint160).max) revert PoolCatalogue.InvalidState();
            address vault = address(uint160(uint256(subject)));
            (,, bytes32 boundModel,, uint8 lifecycle, bool counted, bool safetyClosed) =
                registry.governancePools(vault);
            if (boundModel != modelId || lifecycle != 0 || !counted || safetyClosed)
                revert PoolCatalogue.InvalidState();
            g.safetyVerifier().assertEvidence(vault, reason, evidence);
        } else {
            (uint256 remoteChain,, , bytes32 boundModel,, uint8 lifecycle, bool counted) =
                registry.remotePools(subject);
            if (remoteChain != chainId || boundModel != modelId || lifecycle != 0 || !counted)
                revert PoolCatalogue.InvalidState();
            IModelProtectionGateway(g.chainGateway()).assertRetirementEvidence(subject, reason, evidence);
        }
    }

    /// @dev The proof is checked only when the counted majority can actually
    /// start protection. A public risk report or an arbitrary digest is never proof.
    function assertProtectionContinuity(
        mapping(bytes32 => PoolCatalogue.PublishedModel) storage models,
        mapping(address => PoolCatalogue.Factory) storage factories,
        mapping(bytes32 => bytes32[]) storage groups,
        mapping(uint256 => address) storage receivers,
        mapping(uint256 => bytes32) storage hashes,
        mapping(bytes32 => PoolCatalogue.Protection) storage protections,
        mapping(bytes32 => bytes32) storage witnesses,
        bytes32 modelId,
        bytes32 alternative,
        address governance,
        bytes32 subject,
        uint8 reason,
        bytes32 evidence
    ) private view {
        T.ModelPublication storage target = models[modelId].publication;
        _assertIncident(governance, target.chainId, modelId, subject, reason, evidence);
        bytes32 group = keccak256(abi.encode(target.chainId, target.protocolId, target.profile));
        if (alternative != 0) {
            PoolCatalogue.PublishedModel storage candidate = models[alternative];
            T.ModelPublication storage p = candidate.publication;
            PoolCatalogue.Factory storage f = factories[p.factory];
            PoolCatalogue.Protection storage protection = protections[p.technicalFingerprint];
            if (alternative == modelId || keccak256(abi.encode(p.chainId, p.protocolId, p.profile)) != group
                || p.technicalFingerprint == target.technicalFingerprint
                || p.configurationDomain != target.configurationDomain
                || !_usable(candidate, f, protection, alternative, witnesses[alternative] != 0)
                || (p.chainId != block.chainid && (receivers[p.chainId] == address(0)
                    || receivers[p.chainId].codehash != hashes[p.chainId]))
                || !_witnessUsable(alternative, witnesses[alternative])) revert PoolCatalogue.InvalidState();
            return;
        }
        bytes32[] storage list = groups[group];
        if (list.length > MAX_CONTINUITY_SCAN) revert PoolCatalogue.InvalidState();
        for (uint256 i; i < list.length; ++i) {
            PoolCatalogue.PublishedModel storage candidate = models[list[i]];
            T.ModelPublication storage p = candidate.publication;
            PoolCatalogue.Factory storage f = factories[p.factory];
            PoolCatalogue.Protection storage protection = protections[p.technicalFingerprint];
            if (p.technicalFingerprint == target.technicalFingerprint
                || p.configurationDomain != target.configurationDomain
                || !_usable(candidate, f, protection, list[i], witnesses[list[i]] != 0)) continue;
            if ((p.chainId == block.chainid || (receivers[p.chainId] != address(0)
                && receivers[p.chainId].codehash == hashes[p.chainId])) && _witnessUsable(list[i], witnesses[list[i]])) return;
        }
        revert PoolCatalogue.InvalidState();
    }
    function assertCatalogueContinuity(
        mapping(bytes32 => PoolCatalogue.PublishedModel) storage models,
        mapping(address => PoolCatalogue.Factory) storage factories,
        mapping(bytes32 => bytes32[]) storage groups,
        mapping(address => bytes32[]) storage factoryModels,
        mapping(uint256 => address) storage receivers,
        mapping(uint256 => bytes32) storage hashes,
        mapping(bytes32 => PoolCatalogue.Protection) storage protections,
        mapping(bytes32 => bool) storage governedModels,
        mapping(bytes32 => uint256) storage activatedModels,
        bytes32 modelId,
        address factory,
        bytes32 alternative
    ) external view {
        bytes32[] memory targets;
        if (factory != address(0)) {
            // A large factory is retired model by model. This keeps the
            // factory-wide check bounded without limiting new publications.
            if (alternative != 0 || !factories[factory].admitted || factories[factory].retired
                || factoryModels[factory].length > MAX_CONTINUITY_SCAN) revert InvalidDecision();
            targets = factoryModels[factory];
        } else {
            if (!models[modelId].admitted || models[modelId].retired) revert InvalidDecision();
            targets = new bytes32[](1);
            targets[0] = modelId;
        }
        for (uint256 t; t < targets.length; ++t) {
            PoolCatalogue.PublishedModel storage removed = models[targets[t]];
            if (!removed.admitted || removed.retired) continue;
            T.ModelPublication storage p = removed.publication;
            if (
                p.chainId != block.chainid
                    && (receivers[p.chainId] == address(0) || receivers[p.chainId].codehash != hashes[p.chainId])
            ) revert InvalidDecision();
            bytes32[] storage list = groups[keccak256(abi.encode(p.chainId, p.protocolId, p.profile))];
            // Before either founder-published local model has been installed,
            // only an exact clone can replace it. Governed model IDs bind
            // their core separately; remote mirrors bind one exact model ID.
            // Both need a finalized replacement installation as proof.
            if (alternative != 0) {
                PoolCatalogue.PublishedModel storage selected = models[alternative];
                T.ModelPublication storage q = selected.publication;
                PoolCatalogue.Factory storage f = factories[q.factory];
                PoolCatalogue.Protection storage protection = protections[q.technicalFingerprint];
                if (alternative == targets[t] || q.chainId != p.chainId || q.protocolId != p.protocolId
                    || q.profile != p.profile || q.configurationDomain != p.configurationDomain
                    || !_usable(selected, f, protection, alternative,
                        activatedModels[alternative] != 0
                            || (p.chainId == block.chainid && activatedModels[targets[t]] == 0
                                && !governedModels[targets[t]] && !governedModels[alternative]
                                && q.factory == p.factory
                                && q.validator == p.validator
                                && q.technicalFingerprint == p.technicalFingerprint)))
                    revert InvalidDecision();
                continue;
            }
            if (list.length > MAX_CONTINUITY_SCAN) revert InvalidDecision();
            bool found;
            for (uint256 j; j < list.length; ++j) {
                bytes32 id = list[j];
                PoolCatalogue.PublishedModel storage m = models[id];
                T.ModelPublication storage q = m.publication;
                PoolCatalogue.Factory storage f = factories[q.factory];
                PoolCatalogue.Protection storage protection = protections[q.technicalFingerprint];
                if (id != modelId && q.factory != factory
                    && q.configurationDomain == p.configurationDomain
                    && _usable(m, f, protection, id,
                        activatedModels[id] != 0
                            || (p.chainId == block.chainid && activatedModels[targets[t]] == 0
                                && !governedModels[targets[t]] && !governedModels[id]
                                && q.factory == p.factory
                                && q.validator == p.validator
                                && q.technicalFingerprint == p.technicalFingerprint))) {
                    found = true;
                    break;
                }
            }
            if (!found) revert InvalidDecision();
        }
    }


}

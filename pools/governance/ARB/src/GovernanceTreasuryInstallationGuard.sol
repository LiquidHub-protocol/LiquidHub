// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {ModelProtectionHistory} from "./ModelProtectionHistory.sol";
import {GovernanceTypes as T} from "./GovernanceTypes.sol";

import {TechnicalGovernance} from "./TechnicalGovernance.sol";
import {IReviewCatalogue, IIdentityDirectory, IAuthorFactoryProof, PoolExternalAddressReview} from "./PoolExternalAddressReview.sol";
import {PoolAuthorTerms} from "./PoolAuthorTerms.sol";

interface IReviewSource { function externalAddressReview() external view returns (PoolExternalAddressReview); }
interface IAdmissionModelReader {
    function model(bytes32) external view returns(T.ModelPublication memory,bool,uint64);
    function governance()external view returns(address);
}
interface IPrerequisiteRegistry {
    function validate(T.Action action,bytes calldata payload) external view returns(bytes memory);
    function candidateChain(T.Action action,bytes calldata payload) external view returns(uint256);
    function networkAdmissions() external view returns(address);
}
interface IPoolDossierCatalogue is IAdmissionModelReader {
    function configuration(bytes32 hash) external view returns(bytes memory);
    function admissionRegistry() external view returns(IPrerequisiteRegistry);
}
interface IPoolDossierValidator {
    function validateConfiguration(bytes calldata raw,T.Profile profile) external view;
    function dossierConfigurationValid(bytes calldata raw,T.Profile profile) external view returns(bool);
    function configurationSummary(bytes calldata raw) external view returns(bytes32,bytes32,uint24,bytes32,bytes32);
    function dependencyDescriptor(bytes calldata raw,T.Profile profile) external view returns(bytes memory);
}
interface IInstallationPreview {
    function previewInstallationHash(bytes32 id,address validator,bytes32 root,T.Profile profile,bytes calldata raw)
        external view returns(bytes32);
}
interface INetworkPolicyBookAddress {function policyBook() external view returns(address);}
interface INetworkPoolDossiers {
    function assertPoolResource(T.Action action,bytes32 candidate,bytes calldata data,T.InstanceRequest calldata request) external view;
}
interface IFactoryIdentityReader {
    function governance()external view returns(address);
    function catalogue()external view returns(address);
    function founder()external view returns(address);
}

interface ICompanyBoundTreasury {
    function company() external view returns(address);
    function rescueSafe() external view returns(address);
    function configurationSealed() external view returns(bool);
    function usdc() external view returns(address);
    function usdcDecimals() external view returns(uint8);
}
interface IAssetDecimals {function decimals()external view returns(uint8);}
interface IGovernedVaultRead {
    function owner()external view returns(address);
    function rangeManager()external view returns(address);
    function botModule()external view returns(address);
    function treasuryAddress()external view returns(address);
    function pauseController()external view returns(address);
    function token0()external view returns(address);
    function token1()external view returns(address);
    function commissionRate()external view returns(uint256);
    function totalShares()external view returns(uint256);
    function getPendingDepositsCount()external view returns(uint256);
    function feeRebate()external view returns(address);
}
interface IGovernedTreasuryRead is ICompanyBoundTreasury {
    function governancePolicy()external view returns(address,address,address);
    function sourceOf(address)external view returns(address);
    function revenueSourceSealed(address)external view returns(bool);
    function assetSealed(address)external view returns(bool);
}
interface IGovernedRebateRead {
    function pool()external view returns(address);
    function feeCollector()external view returns(address);
    function governance()external view returns(address);
    function treasury()external view returns(address);
    function NORMAL_BPS()external view returns(uint256);
    function poolAuthor() external view returns(address);
    function authorKeeper() external view returns(address);
    function AUTHOR_BPS() external view returns(uint256);
    function REBATE_BPS()external view returns(uint256);
}
interface IGovernedPauseRead {function safe()external view returns(address);}
interface IInstalledTreasuryAssets is ICompanyBoundTreasury {
    function effectiveConversionFeed(address)external view returns(address);
    function assetSealed(address)external view returns(bool);
    function swapFeeds(address)external view returns(address);
    function swapFeedMaxAges(address)external view returns(uint32);
    function swapFeedSlippageBps(address)external view returns(uint16);
    function conversionPath(address)external view returns(bytes memory);
    function swapPoolFees(address)external view returns(uint24);
}

/// @dev The shared asset policy is compared at voting, reservation and final installation.
/// Source-specific amounts and windows are deliberately outside this comparison.
library SealedConversionPolicy {
    function matches(IInstalledTreasuryAssets t,address token,address stable,address feed,uint32 age,
        bytes memory path,uint16 slippage) internal view returns(bool) {
        // An explicit inheritance request never creates or rewrites a shared asset policy.
        if (token != stable && path.length == 0 && slippage == 0) return t.assetSealed(token);
        if (!t.assetSealed(token)) return true;
        bytes memory installed = t.conversionPath(token);
        if (installed.length == 0 && token != stable) installed = abi.encodePacked(token,t.swapPoolFees(token),stable);
        return t.swapFeeds(token) == feed && t.swapFeedMaxAges(token) == age
            && keccak256(installed) == keccak256(path) && (token == stable || t.swapFeedSlippageBps(token) == slippage);
    }
}

/// @notice Shared stateless Treasury checks, no authority, ownership or writes.
/// Direct calls only return validation results; Treasury writes still require
/// its canonical admission registry and repeat their own access checks.
contract RemoteTreasuryInstallationGuard {
    error Unauthorized();error InvalidPublication();

    /// @notice Independent of the DEX-specific validator. The Governor calls
    /// this before activating any member-voted pool; no caller gains authority
    /// to change Treasury, fee or Safe bindings.
    function _word(address target, bytes4 selector) private view returns (uint256 value) {
        bool ok;
        assembly ("memory-safe") {
            mstore(0, selector)
            ok := staticcall(gas(),target,0,4,0,32)
            ok := and(ok,iszero(lt(returndatasize(),32)))
            value := mload(0)
        }
        if (!ok) revert InvalidPublication();
    }

    function _address(address target, bytes4 selector) private view returns (address) {
        uint256 value = _word(target,selector);
        if (value > type(uint160).max) revert InvalidPublication();
        return address(uint160(value));
    }
    function assertGovernedEconomics(address founder,address governor,address catalogue,address registry,address bounty,
        address vault,address engine,address hedge)external view {
        if(governor!=IAdmissionModelReader(catalogue).governance())revert InvalidPublication();
        _assertSuite([founder,governor,catalogue,registry,bounty],[vault,engine,hedge]);
    }

    /// Both installation lanes have identical custody, rebate and actor bindings.
    function _assertSuite(address[5] memory policy, address[3] memory suite)
        internal view returns (address treasury, address rebate) {
        IGovernedVaultRead v = IGovernedVaultRead(suite[0]);
        treasury = _address(address(v),IGovernedVaultRead.treasuryAddress.selector);
        rebate = _address(address(v),IGovernedVaultRead.feeRebate.selector);
        IGovernedTreasuryRead t = IGovernedTreasuryRead(treasury);
        (address g, address c, address r) = t.governancePolicy();
        if (_address(address(v),IGovernedVaultRead.owner.selector)!=policy[0] || _word(address(v),IGovernedVaultRead.totalShares.selector)!=0 || _word(address(v),IGovernedVaultRead.getPendingDepositsCount.selector)!=0 ||
            IGovernedPauseRead(_address(address(v),IGovernedVaultRead.pauseController.selector)).safe()!=policy[0] || treasury!=policy[4] ||
            _address(treasury,ICompanyBoundTreasury.company.selector)!=policy[0] || _address(treasury,ICompanyBoundTreasury.rescueSafe.selector)!=policy[0] ||
            _word(address(t),ICompanyBoundTreasury.configurationSealed.selector)!=1 || g!=policy[1] || c!=policy[2] || r!=policy[3] ||
            !t.revenueSourceSealed(suite[0]) || !t.assetSealed(_address(address(v),IGovernedVaultRead.token0.selector)) || !t.assetSealed(_address(address(v),IGovernedVaultRead.token1.selector))) revert InvalidPublication();
        address manager = _address(address(v),IGovernedVaultRead.rangeManager.selector);
        address[6] memory actors = [suite[0],manager,suite[1],_address(address(v),IGovernedVaultRead.botModule.selector),suite[2],rebate];
        for (uint256 i; i<actors.length; ++i) {
            if (i==4 && suite[2]==address(0)) continue;
            if (actors[i].code.length==0 || t.sourceOf(actors[i])!=suite[0]) revert InvalidPublication();
        }
        uint256 commission = _word(address(v),IGovernedVaultRead.commissionRate.selector);
        IGovernedRebateRead b = IGovernedRebateRead(rebate);
        if (!T.validPoolCommission(commission) || _address(address(b),IGovernedRebateRead.pool.selector)!=suite[0] || _address(address(b),IGovernedRebateRead.feeCollector.selector)!=manager ||
            _address(address(b),IGovernedRebateRead.governance.selector)!=policy[1] || _address(address(b),IGovernedRebateRead.treasury.selector)!=treasury || _word(address(b),IGovernedRebateRead.NORMAL_BPS.selector)!=commission || _word(address(b),IGovernedRebateRead.REBATE_BPS.selector)!=200)
            revert InvalidPublication();
    }

    function assertAuthorBinding(address catalogue, bytes32 instanceId, address vault) public view {
        PoolAuthorTerms.Terms memory terms;
        if (instanceId != bytes32(0)) {
            IReviewCatalogue book = IReviewCatalogue(catalogue);
            T.InstanceRequest memory request = book.authorization(instanceId).request;
            bytes32 votedHash = request.configurationHash;
            bytes memory raw = book.configuration(votedHash);
            if (raw.length < 21 * 32 || keccak256(raw) != votedHash) revert InvalidPublication();
            // ABI-encoded PoolConfig begins with its tuple offset followed by its fields.
            // commissionBps is field 19 (zero-based), including on remote installation ports.
            (uint256[20] memory prefix, uint16 votedRate) = abi.decode(raw, (uint256[20], uint16));
            if (prefix[0] != 32 || votedRate != _word(vault,IGovernedVaultRead.commissionRate.selector)) revert InvalidPublication();
            terms = PoolAuthorTerms.read(raw);
            if ((terms.keeper == address(0)) != (request.rpcReportDigest == 0)) revert InvalidPublication();
            if (terms.keeper != address(0)) {
                (T.ModelPublication memory model,,) = book.model(request.modelId);
                PoolAuthorTerms.requireFresh(IAuthorFactoryProof(model.factory).keeperObservation(
                    votedHash, terms.keeper, request.rpcReportDigest
                ));
            }
        }
        IGovernedRebateRead b = IGovernedRebateRead(IGovernedVaultRead(vault).feeRebate());
        if (_word(address(b),IGovernedRebateRead.AUTHOR_BPS.selector)!=T.MIN_POOL_AUTHOR_BPS || _address(address(b),IGovernedRebateRead.poolAuthor.selector)!=terms.beneficiary || _address(address(b),IGovernedRebateRead.authorKeeper.selector)!=terms.keeper)
            revert InvalidPublication();
    }

    function validFactoryBindings(address factory,address catalogue,address founder)external view returns(bool){
        return _address(factory,IFactoryIdentityReader.governance.selector)==_address(catalogue,IAdmissionModelReader.governance.selector)
            && _address(factory,IFactoryIdentityReader.catalogue.selector)==catalogue
            && _address(factory,IFactoryIdentityReader.founder.selector)==founder;
    }
    function quarantineKey(address catalogue,bytes32 id)external view returns(bytes32){
        (T.ModelPublication memory p,,)=IAdmissionModelReader(catalogue).model(id);
        bytes32 venue=p.protocolId;
        // Canonical V3 and remote mirrors expose the actual venue. Cosmetic
        // DEX labels cannot recreate ten days of quarantine on the same family.
        (bool ok,bytes memory raw)=p.validator.staticcall(abi.encodeWithSignature("chainBindings()"));
        if(ok&&raw.length==12*32){address[12]memory b=abi.decode(raw,(address[12]));venue=bytes32(uint256(uint160(b[6])));}
        return keccak256(abi.encode(p.chainId,venue,p.templateRoot,p.profile));
    }
    /// @notice A governed validator must keep the bootstrap's USD feed set and,
    /// for STABLE, the independently received pair set. No candidate-chosen
    /// root can prove its own market class.
    function validValidatorFeedsAndDomain(address validator,bytes32 root,bytes32 stableRoot,T.Profile profile,bytes32 domain)external view returns(bool){
        return _matchesWord(validator, bytes4(keccak256("usdFeedsRoot()")),root)
            && (profile!=T.Profile.STABLE || (stableRoot!=0 && _matchesWord(validator,bytes4(keccak256("stablePairsRoot()")),stableRoot)))
            && _matchesWord(validator,bytes4(keccak256("configurationDomain()")),domain);
    }
    function _matchesWord(address target, bytes4 selector, bytes32 expected) private view returns(bool matches) {
        assembly ("memory-safe") {
            mstore(0,selector)
            let ok := staticcall(100000,target,0,4,0,32)
            matches := and(ok,and(eq(returndatasize(),32),eq(mload(0),expected)))
        }
    }

    /// @notice Fixed source-identity checks shared by the manual Treasury lane.
    /// This read grants no installation right, does not need an active public
    /// constitution and cannot change any Treasury or governance state.
    function assertCompanySource(address caller,address[6] calldata actors,address[2] calldata tokens,address treasury,address safe) external view {
        if(caller!=treasury||safe==address(0))revert Unauthorized();
        if(_address(treasury,ICompanyBoundTreasury.company.selector)!=safe)revert InvalidPublication();
        address source=actors[0];
        if(_read(source,bytes4(keccak256("owner()")))!=uint160(safe)
            &&_read(source,bytes4(keccak256("pendingOwner()")))!=uint160(safe))revert Unauthorized();
        if(_read(source,bytes4(keccak256("treasuryAddress()")))!=uint160(treasury)
            ||_read(source,bytes4(keccak256("rangeManager()")))!=uint160(actors[1])
            ||_read(source,bytes4(keccak256("token0()")))!=uint160(tokens[0])
            ||_read(source,bytes4(keccak256("token1()")))!=uint160(tokens[1]))revert InvalidPublication();
        uint256 commission=_read(source,bytes4(keccak256("commissionRate()")));
        if(commission<1000||commission>2000)revert InvalidPublication();
        for(uint256 i=1;i<6;++i){
            address actor=actors[i];if(i==4&&actor==address(0))continue;
            if(_read(actor,bytes4(keccak256("vault()")))!=uint160(source)
                &&_read(actor,bytes4(keccak256("pool()")))!=uint160(source)
                &&_read(actor,bytes4(keccak256("owner()")))!=uint160(source))revert InvalidPublication();
        }
    }
    function _read(address target,bytes4 selector) private view returns(uint256 value){
        (bool ok,bytes memory raw)=target.staticcall{gas:30000}(abi.encodeWithSelector(selector));
        if(ok&&raw.length==32)value=abi.decode(raw,(uint256));
    }

    function _validFeedDecimals(address feed) private view returns(bool) {
        if (feed.code.length == 0) return false;
        try IAssetDecimals(feed).decimals() returns(uint8 count) { return count <= 18; }
        catch { return false; }
    }

    /// @dev Read-only installation validation, shared by the two Treasury lanes.
    /// Existing policy comparison and writes remain solely inside the Treasury.
    function assertAssetPolicy(address treasury,address token,address feed,uint32 age,bytes calldata path,
        uint256 input,uint256 minUsdc,uint64 cooldown,uint16 slippage) external view returns(uint24 fee){
        IInstalledTreasuryAssets t=IInstalledTreasuryAssets(treasury);
        address stable=t.usdc();
        if(token.code.length==0||IAssetDecimals(token).decimals()>18||age<1 hours||age>2 days)revert InvalidPublication();
        if (!_validFeedDecimals(feed)) {
            // A manual source may echo the immutable primary even after its wrapper disappears.
            if (!t.assetSealed(token) || feed != t.swapFeeds(token)
                || !_validFeedDecimals(t.effectiveConversionFeed(token))) revert InvalidPublication();
        }
        if(token==stable){
            if(path.length!=0||input!=0||minUsdc!=0||cooldown!=0||slippage!=0)revert InvalidPublication();
        }else{
          if(input==0||minUsdc<10**uint256(t.usdcDecimals())||cooldown<1 hours||cooldown>30 days)revert InvalidPublication();
          if(path.length==0&&slippage==0){
              if(!t.assetSealed(token))revert InvalidPublication();
              return 0;
          }
          if(slippage<10||slippage>100||(path.length!=43&&path.length!=66))revert InvalidPublication();
          address first;address last;
          assembly("memory-safe"){
            first:=shr(96,calldataload(path.offset))
            last:=shr(96,calldataload(add(path.offset,sub(path.length,20))))
            fee:=shr(232,calldataload(add(path.offset,20)))
          }
          if(first!=token||last!=stable||fee==0)revert InvalidPublication();
        }
        if(!SealedConversionPolicy.matches(t,token,stable,feed,age,path,slippage))revert InvalidPublication();
    }

}

/// @notice Arbitrum also validates proposal dossiers before authorizing an installation.
contract GovernanceTreasuryInstallationGuard is RemoteTreasuryInstallationGuard, ModelProtectionHistory {
    struct AssetDossier {uint256 chain; bytes descriptor; bytes32 evidence;}

    /// @notice The same immutable pool/resource link is checked for both electorates.
    function assertAuthorizedPool(address founder,address governor,address catalogue,address registry,address bounty,
        address vault,address engine,address hedge,bytes32 instanceId) external view {
        assertAuthorBinding(catalogue, instanceId, vault);
        this.assertGovernedEconomics(founder,governor,catalogue,registry,bounty,vault,engine,hedge);
    }

    function reservedInstance(TechnicalGovernance governor, bytes32 key) public view returns (bytes32) {
        return governor.electorateSnapshots().capitalSnapshots().reservedInstance(key);
    }

    /// Both manual installation and the electorate consult the same reservation.
    function liveReservation(TechnicalGovernance governor, uint256 ballot, bytes32 instance)
        external view returns (bytes32)
    {
        IReviewCatalogue book = IReviewCatalogue(address(governor.catalogue()));
        TechnicalGovernance.Proposal memory p = governor.proposal(ballot);
        TechnicalGovernance.Result result = p.result;
        if (result == TechnicalGovernance.Result.Pending || result == TechnicalGovernance.Result.Tie ||
            result == TechnicalGovernance.Result.Adopted) {
            // No keeper transaction is needed to free an expired identity.
            uint64 until = governor.decisionDeadline(ballot);
            if (until != 0 && block.timestamp >= until) return 0;
            if (result == TechnicalGovernance.Result.Tie) {
                uint256 active = governor.activeTechnicalProposal(p.proposerSeat);
                if (active != ballot) {
                    if (active == 0) return 0;
                    TechnicalGovernance.Proposal memory next = governor.proposal(active);
                    if (!next.continuation || next.action != p.action || next.start != 0 ||
                        next.result != TechnicalGovernance.Result.Pending || keccak256(next.payload) != keccak256(p.payload)) return 0;
                }
            }
            return instance;
        }
        if (result != TechnicalGovernance.Result.Executed) return 0;
        T.InstanceAuthorization memory a = book.authorization(instance);
        if (a.state == T.InstanceState.Available || a.state == T.InstanceState.Installing) return instance;
        if (a.state == T.InstanceState.Activated) {
            if (!book.finalizedInstallation(instance)) return instance;
            if (a.request.chainId != block.chainid) {
                bytes32 remote = keccak256(abi.encode(a.request.chainId, a.vault, instance));
                (,,,,,uint8 lifecycle,) = IIdentityDirectory(address(governor.registry())).remotePools(remote);
                if (lifecycle != 2) return instance;
            }
        }
        return 0;
    }

    function assertManualPool(TechnicalGovernance governor, address founder, address vault, address engine, address hedge,
        bytes32 protocol, uint8 profile) external view returns(address treasury,address rebate) {
        assertAuthorBinding(address(governor.catalogue()), 0, vault);
        (treasury,rebate) = _assertSuite(
            [founder,address(governor),address(governor.catalogue()),address(governor.registry()),address(governor.bounty())],
            [vault,engine,hedge]);
        _assertCompanyPoolAvailable(governor,vault,protocol,profile);
    }

    function _assertCompanyPoolAvailable(TechnicalGovernance governor, address vault, bytes32 protocol, uint8 profile) private view {
        IGovernedVaultRead v = IGovernedVaultRead(vault);
        address a = v.token0();
        address b = v.token1();
        bytes32 strategy = profile == uint8(T.Profile.DN) ? bytes32("DELTA_NEUTRAL")
            : profile == uint8(T.Profile.STABLE) ? bytes32("STABLE") : bytes32("EXPOSED");
        bytes32 key = keccak256(abi.encode(block.chainid, protocol, strategy, a < b ? a : b, a < b ? b : a));
        if (reservedInstance(governor, key) != 0) revert InvalidPublication();
    }

    function assertPoolPrerequisite(address catalogue,T.Action action,bytes calldata payload,T.InstanceRequest calldata r) external view {
        IPoolDossierCatalogue source=IPoolDossierCatalogue(catalogue);
        IPrerequisiteRegistry registry=source.admissionRegistry();
        if (r.instanceId==0||r.modelId==0||r.configurationHash==0||r.economicHash==0||r.installationHash==0
            ||r.evidenceDigest==0||r.dexFeePips==0||r.chainId==0||registry.candidateChain(action,payload)!=r.chainId)
            revert InvalidPublication();
        bytes memory data=registry.validate(action,payload);
        if(action!=T.Action.AdmitAssetConfiguration){
            address book=INetworkPolicyBookAddress(registry.networkAdmissions()).policyBook();
            INetworkPoolDossiers(book).assertPoolResource(action,abi.decode(payload,(bytes32)),data,r);
            return;
        }
        (T.ModelPublication memory m,bool active,)=source.model(r.modelId);
        bytes memory raw=source.configuration(r.configurationHash);
        if(!active||m.modelId!=r.modelId||m.chainId!=r.chainId||raw.length==0||keccak256(raw)!=r.configurationHash
            ||m.economicHash!=r.economicHash||m.validator.code.length==0||m.validator.codehash!=m.validatorCodeHash
            ||r.dexFeePips>(m.profile==T.Profile.EXPOSED?3000:1000))revert InvalidPublication();
        IPoolDossierValidator validator=IPoolDossierValidator(m.validator);
        assertInstanceDossier(m.validator,m.factory,m.templateRoot,m.profile,raw,r,false);
        AssetDossier memory asset=abi.decode(data,(AssetDossier));
        if(asset.chain!=r.chainId||keccak256(asset.descriptor)!=keccak256(validator.dependencyDescriptor(raw,m.profile)))
            revert InvalidPublication();
    }

    error DossierReadUnavailable();

    /// @notice Only a successful read can establish an objective mismatch.
    function assertInstanceDossier(address validator,address factory,bytes32 root,T.Profile profile,
        bytes memory raw,T.InstanceRequest calldata r,bool checkLocalMarket) public view {
        try IPoolDossierValidator(validator).dossierConfigurationValid(raw,profile) returns (bool valid) {
            if (!valid) revert InvalidPublication();
        } catch { revert DossierReadUnavailable(); }
        try IPoolDossierValidator(validator).configurationSummary(raw) returns (
            bytes32 instance,bytes32 model,uint24 fee,bytes32 evidence,bytes32 economics
        ) {
            if (instance != r.instanceId || model != r.modelId || fee != r.dexFeePips
                || evidence != r.evidenceDigest || economics != r.economicHash) revert InvalidPublication();
        } catch { revert DossierReadUnavailable(); }
        try IInstallationPreview(factory).previewInstallationHash(r.instanceId,validator,root,profile,raw)
            returns (bytes32 expected) {
            if (expected != r.installationHash) revert InvalidPublication();
        } catch { revert DossierReadUnavailable(); }
        // A transient live market read leaves the local authorization free for a retry.
        if (checkLocalMarket) IPoolDossierValidator(validator).validateConfiguration(raw,profile);
    }
}

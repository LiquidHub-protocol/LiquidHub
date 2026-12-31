// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {ReentrancyGuard} from "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {LPPrincipalWitness} from "./LPPrincipalWitness.sol";
import {IObjectivePoolSafety} from "./interfaces/IObjectivePoolSafety.sol";
import {IProtectionRecurrence} from "./ModelProtectionHistory.sol";

/// @notice Public observation of fixed positive fault predicates. No arbitrary
/// call, failure attestation, owner, economic setter or emergency authority.
contract ObjectivePoolSafety is ReentrancyGuard {
    uint16 public constant interfaceVersion = 1;
    uint64 public constant STRATEGY_WINDOW = 24 hours;
    uint64 public constant COMMISSION_WINDOW = 72 hours;
    uint256 private constant READ_GAS = 100_000;
    uint256 private constant FAULT_READ_GAS = 4_000_000;
    struct Decision { uint64 epoch; uint64 validUntil; uint8 action; uint8 reason; int24 currentTick; int24 currentTickLower; int24 currentTickUpper; int24 targetTickLower; int24 targetTickUpper; int32 currentScoreBps; int32 targetScoreBps; uint32 edgeBps; uint32 thresholdBps; uint32 uncertaintyBps; uint16 learningInfluenceBps; bool inRange; bool dataFresh; bytes32 decisionHash; }
    enum Kind {None, CodeChanged, NftCustody, UnexpectedAllowance, SafetyBinding, StrategyInvariant, CommissionInvariant, PrincipalDrain}
    struct Source {
        address manager; address engine; address hedge; address module; address pause;
        address rebate; address treasury; address token0; address token1; address npm; address dex;
        address safe; address company; uint256 commission; uint8 profile; bool supported;
        bytes32 vaultCode; bytes32 managerCode; bytes32 engineCode; bytes32 hedgeCode;
        bytes32 moduleCode; bytes32 pauseCode; bytes32 rebateCode; bytes32 treasuryCode;
    }
    struct Observation { uint64 first; uint64 last; uint8 samples; uint256 revision; }
    struct Incident { address vault; Kind kind; address actor; address spender; uint64 first; uint256 revision; uint8 category; }
    address public immutable governance;
    LPPrincipalWitness public immutable principalWitness;
    mapping(address => Source) public sources;
    struct FamilyModule {address verifier;bytes32 codeHash;}
    mapping(bytes32 => FamilyModule) public familyModules;
    mapping(address => FamilyModule) public poolModules;
    mapping(address => mapping(address => bool)) public receivedSpender;
    mapping(bytes32 => Observation) public observations;
    mapping(bytes32 => Incident) public incidents;
    mapping(address => bool) public principalRatified;
    bytes32[] public incidentIds;
    // Keyed by the actual fault, not the revision or the keeper's observation id.
    mapping(bytes32 => uint64) private _recoveredAt;
    error Unauthorized();
    error InvalidEvidence();
    error InsufficientObservationGas();
    error EvidenceUnavailable();
    event SourceBound(address indexed vault, bool supported, uint8 profile);
    event FamilySafetyPublished(bytes32 indexed protocolId,address indexed verifier,bytes32 codeHash);
    event FaultObserved(address indexed vault, Kind indexed kind, bytes32 indexed observation, uint8 samples);
    /// @notice A verified LP principal drain is referred to the chain Safe for its discretionary review.
    event SafeClosureRequested(address indexed vault, bytes32 indexed evidence);
    event IncidentVerified(bytes32 indexed id, address indexed vault, uint8 category, Kind kind);

    constructor(address governor, LPPrincipalWitness witness) {
        require(governor.code.length != 0 && address(witness).code.length != 0);
        governance = governor; principalWitness = witness;
    }

    /// @notice New DEX mechanics may bring their own positive incident proofs,
    /// while the installed Governor and its three permitted incident classes
    /// remain unchanged. A module is append-only and cannot replace a pool's
    /// existing verifier. The chain's company Safe alone publishes code.
    function publishFamilySafety(bytes32 protocolId,address verifier) external {
        address authority;
        (bool ok,bytes memory raw)=governance.staticcall(abi.encodeWithSignature("companySafe()"));
        if(ok&&raw.length==32)authority=abi.decode(raw,(address));
        else { (ok,raw)=governance.staticcall(abi.encodeWithSignature("founder()"));
            if(ok&&raw.length==32)authority=abi.decode(raw,(address)); }
        if(msg.sender!=authority||authority==address(0)||protocolId==0||verifier.code.length==0
            ||familyModules[protocolId].verifier!=address(0)
            ||IObjectivePoolSafety(verifier).governance()!=address(this)
            ||IObjectivePoolSafety(verifier).interfaceVersion()!=1)revert Unauthorized();
        bytes32 hash=verifier.codehash;
        familyModules[protocolId]=FamilyModule(verifier,hash);
        emit FamilySafetyPublished(protocolId,verifier,hash);
    }

    function registerPoolForFamily(address vault,address engine,address hedge,uint8 profile,bytes32 protocolId)external{
        if(msg.sender!=governance||protocolId==0)revert Unauthorized();
        FamilyModule memory m=familyModules[protocolId];
        if(m.verifier!=address(0)){
            if(m.verifier.codehash!=m.codeHash||poolModules[vault].verifier!=address(0)
                ||sources[vault].vaultCode!=0||vault.code.length==0)revert InvalidEvidence();
            IObjectivePoolSafety(m.verifier).registerPool(vault,engine,hedge,profile);
            poolModules[vault]=m;
            emit SourceBound(vault,true,profile);
        }else{
            _registerNative(vault,engine,hedge,profile);
            if(!sources[vault].supported)revert InvalidEvidence();
        }
    }

    function registerPool(address vault,address engine,address hedge,uint8 profile) external {
        if(msg.sender!=governance)revert Unauthorized();
        _registerNative(vault,engine,hedge,profile);
    }
    function _registerNative(address vault,address engine,address hedge,uint8 profile) private {
        if(vault.code.length==0||sources[vault].vaultCode!=bytes32(0)||poolModules[vault].verifier!=address(0))revert Unauthorized();
        Source memory s;
        s.manager=_address(vault,"rangeManager()"); s.engine=engine; s.hedge=hedge; s.profile=profile;
        s.module=_address(vault,"botModule()"); s.pause=_address(vault,"pauseController()");
        s.rebate=_address(vault,"feeRebate()"); s.treasury=_address(vault,"treasuryAddress()");
        s.token0=_address(vault,"token0()"); s.token1=_address(vault,"token1()");
        s.npm=_address(s.manager,"positionManager()"); s.dex=_address(s.manager,"pool()");
        s.safe=_address(s.pause,"safe()"); s.company=_address(s.treasury,"company()");
        (,s.commission)=_uint(vault,abi.encodeWithSignature("commissionRate()"));
        (bool ok,bytes memory metadata)=_read(s.pause,abi.encodeWithSignature("objectiveSafetyLayout()"),96);
        s.supported=ok&&metadata.length==96&&abi.decode(metadata,(uint256))==1&&s.manager.code.length!=0
            &&s.engine.code.length!=0&&s.pause.code.length!=0&&s.treasury.code.length!=0
            &&s.safe!=address(0)&&s.company!=address(0)&&profile<=2;
        if(s.supported){(uint256 version,uint256 sharesSlot,uint256 positionSlot)=abi.decode(metadata,(uint256,uint256,uint256));
            s.supported=version==1&&sharesSlot==3&&positionSlot==16;
        }
        s.vaultCode=vault.codehash; s.managerCode=s.manager.codehash; s.engineCode=engine.codehash;
        s.hedgeCode=hedge.codehash; s.moduleCode=s.module.codehash; s.pauseCode=s.pause.codehash;
        s.rebateCode=s.rebate.codehash; s.treasuryCode=s.treasury.codehash;
        sources[vault]=s;
        address[12] memory spenders=[s.manager,s.module,s.engine,s.pause,s.rebate,s.treasury,s.npm,
            _address(s.manager,"swapRouter()"),hedge,_address(hedge,"pool()"),s.safe,s.company];
        for(uint256 i;i<spenders.length;++i)if(spenders[i]!=address(0))receivedSpender[vault][spenders[i]]=true;
        // Immutable received routes contain only static words, including all
        // explicitly received venue/executor addresses. Never trust a reporter's list.
        (ok,metadata)=_read(s.manager,abi.encodeWithSignature("liquidityRoutes()"),1024);
        if(ok)for(uint256 i;i+32<=metadata.length;i+=32){uint256 word;assembly("memory-safe"){word:=mload(add(add(metadata,32),i))}
            if(word>type(uint64).max&&word<=type(uint160).max)receivedSpender[vault][address(uint160(word))]=true;
        }
        emit SourceBound(vault,s.supported,profile);
    }

    function _poolModule(address vault)private view returns(address verifier){
        FamilyModule memory m=poolModules[vault];verifier=m.verifier;
        if(verifier!=address(0)&&verifier.codehash!=m.codeHash)revert InvalidEvidence();
    }
    function isPrincipalDrain(address vault,bytes32 id) external view returns(bool){
        address module=_poolModule(vault);
        if(module!=address(0))return IObjectivePoolSafety(module).isPrincipalDrain(vault,id);
        return incidents[id].vault==vault&&incidents[id].kind==Kind.PrincipalDrain;
    }
    function checkFault(address vault,Kind kind,address actor,address spender) external view returns(bool){Source storage s=sources[vault];return s.supported&&kind>Kind.None&&kind<Kind.PrincipalDrain&&_fault(vault,s,kind,actor,spender);}
    function incidentCount() external view returns(uint256){return incidentIds.length;}
    /// @notice A read-only schedule; repeated keeper calls cannot shorten a window.
    function nextObservationAt(address vault,Kind kind,address actor,address spender) external view returns(uint256){
        Observation storage o=observations[keccak256(abi.encode(vault,kind,actor,spender))];
        uint256 window=kind==Kind.CommissionInvariant?COMMISSION_WINDOW:kind==Kind.StrategyInvariant?STRATEGY_WINDOW:0;
        if(o.first==0||o.revision!=_revision(sources[vault],kind))return 0;
        return window==0?type(uint256).max:uint256(o.last)+window/2;
    }
    function category(Kind kind) public pure returns(uint8){
        return kind==Kind.CommissionInvariant?3:kind==Kind.StrategyInvariant?2:1;
    }

    function observe(address vault,Kind kind,address actor,address spender) external nonReentrant returns(bytes32 id){
        if(gasleft()<FAULT_READ_GAS)revert InsufficientObservationGas();
        Source storage s=sources[vault];
        if(!s.supported||kind==Kind.None||kind>=Kind.PrincipalDrain)revert InvalidEvidence();
        bytes32 key=keccak256(abi.encode(vault,kind,actor,spender));
        uint256 revision=_revision(s,kind);
        if(!_fault(vault,s,kind,actor,spender)){
            if(observations[key].first!=0 && _healthy(vault,s) && _positiveRecovery(vault,s,kind,actor,spender)) {
                _recoveredAt[key] = uint64(block.timestamp);
                delete observations[key];
            }
            return bytes32(0);
        }
        uint64 window=kind==Kind.CommissionInvariant?COMMISSION_WINDOW:kind==Kind.StrategyInvariant?STRATEGY_WINDOW:0;
        Observation storage o=observations[key];
        if(o.first==0||o.revision!=revision||(window!=0&&block.timestamp>uint256(o.last)+window)){
            o.first=uint64(block.timestamp);o.last=uint64(block.timestamp);o.samples=1;o.revision=revision;
        }else if(window==0||block.timestamp>=uint256(o.last)+window/2){
            o.last=uint64(block.timestamp);if(o.samples<3)++o.samples;
        }
        emit FaultObserved(vault,kind,key,o.samples);
        if(window!=0&&(o.samples<3||block.timestamp<uint256(o.first)+window))return bytes32(0);
        id=keccak256(abi.encode(block.chainid,address(this),key,o.first,revision));
        if(incidents[id].vault==address(0)){
            incidents[id]=Incident(vault,kind,actor,spender,o.first,revision,category(kind));incidentIds.push(id);
            emit IncidentVerified(id,vault,category(kind),kind);
        }
    }

    /// @dev The caller also checks present evidence with assertEvidence.
    /// A timeout, a revision change or an unavailable reader is not recovery.
    function verifiedRecurrence(bytes32 subject, uint8 reason, bytes32 previous, bytes32 current, uint64 afterTime)
        external view returns (bool)
    {
        if (previous == current || uint256(subject) > type(uint160).max || subject == 0) return false;
        address vault = address(uint160(uint256(subject)));
        address module = _poolModule(vault);
        if (module != address(0)) {
            return IProtectionRecurrence(module).verifiedRecurrence(subject, reason, previous, current, afterTime);
        }
        Incident storage prior = incidents[previous];
        Incident storage next = incidents[current];
        if (prior.vault != vault || next.vault != vault || prior.category != reason || next.category != reason
            || prior.kind == Kind.PrincipalDrain) return false;
        uint64 recovery = _recoveredAt[keccak256(abi.encode(vault, prior.kind, prior.actor, prior.spender))];
        return recovery > afterTime && next.first > recovery && next.first <= block.timestamp;
    }

    function reportPrincipalDrain(address vault,LPPrincipalWitness.Proof calldata proof) external nonReentrant returns(bytes32 id){
        Source storage s=sources[vault];if(!s.supported)revert InvalidEvidence();
        bytes32 witness=principalWitness.verify(proof,LPPrincipalWitness.Binding(
            vault,s.manager,s.npm,s.dex,s.token0,s.token1,s.vaultCode,s.managerCode));
        id=keccak256(abi.encode(block.chainid,address(this),vault,Kind.PrincipalDrain,witness));
        if(incidents[id].vault==address(0)){
            incidents[id]=Incident(vault,Kind.PrincipalDrain,address(0),address(0),uint64(block.timestamp),0,1);
            incidentIds.push(id);
            emit IncidentVerified(id,vault,1,Kind.PrincipalDrain);
            emit SafeClosureRequested(vault,id);
        }
    }

    function ratifyPrincipalDrain(address vault,bytes32 id) external {
        if(msg.sender!=governance)revert Unauthorized();
        address module=_poolModule(vault);
        if(module!=address(0)){IObjectivePoolSafety(module).ratifyPrincipalDrain(vault,id);return;}
        assertEvidence(vault,1,id);
        if(incidents[id].kind!=Kind.PrincipalDrain)revert InvalidEvidence();
        principalRatified[vault]=true;
    }

    function assertEvidence(address vault,uint8 reason,bytes32 id) public view {
        address module=_poolModule(vault);
        if(module!=address(0)){
            try IObjectivePoolSafety(module).assertEvidence(vault,reason,id) {return;}
            catch {
                try IObjectivePoolSafety(module).assertCleared(vault,reason,id) {} catch {revert EvidenceUnavailable();}
                revert InvalidEvidence();
            }
        }
        Incident storage e=incidents[id];Source storage s=sources[vault];
        if(e.vault!=vault||reason!=e.category||!s.supported)revert InvalidEvidence();
        if(e.kind==Kind.PrincipalDrain){if(principalRatified[vault])revert InvalidEvidence();return;}
        if(gasleft()<FAULT_READ_GAS)revert InsufficientObservationGas();
        if(!_fault(vault,s,e.kind,e.actor,e.spender)){
            if(_healthy(vault,s)&&_positiveRecovery(vault,s,e.kind,e.actor,e.spender))revert InvalidEvidence();
            revert EvidenceUnavailable();
        }
        if(e.revision!=_revision(s,e.kind))revert InvalidEvidence();
        uint256 window=e.kind==Kind.CommissionInvariant?COMMISSION_WINDOW:e.kind==Kind.StrategyInvariant?STRATEGY_WINDOW:0;
        if(window!=0){
            Observation storage o=observations[keccak256(abi.encode(vault,e.kind,e.actor,e.spender))];
            if(o.first!=e.first||o.revision!=e.revision||o.samples<3||block.timestamp<uint256(o.first)+window
                ||block.timestamp>uint256(o.last)+window)revert InvalidEvidence();
        }
    }

    /// @notice Positive source-chain recovery check for a reversible incident.
    /// An RPC failure, stale price or insufficient read gas cannot be reported
    /// cross-chain as a clearance. Historical LP-principal evidence is excluded.
    function assertCleared(address vault,uint8 reason,bytes32 id) external view {
        address module=_poolModule(vault);
        if(module!=address(0)){IObjectivePoolSafety(module).assertCleared(vault,reason,id);return;}
        Incident storage e=incidents[id];Source storage s=sources[vault];
        if(reason<1||reason>3||e.vault!=vault||e.category!=reason||!s.supported
            ||e.kind==Kind.PrincipalDrain)revert InvalidEvidence();
        if(gasleft()<FAULT_READ_GAS)revert InsufficientObservationGas();
        if(!_healthy(vault,s)||!_positiveRecovery(vault,s,e.kind,e.actor,e.spender)||_fault(vault,s,e.kind,e.actor,e.spender))revert InvalidEvidence();
    }

    function _positiveRecovery(address vault,Source storage s,Kind kind,address actor,address spender) private view returns(bool){
        if(kind==Kind.CodeChanged)return vault.codehash==s.vaultCode&&s.manager.codehash==s.managerCode
            &&s.pause.codehash==s.pauseCode&&(s.hedge==address(0)||s.hedge.codehash==s.hedgeCode);
        if(kind==Kind.SafetyBinding)return _equals(vault,"owner()",s.safe)
            &&_equals(s.pause,"safe()",s.safe)&&_equals(vault,"rangeManager()",s.manager)
            &&_equals(s.manager,"vault()",vault)&&_equals(s.manager,"owner()",vault)
            &&_equals(vault,"pauseController()",s.pause);
        if(kind==Kind.UnexpectedAllowance){
            (bool a,uint256 first)=_uint(s.token0,abi.encodeWithSignature("allowance(address,address)",actor,spender));
            (bool b,uint256 second)=_uint(s.token1,abi.encodeWithSignature("allowance(address,address)",actor,spender));
            return a&&b&&first!=type(uint256).max&&second!=type(uint256).max;
        }
        if(kind==Kind.NftCustody){
            (bool ok,uint256 tokenId)=_position(s.manager);if(!ok)return false;
            if(tokenId==0)return true;
            (bool valid,bytes memory position)=_read(s.npm,abi.encodeWithSignature("positions(uint256)",tokenId),384);
            if(!valid||position.length!=384)return false;
            (,,,,,,,uint128 liquidity,,,,)=abi.decode(position,(uint96,address,address,address,uint24,int24,int24,uint128,uint256,uint256,uint128,uint128));
            if(liquidity==0)return true;
            (ok,tokenId)=_uint(s.npm,abi.encodeWithSignature("ownerOf(uint256)",tokenId));
            return ok&&address(uint160(tokenId))==s.manager;
        }
        if(kind==Kind.StrategyInvariant){
            if(!_equals(s.manager,"strategyEngine()",s.engine)
                ||!_equals(s.module,"rangeManager()",s.manager))return false;
            if(s.profile==1){
                (bool a,uint256 reserve)=_uint(s.hedge,abi.encodeWithSignature("reserveHfTargetBps()"));
                (bool b,uint256 buffer)=_uint(s.hedge,abi.encodeWithSignature("operationalHfBufferBps()"));
                (bool c,uint256 target)=_uint(s.hedge,abi.encodeWithSignature("operationalHfTargetBps()"));
                (bool d,uint256 trigger)=_uint(s.hedge,abi.encodeWithSignature("hfRepairTriggerBps()"));
                if(!a||!b||!c||!d||reserve!=15000||trigger!=14000||target!=reserve+buffer
                    ||target<18000||target>24000)return false;
            }
            (bool ok,bytes memory data)=_read(s.engine,abi.encodeWithSignature("previewDecision()"),1024);
            if(!ok||data.length!=576)return false;
            Decision memory decision=abi.decode(data,(Decision));
            return decision.dataFresh;
        }
        if(kind==Kind.CommissionInvariant){
            (bool ok,uint256 rate)=_uint(vault,abi.encodeWithSignature("commissionRate()"));
            if(!ok||rate!=s.commission||!_equals(vault,"treasuryAddress()",s.treasury)
                ||!_equals(s.treasury,"company()",s.company)
                ||!_equals(vault,"feeRecipient()",s.rebate==address(0)?s.treasury:s.rebate))return false;
            if(s.rebate!=address(0)){
                (ok,rate)=_uint(s.rebate,abi.encodeWithSignature("NORMAL_BPS()"));
                if(!ok||rate!=s.commission||!_equals(s.rebate,"treasury()",s.treasury)
                    ||!_equals(s.rebate,"pool()",vault)||!_equals(s.rebate,"feeCollector()",s.manager))return false;
            }
            return _equals(s.treasury,"sourceOf(address)",vault,s.rebate==address(0)?s.manager:s.rebate);
        }
        return false;
    }

    function _equals(address target,string memory signature,address expected) private view returns(bool){
        (bool ok,uint256 value)=_uint(target,abi.encodeWithSignature(signature));
        return ok&&address(uint160(value))==expected;
    }
    function _equals(address target,string memory signature,address expected,address argument) private view returns(bool){
        (bool ok,uint256 value)=_uint(target,abi.encodeWithSignature(signature,argument));
        return ok&&address(uint160(value))==expected;
    }

    function _fault(address vault,Source storage s,Kind kind,address actor,address spender) private view returns(bool){
        if(kind==Kind.CodeChanged)return vault.codehash!=s.vaultCode||s.manager.codehash!=s.managerCode
            ||s.pause.codehash!=s.pauseCode||(s.hedge!=address(0)&&s.hedge.codehash!=s.hedgeCode);
        if(kind==Kind.SafetyBinding)return _different(vault,"owner()",s.safe)
            ||_different(s.pause,"safe()",s.safe)||_different(vault,"rangeManager()",s.manager)
            ||_different(s.manager,"vault()",vault)||_different(s.manager,"owner()",vault)
            ||_different(vault,"pauseController()",s.pause);
        if(kind==Kind.UnexpectedAllowance){
            if(actor.code.length==0||receivedSpender[vault][spender]||spender==address(0)||(actor!=vault&&actor!=s.manager&&actor!=s.hedge))return false;
            (bool ok0,uint256 a0)=_uint(s.token0,abi.encodeWithSignature("allowance(address,address)",actor,spender));
            (bool ok1,uint256 a1)=_uint(s.token1,abi.encodeWithSignature("allowance(address,address)",actor,spender));
            // A dust allowance is not a demonstrated major drain capability.
            // Accept only an unknown unlimited spending authorization here.
            return(ok0&&a0==type(uint256).max)||(ok1&&a1==type(uint256).max);
        }
        if(kind==Kind.NftCustody){
            (bool ok,uint256 tokenId)=_position(s.manager);
            if(!ok||tokenId==0)return false;
            (bool valid,bytes memory position)=_read(s.npm,abi.encodeWithSignature("positions(uint256)",tokenId),384);
            if(!valid||position.length!=384)return false;
            (,,,,,,,uint128 liquidity,,,,)=abi.decode(position,(uint96,address,address,address,uint24,int24,int24,uint128,uint256,uint256,uint128,uint128));
            if(liquidity==0)return false;
            (ok,tokenId)=_uint(s.npm,abi.encodeWithSignature("ownerOf(uint256)",tokenId));
            return ok&&address(uint160(tokenId))!=s.manager;
        }
        if(!_healthy(vault,s))return false;
        if(kind==Kind.StrategyInvariant){
            if(_different(s.manager,"strategyEngine()",s.engine)||_different(s.module,"rangeManager()",s.manager))return true;
            if(s.profile==1){
                (bool a,uint256 reserve)=_uint(s.hedge,abi.encodeWithSignature("reserveHfTargetBps()"));
                (bool b,uint256 buffer)=_uint(s.hedge,abi.encodeWithSignature("operationalHfBufferBps()"));
                (bool c,uint256 target)=_uint(s.hedge,abi.encodeWithSignature("operationalHfTargetBps()"));
                (bool triggerKnown,uint256 trigger)=_uint(s.hedge,abi.encodeWithSignature("hfRepairTriggerBps()"));
                if(a&&b&&c&&triggerKnown&&(reserve!=15000||trigger!=14000||target!=reserve+buffer||target<18000||target>24000))return true;
            }
            (bool ok,bytes memory data)=_read(s.engine,abi.encodeWithSignature("previewDecision()"),1024);
            if(!ok||data.length!=576)return false;
            Decision memory d=abi.decode(data,(Decision));
            return d.dataFresh&&(uint8(d.action)==2||uint8(d.action)==4)
                &&(d.targetTickLower>=d.targetTickUpper||d.targetTickLower< -887272||d.targetTickUpper>887272);
        }
        if(kind==Kind.CommissionInvariant){
            if(!_commissionDue(s))return false;
            (bool rateKnown,uint256 currentRate)=_uint(vault,abi.encodeWithSignature("commissionRate()"));
            if(rateKnown&&currentRate!=s.commission)return true;
            if(_different(vault,"treasuryAddress()",s.treasury)||_different(s.treasury,"company()",s.company)
                ||_different(vault,"feeRecipient()",s.rebate==address(0)?s.treasury:s.rebate))return true;
            if(s.rebate!=address(0)){
                (bool a,uint256 rate)=_uint(vault,abi.encodeWithSignature("commissionRate()"));
                (bool b,uint256 normal)=_uint(s.rebate,abi.encodeWithSignature("NORMAL_BPS()"));
                if(a&&b&&rate!=normal)return true;
                if(_different(s.rebate,"treasury()",s.treasury)||_different(s.rebate,"pool()",vault)
                    ||_different(s.rebate,"feeCollector()",s.manager))return true;
            }
            address collector=s.rebate==address(0)?s.manager:s.rebate;
            (bool valid,uint256 source)=_uint(s.treasury,abi.encodeWithSignature("sourceOf(address)",collector));
            return valid&&address(uint160(source))!=vault;
        }
        return false;
    }

    function _healthy(address vault,Source storage s) private view returns(bool){
        (bool ok,uint256 busy)=_uint(vault,abi.encodeWithSignature("checkpointAccountingBusy()"));if(!ok||busy!=0)return false;
        (ok,busy)=_uint(s.pause,abi.encodeWithSignature("exitOnly()"));if(!ok||busy!=0)return false;
        (bool valid,bytes memory pc)=_read(s.manager,abi.encodeWithSignature("priceCache()"),192);
        if(!valid||pc.length!=192)return false;
        (uint128 p0,uint128 p1,,,uint64 timestamp,bool fresh)=abi.decode(pc,(uint128,uint128,uint160,int24,uint64,bool));
        if(!fresh||p0==0||p1==0||timestamp>block.timestamp||block.timestamp-timestamp>15 minutes)return false;
        if(s.profile==2){uint256 high=p0>p1?p0:p1;uint256 low=p0>p1?p1:p0;if((high-low)*10000/high>200)return false;}
        return true;
    }

    function _commissionDue(Source storage s) private view returns(bool){
        // Positive trading fees, including uncrystallized feeGrowth. A collection
        // that reverts rolls back tokensOwed, so tokensOwed alone is insufficient.
        (bool ok,uint256 id)=_position(s.manager);if(!ok||id==0)return false;
        (bool valid,bytes memory p)=_read(s.npm,abi.encodeWithSignature("positions(uint256)",id),384);
        if(!valid||p.length!=384||s.commission==0)return false;
        (,,,,,int24 lower,int24 upper,uint128 liquidity,uint256 last0,uint256 last1,uint128 owed0,uint128 owed1)=abi.decode(p,(uint96,address,address,address,uint24,int24,int24,uint128,uint256,uint256,uint128,uint128));
        if(liquidity==0)return false;
        if(Math.mulDiv(owed0,s.commission,10000)>0||Math.mulDiv(owed1,s.commission,10000)>0)return true;
        (bool ready,uint256 pending0,uint256 pending1)=_uncollected(s,lower,upper,liquidity,last0,last1);
        return ready&&(Math.mulDiv(pending0,s.commission,10000)>0||Math.mulDiv(pending1,s.commission,10000)>0);
    }

    function _position(address manager) private view returns(bool,uint256){
        // The native mapping is private. Use the real bounded public getter;
        // never invent a selector or silently treat an unavailable read as zero.
        (bool ok,bytes memory data)=_read(manager,abi.encodeWithSignature("getOwnerPositions()"),96);
        if(!ok||data.length!=96)return(false,0);
        (uint256 offset,uint256 length,uint256 id)=abi.decode(data,(uint256,uint256,uint256));
        return(offset==32&&length==1,id);
    }

    function _uncollected(Source storage s,int24 lower,int24 upper,uint128 liquidity,uint256 last0,uint256 last1)
        private view returns(bool,uint256,uint256){
        (bool ok,bytes memory pc)=_read(s.dex,abi.encodeWithSignature("slot0()"),224);if(!ok||pc.length!=224)return(false,0,0);
        (,int24 tick,,,,,)=abi.decode(pc,(uint160,int24,uint16,uint16,uint16,uint8,bool));
        (bool a,uint256 global0)=_uint(s.dex,abi.encodeWithSignature("feeGrowthGlobal0X128()"));
        (bool b,uint256 global1)=_uint(s.dex,abi.encodeWithSignature("feeGrowthGlobal1X128()"));
        (bool c,bytes memory low)=_read(s.dex,abi.encodeWithSignature("ticks(int24)",lower),256);
        (bool d,bytes memory high)=_read(s.dex,abi.encodeWithSignature("ticks(int24)",upper),256);
        if(!a||!b||!c||!d||low.length!=256||high.length!=256)return(false,0,0);
        (,,uint256 l0,uint256 l1,,,,)=abi.decode(low,(uint128,int128,uint256,uint256,int56,uint160,uint32,bool));
        (,,uint256 u0,uint256 u1,,,,)=abi.decode(high,(uint128,int128,uint256,uint256,int56,uint160,uint32,bool));
        uint256 delta0;uint256 delta1;
        // Uniswap V3 growth accumulators intentionally wrap modulo 2**256.
        unchecked{delta0=global0-(tick>=lower?l0:global0-l0)-(tick<upper?u0:global0-u0)-last0;
            delta1=global1-(tick>=lower?l1:global1-l1)-(tick<upper?u1:global1-u1)-last1;}
        return(true,Math.mulDiv(delta0,liquidity,1<<128),Math.mulDiv(delta1,liquidity,1<<128));
    }

    function _revision(Source storage s,Kind kind) private view returns(uint256){
        if (kind != Kind.StrategyInvariant && kind != Kind.CommissionInvariant) return 0;
        (bool ok,uint256 engineRevision)=_uint(s.engine,abi.encodeWithSignature("depositorConfigurationRevision()"));
        if (!ok) revert EvidenceUnavailable();
        uint256 hedgeRevision;
        if(s.hedge!=address(0)){
            (ok,hedgeRevision)=_uint(s.hedge,abi.encodeWithSignature("depositorConfigurationRevision()"));
            if(!ok) revert EvidenceUnavailable();
        }
        return uint256(keccak256(abi.encode(engineRevision,hedgeRevision)));
    }
    function _different(address target,string memory signature,address expected) private view returns(bool){
        (bool ok,uint256 value)=_uint(target,abi.encodeWithSignature(signature));return ok&&address(uint160(value))!=expected;
    }
    function _address(address target,string memory signature) private view returns(address){(bool ok,uint256 v)=_uint(target,abi.encodeWithSignature(signature));return ok?address(uint160(v)):address(0);}
    function _uint(address target,bytes memory data) private view returns(bool,uint256){(bool ok,bytes memory r)=_read(target,data,32);if(!ok||r.length!=32)return(false,0);return(true,abi.decode(r,(uint256)));}
    function _read(address target,bytes memory data,uint256 maximum) private view returns(bool ok,bytes memory result){
        if(target.code.length==0)return(false,bytes(""));
        assembly("memory-safe"){
            ok:=staticcall(READ_GAS,target,add(data,32),mload(data),0,0)
            let n:=returndatasize()
            if gt(n,maximum){ok:=0 n:=0}
            result:=mload(0x40) mstore(result,n) returndatacopy(add(result,32),0,n)
            mstore(0x40,and(add(add(result,n),63),not(31)))
        }
    }
}

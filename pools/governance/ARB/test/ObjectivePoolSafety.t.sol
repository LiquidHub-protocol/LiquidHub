// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {ObjectivePoolSafety as Safety} from "../src/ObjectivePoolSafety.sol";
import {LPPrincipalWitness} from "../src/LPPrincipalWitness.sol";
import {IObjectivePoolSafety} from "../src/interfaces/IObjectivePoolSafety.sol";
import {GovernanceRemoteIncidentEmitter} from "../src/GovernanceRemoteIncidentEmitter.sol";
import {RemoteRouterFixture} from "./RemoteIncidentEmitter.t.sol";

contract FutureSafetyGovernanceHarness {
    address public founder;
    constructor(address founder_) { founder=founder_; }
    function bind(Safety safety,address vault)external {
        safety.registerPoolForFamily(vault,address(0x1111),address(0),2,bytes32("CURVE_STABLE"));
    }
}
contract FutureSafetyModuleMock is IObjectivePoolSafety {
    address public immutable governance;
    uint16 public constant interfaceVersion=1;
    mapping(address=>bool)public bound;
    bytes32 public constant INCIDENT=keccak256("positive-future-family-evidence");
    constructor(address governor){governance=governor;}
    function registerPool(address vault,address,address,uint8)external {
        require(msg.sender==governance&&vault.code.length!=0&&!bound[vault]);bound[vault]=true;
    }
    function registerPoolForFamily(address,address,address,uint8,bytes32)external pure {revert();}
    function assertEvidence(address vault,uint8 category,bytes32 incident)external view {
        require(bound[vault]&&category==2&&incident==INCIDENT);
    }
    function assertCleared(address vault,uint8 category,bytes32 incident)external view {
        require(bound[vault]&&category==2&&incident==INCIDENT);
    }
    function isPrincipalDrain(address,bytes32)external pure returns(bool){return false;}
    function ratifyPrincipalDrain(address,bytes32)external pure {revert();}
}

contract FutureFamilySafetyPortTest is Test {
    function testFuturePoolRequiresPinnedSafePublishedPositiveEvidenceModule()public {
        address safe=address(0x5AFE);
        FutureSafetyGovernanceHarness governor=new FutureSafetyGovernanceHarness(safe);
        Safety safety=new Safety(address(governor),new LPPrincipalWitness());
        SafetyReadFixture nonV3Pool=new SafetyReadFixture();
        vm.expectRevert(Safety.InvalidEvidence.selector);governor.bind(safety,address(nonV3Pool));
        FutureSafetyModuleMock module=new FutureSafetyModuleMock(address(safety));
        bytes32 evidence=module.INCIDENT();
        vm.prank(address(0xBAD));vm.expectRevert(Safety.Unauthorized.selector);
        safety.publishFamilySafety(bytes32("CURVE_STABLE"),address(module));
        vm.prank(safe);safety.publishFamilySafety(bytes32("CURVE_STABLE"),address(module));
        governor.bind(safety,address(nonV3Pool));
        safety.assertEvidence(address(nonV3Pool),2,evidence);
        vm.expectRevert();safety.assertEvidence(address(nonV3Pool),3,evidence);
        vm.expectRevert();safety.assertEvidence(address(nonV3Pool),2,keccak256("fabricated"));
        vm.prank(safe);vm.expectRevert(Safety.Unauthorized.selector);
        safety.publishFamilySafety(bytes32("CURVE_STABLE"),address(module));
        vm.etch(address(module),hex"00");
        vm.expectRevert(Safety.InvalidEvidence.selector);
        safety.assertEvidence(address(nonV3Pool),2,evidence);
    }
}

contract SafetyReadFixture {
    mapping(bytes4=>bytes) private answer;
    mapping(bytes32=>bytes) private exact;
    mapping(bytes4=>bool) private broken;
    function set(string calldata signature,bytes calldata value) external {answer[bytes4(keccak256(bytes(signature)))]=value;}
    function setExact(bytes calldata input,bytes calldata value) external {exact[keccak256(input)]=value;}
    function fail(string calldata signature,bool value) external {broken[bytes4(keccak256(bytes(signature)))]=value;}
    fallback(bytes calldata input) external returns(bytes memory){
        if(broken[msg.sig]){bytes memory reason=abi.encodeWithSignature("Panic(uint256)",uint256(0x11));assembly("memory-safe"){revert(add(reason,32),mload(reason))}}
        bytes memory value=exact[keccak256(input)];if(value.length!=0)return value;
        return answer[msg.sig];
    }
}

/// @dev Fixed native read interfaces with isolated fault injection. Reverts are
/// never accepted as evidence, including forged Panic payloads from dependencies.
contract ObjectivePoolSafetyTest is Test {
    Safety internal safety;LPPrincipalWitness internal witness;
    SafetyReadFixture internal vault;SafetyReadFixture internal rm;SafetyReadFixture internal engine;
    SafetyReadFixture internal module;SafetyReadFixture internal pause;SafetyReadFixture internal rebate;
    SafetyReadFixture internal treasury;SafetyReadFixture internal hedge;SafetyReadFixture internal npm;
    SafetyReadFixture internal token0;SafetyReadFixture internal token1;SafetyReadFixture internal dex;
    address internal constant SAFE=address(0x5AFE);address internal constant COMPANY=address(0xC0);

    function setUp() public {
        vm.warp(100 days);vm.chainId(42161);
        vault=new SafetyReadFixture();rm=new SafetyReadFixture();engine=new SafetyReadFixture();module=new SafetyReadFixture();
        pause=new SafetyReadFixture();rebate=new SafetyReadFixture();treasury=new SafetyReadFixture();hedge=new SafetyReadFixture();
        npm=new SafetyReadFixture();token0=new SafetyReadFixture();token1=new SafetyReadFixture();dex=new SafetyReadFixture();
        witness=new LPPrincipalWitness();safety=new Safety(address(this),witness);
        vault.set("rangeManager()",abi.encode(address(rm)));vault.set("botModule()",abi.encode(address(module)));
        vault.set("pauseController()",abi.encode(address(pause)));vault.set("feeRebate()",abi.encode(address(rebate)));
        vault.set("treasuryAddress()",abi.encode(address(treasury)));vault.set("token0()",abi.encode(address(token0)));
        vault.set("token1()",abi.encode(address(token1)));vault.set("commissionRate()",abi.encode(uint256(1000)));
        vault.set("owner()",abi.encode(SAFE));vault.set("checkpointAccountingBusy()",abi.encode(false));
        vault.set("feeRecipient()",abi.encode(address(rebate)));
        rm.set("positionManager()",abi.encode(address(npm)));rm.set("pool()",abi.encode(address(dex)));
        rm.set("owner()",abi.encode(address(vault)));rm.set("vault()",abi.encode(address(vault)));
        rm.set("strategyEngine()",abi.encode(address(engine)));uint256[] memory positions=new uint256[](1);positions[0]=99;rm.set("getOwnerPositions()",abi.encode(positions));
        pause.set("safe()",abi.encode(SAFE));pause.set("exitOnly()",abi.encode(false));
        pause.set("objectiveSafetyLayout()",abi.encode(uint256(1),uint256(3),uint256(16)));
        treasury.set("company()",abi.encode(COMPANY));treasury.set("sourceOf(address)",abi.encode(address(vault)));
        module.set("rangeManager()",abi.encode(address(rm)));npm.set("ownerOf(uint256)",abi.encode(address(rm)));
        rebate.set("NORMAL_BPS()",abi.encode(uint256(1000)));rebate.set("treasury()",abi.encode(address(treasury)));
        rebate.set("pool()",abi.encode(address(vault)));rebate.set("feeCollector()",abi.encode(address(rm)));
        hedge.set("reserveHfTargetBps()",abi.encode(uint256(15000)));hedge.set("operationalHfBufferBps()",abi.encode(uint256(5000)));
        hedge.set("operationalHfTargetBps()",abi.encode(uint256(20000)));hedge.set("hfRepairTriggerBps()",abi.encode(uint256(14000)));
        engine.set("depositorConfigurationRevision()",abi.encode(uint256(0)));
        hedge.set("depositorConfigurationRevision()",abi.encode(uint256(0)));
        _fees(100000,0);_decision(false);_fresh();safety.registerPool(address(vault),address(engine),address(hedge),1);
    }
    function _fresh() private {rm.set("priceCache()",abi.encode(uint128(1e8),uint128(1e8),uint160(1<<96),int24(0),uint64(vm.getBlockTimestamp()),true));}
    function _decision(bool invalid) private {
        Safety.Decision memory d;d.dataFresh=true;d.action=2;d.targetTickLower= -100;d.targetTickUpper=invalid?int24(-100):int24(100);
        d.decisionHash=keccak256("canonical");engine.set("previewDecision()",abi.encode(d));
    }
    function _fees(uint128 a,uint128 b) private {npm.set("positions(uint256)",abi.encode(uint96(0),address(0),address(token0),address(token1),uint24(500),int24(-100),int24(100),uint128(1000),uint256(0),uint256(0),a,b));}
    function _observe(Safety.Kind kind) private returns(bytes32){_fresh();return safety.observe(address(vault),kind,address(0),address(0));}
    function _mature(Safety.Kind kind,uint256 window) private returns(bytes32 id){
        assertEq(_observe(kind),bytes32(0));vm.warp(vm.getBlockTimestamp()+window/2);assertEq(_observe(kind),bytes32(0));
        vm.warp(vm.getBlockTimestamp()+window/2);id=_observe(kind);assertTrue(id!=bytes32(0));
    }
    function testNormalSourceCannotCreateAnyIncident() public {
        for(uint256 i=1;i<7;++i)assertEq(_observe(Safety.Kind(i)),bytes32(0));assertEq(safety.incidentCount(),0);
    }
    function testNoCallerCanSetFaultOrReplaceSource() public {
        vm.prank(address(0xBAD));vm.expectRevert();safety.registerPool(address(vault),address(engine),address(hedge),1);
        vm.expectRevert();safety.registerPool(address(vault),address(engine),address(hedge),1);
        vm.expectRevert();safety.assertEvidence(address(vault),1,keccak256("invented narrative"));
    }
    function testUnexpectedNftOwnerIsPositiveEvidenceNotClaimOfPrincipalDrain() public {
        npm.set("ownerOf(uint256)",abi.encode(address(0xBAD)));bytes32 id=_observe(Safety.Kind.NftCustody);
        safety.assertEvidence(address(vault),1,id);vm.expectRevert();safety.assertEvidence(address(vault),2,id);
        npm.set("ownerOf(uint256)",abi.encode(address(rm)));vm.expectRevert();safety.assertEvidence(address(vault),1,id);
    }
    function testMissingNftReadCannotManufactureIncident() public {
        npm.fail("ownerOf(uint256)",true);assertEq(_observe(Safety.Kind.NftCustody),bytes32(0));
        uint256[] memory empty=new uint256[](0);rm.set("getOwnerPositions()",abi.encode(empty));assertEq(_observe(Safety.Kind.NftCustody),bytes32(0));
    }
    function testEmptyNftCannotBeUsedAsMajorPrincipalRisk() public {
        npm.set("ownerOf(uint256)",abi.encode(address(0xBAD)));
        npm.set("positions(uint256)",abi.encode(uint96(0),address(0),address(token0),address(token1),uint24(500),int24(-100),int24(100),uint128(0),uint256(0),uint256(0),uint128(1),uint128(1)));
        assertEq(_observe(Safety.Kind.NftCustody),bytes32(0));
    }
    function testUnknownAllowanceAndKnownReceivedSpender() public {
        address bad=address(0xBAD);token0.set("allowance(address,address)",abi.encode(type(uint256).max));
        bytes32 id=safety.observe(address(vault),Safety.Kind.UnexpectedAllowance,address(rm),bad);
        safety.assertEvidence(address(vault),1,id);
        assertEq(safety.observe(address(vault),Safety.Kind.UnexpectedAllowance,address(rm),SAFE),bytes32(0));
        assertEq(safety.observe(address(vault),Safety.Kind.UnexpectedAllowance,address(0xDEAD),bad),bytes32(0));
        token0.set("allowance(address,address)",abi.encode(uint256(1)));
        assertEq(safety.observe(address(vault),Safety.Kind.UnexpectedAllowance,address(rm),bad),bytes32(0));
    }
    function testBindingAndRuntimeDriftAreBoundToInstalledSource() public {
        pause.set("safe()",abi.encode(address(0xBAD)));bytes32 id=_observe(Safety.Kind.SafetyBinding);
        safety.assertEvidence(address(vault),1,id);vm.expectRevert();safety.assertEvidence(address(rm),1,id);
        engine.fail("depositorConfigurationRevision()",true);
        vm.etch(address(rm),hex"00");id=_observe(Safety.Kind.CodeChanged);safety.assertEvidence(address(vault),1,id);
    }
    function testStrategyThreePositiveObservationsOver24Hours() public {
        _decision(true);bytes32 id=_mature(Safety.Kind.StrategyInvariant,24 hours);safety.assertEvidence(address(vault),2,id);
    }
    function testRollingLocalRecurrenceNeedsPositiveRecoveryThenANewFault() public {
        bytes32 subject = bytes32(uint256(uint160(address(vault))));
        _decision(true);
        bytes32 first = _mature(Safety.Kind.StrategyInvariant, 24 hours);
        uint64 start = uint64(vm.getBlockTimestamp());
        // An unavailable reader and a restarted observation window prove nothing.
        engine.fail("previewDecision()",true);
        vm.warp(start + 1);
        _observe(Safety.Kind.StrategyInvariant);
        engine.fail("previewDecision()",false);
        vm.warp(start + 2 days);
        bytes32 refresh = _mature(Safety.Kind.StrategyInvariant, 24 hours);
        assertNotEq(first, refresh);
        assertFalse(safety.verifiedRecurrence(subject, 2, first, refresh, start));
        vm.warp(start + 4 days);
        _decision(false);
        _observe(Safety.Kind.StrategyInvariant);
        vm.warp(start + 5 days);
        _decision(true);
        bytes32 next = _mature(Safety.Kind.StrategyInvariant, 24 hours);
        safety.assertEvidence(address(vault), 2, next);
        assertTrue(safety.verifiedRecurrence(subject, 2, first, next, start));
        assertFalse(safety.verifiedRecurrence(subject, 2, first, next, start + 4 days));
        assertFalse(safety.verifiedRecurrence(subject, 2, first, refresh, start));
        assertFalse(safety.verifiedRecurrence(subject, 1, first, next, start));
        assertFalse(safety.verifiedRecurrence(bytes32(uint256(1)), 2, first, next, start));
    }

    function testReversibleClearanceRequiresPositiveHealthyRecovery() public {
        _decision(true);bytes32 id=_mature(Safety.Kind.StrategyInvariant,24 hours);
        vm.expectRevert();safety.assertCleared(address(vault),2,id);
        _decision(false);_fresh();safety.assertCleared(address(vault),2,id);
        vm.expectRevert();safety.assertCleared(address(vault),1,id);
        rm.set("priceCache()",abi.encode(uint128(1e8),uint128(1e8),uint160(1<<96),int24(0),uint64(1),true));
        vm.expectRevert();safety.assertCleared(address(vault),2,id);
    }
    function testDependencyReadFailureCannotPretendIncidentCleared() public {
        _decision(true);bytes32 strategy=_mature(Safety.Kind.StrategyInvariant,24 hours);
        engine.fail("previewDecision()",true);_fresh();
        vm.expectRevert();safety.assertCleared(address(vault),2,strategy);
        vm.expectRevert(Safety.EvidenceUnavailable.selector);safety.assertEvidence(address(vault),2,strategy);
        safety.observe(address(vault),Safety.Kind.StrategyInvariant,address(0),address(0));
        engine.fail("previewDecision()",false);
        safety.assertEvidence(address(vault),2,strategy);
        engine.fail("depositorConfigurationRevision()",true);
        vm.expectRevert(Safety.EvidenceUnavailable.selector);safety.assertEvidence(address(vault),2,strategy);
        engine.fail("depositorConfigurationRevision()",false);
        rebate.set("NORMAL_BPS()",abi.encode(uint256(999)));
        bytes32 commission=_mature(Safety.Kind.CommissionInvariant,72 hours);
        rebate.set("NORMAL_BPS()",abi.encode(uint256(1000)));_fresh();
        safety.assertCleared(address(vault),3,commission);
        treasury.fail("sourceOf(address)",true);
        vm.expectRevert();safety.assertCleared(address(vault),3,commission);
    }
    function testBaseEmitterReadsActualObjectiveSafetyForFaultAndClearance() public {
        vm.chainId(8453);
        address baseRouter=0x881e3A65B4d4a04dD529061dd0071cf975F58bCD;
        RemoteRouterFixture routerCode=new RemoteRouterFixture();
        vm.etch(baseRouter,address(routerCode).code);
        vm.etch(SAFE,address(vault).code);
        GovernanceRemoteIncidentEmitter emitter=new GovernanceRemoteIncidentEmitter(SAFE,address(safety));
        vm.prank(SAFE);emitter.bindReceiver(address(0xBEEF));
        _decision(true);bytes32 id=_mature(Safety.Kind.StrategyInvariant,24 hours);
        vm.deal(address(this),1 ether);
        emitter.relayIncident{value:0.001 ether}(address(vault),bytes32("instance"),2,id,false);
        _decision(false);_fresh();vm.warp(block.timestamp+1);_fresh();
        emitter.relayIncident{value:0.001 ether}(address(vault),bytes32("instance"),2,id,true);
        bytes memory payload=RemoteRouterFixture(baseRouter).data();
        (uint8 kind,,,,uint8 reason,uint256 chain)=abi.decode(payload,(uint8,bytes32,bytes32,uint64,uint8,uint256));
        assertEq(kind,6);assertEq(reason,2);assertEq(chain,8453);
    }
    function testRepeatedMinuteKeeperCannotAccelerateWindowOrEarnMoney() public {
        _decision(true);for(uint256 i;i<100;++i){vm.warp(vm.getBlockTimestamp()+1 minutes);assertEq(_observe(Safety.Kind.StrategyInvariant),bytes32(0));}
        assertEq(safety.incidentCount(),0);assertEq(address(safety).balance,0);
    }
    function testRecoveredStateAndVotedRevisionInvalidateStrategyEvidence() public {
        _decision(true);bytes32 id=_mature(Safety.Kind.StrategyInvariant,24 hours);
        _decision(false);assertEq(_observe(Safety.Kind.StrategyInvariant),bytes32(0));vm.expectRevert();safety.assertEvidence(address(vault),2,id);
        _decision(true);assertEq(_observe(Safety.Kind.StrategyInvariant),bytes32(0));
        vm.expectRevert();safety.assertEvidence(address(vault),2,id);
        engine.set("depositorConfigurationRevision()",abi.encode(uint256(1)));vm.expectRevert();safety.assertEvidence(address(vault),2,id);
    }
    function testExpiredObservationDoesNotResurrectOldWindow() public {
        _decision(true);bytes32 id=_mature(Safety.Kind.StrategyInvariant,24 hours);
        vm.warp(vm.getBlockTimestamp()+24 hours+1);_fresh();vm.expectRevert();safety.assertEvidence(address(vault),2,id);
        assertEq(_observe(Safety.Kind.StrategyInvariant),bytes32(0));vm.expectRevert();safety.assertEvidence(address(vault),2,id);
    }
    function testExternalPanicGenericRevertAndStaleOracleAreNotEvidence() public {
        engine.fail("previewDecision()",true);assertEq(_observe(Safety.Kind.StrategyInvariant),bytes32(0));
        engine.fail("previewDecision()",false);_decision(true);
        rm.set("priceCache()",abi.encode(uint128(1e8),uint128(1e8),uint160(1<<96),int24(0),uint64(1),true));
        assertEq(safety.observe(address(vault),Safety.Kind.StrategyInvariant,address(0),address(0)),bytes32(0));
    }
    function testInsufficientGasDoesNotRecordFailure() public {
        _decision(true);vm.expectRevert(Safety.InsufficientObservationGas.selector);
        safety.observe{gas:2_000_000}(address(vault),Safety.Kind.StrategyInvariant,address(0),address(0));assertEq(safety.incidentCount(),0);
    }
    function testDnHfDeclineAloneIsNotBugButInvalidFixedConfigurationIs() public {
        assertEq(_observe(Safety.Kind.StrategyInvariant),bytes32(0));
        hedge.set("operationalHfTargetBps()",abi.encode(uint256(25000)));bytes32 id=_mature(Safety.Kind.StrategyInvariant,24 hours);
        safety.assertEvidence(address(vault),2,id);
    }
    function testCommissionMismatchWithActualDueFeesOver72Hours() public {
        rebate.set("NORMAL_BPS()",abi.encode(uint256(999)));bytes32 id=_mature(Safety.Kind.CommissionInvariant,72 hours);
        safety.assertEvidence(address(vault),3,id);rebate.set("NORMAL_BPS()",abi.encode(uint256(1000)));
        vm.expectRevert();safety.assertEvidence(address(vault),3,id);
        _observe(Safety.Kind.CommissionInvariant);rebate.set("NORMAL_BPS()",abi.encode(uint256(999)));
        assertEq(_observe(Safety.Kind.CommissionInvariant),bytes32(0));vm.expectRevert();safety.assertEvidence(address(vault),3,id);
    }
    function testNoFeesRoundingAndZeroRateCannotManufactureCommissionBug() public {
        rebate.set("NORMAL_BPS()",abi.encode(uint256(999)));_fees(0,0);assertEq(_observe(Safety.Kind.CommissionInvariant),bytes32(0));
        _fees(1,1);assertEq(_observe(Safety.Kind.CommissionInvariant),bytes32(0));
    }
    function testBothRatesChangingTogetherCannotHideDriftFromInstalledRate() public {
        vault.set("commissionRate()",abi.encode(uint256(0)));rebate.set("NORMAL_BPS()",abi.encode(uint256(0)));
        bytes32 id=_mature(Safety.Kind.CommissionInvariant,72 hours);safety.assertEvidence(address(vault),3,id);
    }
    function testUncrystallizedTradingGrowthCountsButNotPrincipal() public {
        _fees(0,0);rebate.set("NORMAL_BPS()",abi.encode(uint256(999)));
        dex.set("slot0()",abi.encode(uint160(1<<96),int24(0),uint16(0),uint16(0),uint16(0),uint8(0),true));
        dex.set("feeGrowthGlobal0X128()",abi.encode(uint256(1<<128)));dex.set("feeGrowthGlobal1X128()",abi.encode(uint256(0)));
        dex.set("ticks(int24)",abi.encode(uint128(1000),int128(0),uint256(0),uint256(0),int56(0),uint160(0),uint32(0),true));
        bytes32 id=_mature(Safety.Kind.CommissionInvariant,72 hours);safety.assertEvidence(address(vault),3,id);
        dex.fail("feeGrowthGlobal0X128()",true);vm.expectRevert();safety.assertEvidence(address(vault),3,id);
    }
    function testObservationScheduleCannotBeAcceleratedAndDuplicateDoesNotAddIncident() public {
        _decision(true);_observe(Safety.Kind.StrategyInvariant);
        assertEq(safety.nextObservationAt(address(vault),Safety.Kind.StrategyInvariant,address(0),address(0)),vm.getBlockTimestamp()+12 hours);
        _observe(Safety.Kind.StrategyInvariant);assertEq(safety.incidentCount(),0);
        vm.warp(vm.getBlockTimestamp()+12 hours);_observe(Safety.Kind.StrategyInvariant);
        vm.warp(vm.getBlockTimestamp()+12 hours);bytes32 id=_observe(Safety.Kind.StrategyInvariant);
        assertEq(_observe(Safety.Kind.StrategyInvariant),id);assertEq(safety.incidentCount(),1);
    }
    function testRebateUnderfundingIsNotLPPrincipalDrain() public {
        token0.set("balanceOf(address)",abi.encode(uint256(0)));rebate.set("reserved0()",abi.encode(uint256(1e9)));
        assertEq(_observe(Safety.Kind.CommissionInvariant),bytes32(0));assertEq(safety.incidentCount(),0);
    }
    function testSafePauseAndExitOnlyCannotBecomeGovernanceBugEvidence() public {
        pause.set("exitOnly()",abi.encode(true));_decision(true);rebate.set("NORMAL_BPS()",abi.encode(uint256(999)));
        assertEq(_observe(Safety.Kind.StrategyInvariant),bytes32(0));assertEq(_observe(Safety.Kind.CommissionInvariant),bytes32(0));
    }
    function testUnknownSourceVersionFailsClosed() public {
        SafetyReadFixture other=new SafetyReadFixture();safety.registerPool(address(other),address(engine),address(0),0);
        vm.expectRevert();safety.observe(address(other),Safety.Kind.CodeChanged,address(0),address(0));
    }
}

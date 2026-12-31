// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {GovernanceCommandJournal, ICommandCatalogue} from "../../src/multichain/GovernanceCommandJournal.sol";
import {GovernanceTypes as G} from "../../src/GovernanceTypes.sol";
import {Test} from "forge-std/Test.sol";
import {GovernanceProofChainReceiver as Receiver} from "../../src/multichain/GovernanceProofChainReceiver.sol";
import {RemoteNetworkTypes as N} from "../../src/multichain/RemoteNetworkTypes.sol";
import {CanonicalFinalityStore} from "../../src/multichain/CanonicalFinalityStore.sol";
import {RollupStateOracle} from "../../src/multichain/RollupStateOracle.sol";
import {FinalizedStateProofVerifier} from "../../src/FinalizedStateProofVerifier.sol";
import {GovernanceChainGateway as Gateway} from "../../src/GovernanceChainGateway.sol";
import {GovernanceCCIPMessage} from "../../src/GovernanceChainReceiver.sol";

contract ProofReceiverCodeBoundary {}

/// @notice Real MPT verifier, root store and receipt adapter. Only the remote
/// consensus observation and CCIP delivery are injected fixture boundaries.
contract ProofChainReceiverTest is Test {
    Receiver private receiver;
    CanonicalFinalityStore private roots;
    RollupStateOracle.Source private source;
    address private gateway;
    address private router;
    address private endpoint = address(0xBA5E);
    address private oracle = address(0xE710);
    bytes32 private endpointHash = keccak256("received canonical source coordinator code");

    function setUp() public {
        vm.chainId(42161);vm.warp(100 days);
        gateway=address(new ProofReceiverCodeBoundary());router=address(new ProofReceiverCodeBoundary());
        roots=new CanonicalFinalityStore(address(this),oracle,router);roots.configureAdmissions(address(this));
        source=RollupStateOracle.Source(8453,keccak256("received Base network"),1,address(0xA110),keccak256("received OP anchor"));
        roots.installPolicy(source);
        receiver=new Receiver(gateway,8453,source.network,endpoint,endpointHash,new FinalizedStateProofVerifier(roots));
    }
    function _rlp(bytes memory raw)private pure returns(bytes memory){
        if(raw.length==1&&uint8(raw[0])<128)return raw;
        return raw.length<=55?bytes.concat(bytes1(uint8(128+raw.length)),raw):bytes.concat(hex"b8",bytes1(uint8(raw.length)),raw);
    }
    function _list(bytes memory raw)private pure returns(bytes memory){
        return raw.length<=55?bytes.concat(bytes1(uint8(192+raw.length)),raw):bytes.concat(hex"f8",bytes1(uint8(raw.length)),raw);
    }
    function _word(bytes32 value)private pure returns(bytes memory raw){
        uint256 offset;while(offset<32&&value[offset]==0)++offset;raw=new bytes(32-offset);
        for(uint256 i;i<raw.length;++i)raw[i]=value[offset+i];
    }
    function _deliver(RollupStateOracle.Root memory root)private{
        GovernanceCCIPMessage.Inbound memory m=GovernanceCCIPMessage.Inbound(keccak256(abi.encode(root)),5009297550715157269,
            abi.encode(oracle),abi.encode(block.chainid,address(roots),root),new GovernanceCCIPMessage.TokenAmount[](0));
        vm.prank(router);roots.ccipReceive(m);
    }
    function _proof(bytes32 key,bytes32 value,uint8 status)private returns(Receiver.Proof memory p){
        bytes32 slot=keccak256(abi.encode(key,uint256(0)));p.storageProof=new bytes[](1);
        p.storageProof[0]=_list(bytes.concat(_rlp(bytes.concat(hex"20",keccak256(abi.encode(slot)))),_rlp(_rlp(_word(value)))));
        bytes memory account=_list(bytes.concat(hex"8080",_rlp(abi.encodePacked(keccak256(p.storageProof[0]))),_rlp(abi.encodePacked(endpointHash))));
        bytes[]memory accounts=new bytes[](1);accounts[0]=_list(bytes.concat(_rlp(bytes.concat(hex"20",keccak256(abi.encodePacked(endpoint)))),_rlp(account)));
        bytes32 blockHash=keccak256(abi.encode(key,value,block.timestamp));
        _deliver(RollupStateOracle.Root(source,blockHash,keccak256(accounts[0]),1,uint64(block.timestamp),uint64(block.timestamp),address(0),false));
        p.state=FinalizedStateProofVerifier.State(8453,source.network,blockHash,endpoint,endpointHash,accounts);p.status=status;
    }
    function _revoke(Receiver.Proof memory p)private{
        _deliver(RollupStateOracle.Root(source,p.state.blockHash,bytes32(uint256(1)),1,uint64(block.timestamp),uint64(block.timestamp),address(0),true));
    }
    function _useIrrevocableSource()private{
        source.kind=2;
        roots=new CanonicalFinalityStore(address(this),oracle,router);
        roots.configureAdmissions(address(this));
        roots.installPolicy(source);
        receiver=new Receiver(gateway,8453,source.network,endpoint,endpointHash,new FinalizedStateProofVerifier(roots));
    }
    function testReceiptsRequireExactIdentityKeyValueAndFinality()public{
        _useIrrevocableSource();
        bytes32 digest=keccak256("installation envelope");bytes32 receipt=keccak256("canonical typed receipt");
        Receiver.Proof memory p=_proof(N.receiptKey(digest,1),receipt,1);
        assertTrue(receiver.verifyReceipt(digest,receipt,abi.encode(p)));
        assertFalse(receiver.verifyReceipt(digest,bytes32(uint256(1)),abi.encode(p)));
        p.status=2;assertFalse(receiver.verifyReceipt(digest,receipt,abi.encode(p)));p.status=1;
        p.state.codeHash=keccak256("fake endpoint");vm.expectRevert();receiver.verifyReceipt(digest,receipt,abi.encode(p));p.state.codeHash=endpointHash;
        p.state.network=keccak256("different network");vm.expectRevert();receiver.verifyReceipt(digest,receipt,abi.encode(p));p.state.network=source.network;
        vm.expectRevert(CanonicalFinalityStore.InvalidRoot.selector);_revoke(p);
        assertTrue(receiver.verifyReceipt(digest,receipt,abi.encode(p)));
    }
    function testCapacityLedgerRequiresIrrevocableProofOfTheExactEffectiveChange() public {
        bytes32 pool = keccak256("capacity pool");
        vm.mockCall(gateway, abi.encodeWithSignature("catalogue()"), abi.encode(address(this)));
        vm.mockCall(gateway, abi.encodeWithSignature("registry()"), abi.encode(address(this)));
        vm.mockCall(address(this), abi.encodeWithSignature("remotePoolChain(bytes32)",pool), abi.encode(uint256(8453)));
        GovernanceCommandJournal journal = new GovernanceCommandJournal(Gateway(gateway), ICommandCatalogue(address(this)));
        uint64 order = 13;
        uint64 eta = uint64(block.timestamp);
        G.CapacityState memory state = G.CapacityState(2,order,5);
        bytes32 digest = G.capacityReceiptId(8453,pool,order,1,eta);
        bytes32 key = N.receiptKey(digest,6);
        bytes32 value = keccak256(abi.encode(state));
        vm.mockCall(gateway,abi.encodeWithSignature("capacityReceiptAdapter(bytes32)",pool),abi.encode(address(receiver)));
        Receiver.Proof memory proof = _proof(key,value,6);
        vm.expectRevert(); journal.confirmCapacity(pool,order,1,eta,state,abi.encode(proof));
        _useIrrevocableSource();
        vm.mockCall(gateway,abi.encodeWithSignature("capacityReceiptAdapter(bytes32)",pool),abi.encode(address(receiver)));
        proof = _proof(key,value,6);
        vm.expectRevert(); journal.confirmCapacity(pool,order,0,eta,state,abi.encode(proof));
        vm.expectRevert(); journal.confirmCapacity(pool,order,1,eta+1,state,abi.encode(proof));
        journal.confirmCapacity(pool,order,1,eta,state,abi.encode(proof));
        assertEq(journal.capacityConfirmedAt(digest),block.timestamp);
    }

    function testRevocableOpRootCannotAuthorizeAnyLifecycleReceipt()public{
        bytes32 digest=keccak256("remote lifecycle");
        for(uint8 status;status<=6;++status){
            bytes32 receipt=keccak256(abi.encode(digest,status));
            Receiver.Proof memory p=_proof(N.receiptKey(digest,status),receipt,status);
            assertFalse(receiver.verifyReceipt(digest,receipt,abi.encode(p)));
        }
    }
    function testDispatchHasNoCallerChosenAuthorityValueOrChain()public{
        Gateway.Envelope memory e=Gateway.Envelope(Gateway.Kind.Installation,42161,8453,bytes32(uint256(1)),bytes32(uint256(2)),
            bytes32(uint256(3)),bytes32(uint256(4)),0,1,uint64(block.timestamp),uint64(block.timestamp+7 days),0);
        assertEq(receiver.quoteDispatch(abi.encode(e)),0);
        vm.expectRevert();receiver.dispatch(abi.encode(e),address(this));
        vm.prank(gateway);receiver.dispatch(abi.encode(e),address(this));
        vm.deal(gateway,1);vm.expectRevert();vm.prank(gateway);receiver.dispatch{value:1}(abi.encode(e),address(this));
        e.targetChainId=1;vm.expectRevert();vm.prank(gateway);receiver.dispatch(abi.encode(e),address(this));
    }
    function testIncidentProofIsIdempotentAgeBoundedAndRevocationAware()public{
        bytes32 pool=keccak256("pool");bytes32 evidence=keccak256("current native incident");uint64 at_=uint64(block.timestamp);
        Receiver.Proof memory p=_proof(keccak256(abi.encode("INCIDENT_V1",pool,uint8(2),evidence,at_)),keccak256(abi.encode(at_,false)),0);
        assertTrue(receiver.submitIncident(pool,2,evidence,at_,false,p));
        assertEq(receiver.currentObjectiveIncident(pool,2),evidence);
        assertFalse(receiver.submitIncident(pool,2,evidence,at_,false,p));
        assertTrue(receiver.verifyObjectiveIncident(pool,2,evidence));
        vm.expectRevert();receiver.submitIncident(pool,2,evidence,at_,true,p);
        vm.warp(block.timestamp+10 days+1);vm.expectRevert();receiver.submitIncident(pool,2,evidence,at_,false,p);
        assertFalse(receiver.verifyObjectiveIncident(pool,2,evidence));
        assertFalse(receiver.verifyObjectiveClearance(pool,2,evidence));
        assertEq(receiver.currentObjectiveIncident(pool,2),evidence);
        _revoke(p);assertFalse(receiver.verifyObjectiveIncident(pool,2,evidence));
    }
    function testFinalizedClearanceCannotBeUndoneByOldIncidentAndNewFaultCanRefresh()public{
        bytes32 pool=keccak256("recoverable pool");bytes32 evidence=keccak256("recoverable fault");
        uint64 first=uint64(block.timestamp);
        Receiver.Proof memory incident=_proof(keccak256(abi.encode("INCIDENT_V1",pool,uint8(2),evidence,first)),
            keccak256(abi.encode(first,false)),0);
        assertTrue(receiver.submitIncident(pool,2,evidence,first,false,incident));
        vm.warp(block.timestamp+1 days);
        uint64 cleared=uint64(vm.getBlockTimestamp());
        Receiver.Proof memory recovery=_proof(keccak256(abi.encode("INCIDENT_CLEAR_V1",pool,uint8(2),evidence,cleared)),
            keccak256(abi.encode(cleared)),0);
        assertTrue(receiver.submitIncidentClearance(pool,2,evidence,cleared,recovery));
        assertFalse(receiver.verifyObjectiveIncident(pool,2,evidence));
        vm.expectRevert();receiver.submitIncident(pool,2,evidence,first,false,incident);
        vm.warp(vm.getBlockTimestamp()+1);
        uint64 next=uint64(vm.getBlockTimestamp());
        Receiver.Proof memory refreshed=_proof(keccak256(abi.encode("INCIDENT_V1",pool,uint8(2),evidence,next)),
            keccak256(abi.encode(next,false)),0);
        assertTrue(receiver.submitIncident(pool,2,evidence,next,false,refreshed));
        assertTrue(receiver.verifyObjectiveIncident(pool,2,evidence));
    }
    function _recordFault(bytes32 pool, uint8 reason, bytes32 evidence, bool permanent) private {
        uint64 at_ = uint64(vm.getBlockTimestamp());
        Receiver.Proof memory p = _proof(keccak256(abi.encode("INCIDENT_V1",pool,reason,evidence,at_)),
            keccak256(abi.encode(at_,permanent)),0);
        assertTrue(receiver.submitIncident(pool,reason,evidence,at_,permanent,p));
    }
    function _recordRecovery(bytes32 pool, uint8 reason, bytes32 evidence) private returns (Receiver.Proof memory p) {
        uint64 at_ = uint64(vm.getBlockTimestamp());
        p = _proof(keccak256(abi.encode("INCIDENT_CLEAR_V1",pool,reason,evidence,at_)),keccak256(abi.encode(at_)),0);
        assertTrue(receiver.submitIncidentClearance(pool,reason,evidence,at_,p));
    }
    function testProofRecurrenceRequiresIrrevocableRecoveryThenFreshDistinctEvidence() public {
        _useIrrevocableSource();
        bytes32 pool = bytes32("pool");
        uint64 start = uint64(vm.getBlockTimestamp());
        _recordFault(pool, 2, "first", false);
        vm.warp(uint256(start) + 10 days + 1);
        uint64 recovery = uint64(vm.getBlockTimestamp());
        _recordRecovery(pool, 2, "first");
        _recordFault(pool, 2, "at recovery", false);
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "at recovery", start));
        vm.warp(uint256(recovery) + 1);
        _recordFault(pool, 2, "second", false);
        assertTrue(receiver.verifiedRecurrence(pool, 2, "first", "second", start));
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "second", recovery));
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "first", start));
        assertFalse(receiver.verifiedRecurrence(pool, 3, "first", "second", start));
        assertFalse(receiver.verifiedRecurrence("other", 2, "first", "second", start));
        vm.warp(uint256(recovery) + 10 days + 2);
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "second", start));
    }
    function testProofRecurrenceRejectsRevocableAndRevokedRecovery() public {
        bytes32 pool = bytes32("pool");
        uint64 start = uint64(vm.getBlockTimestamp());
        _recordFault(pool, 2, "first", false);
        vm.warp(uint256(start) + 1);
        Receiver.Proof memory recovery = _recordRecovery(pool, 2, "first");
        vm.warp(uint256(start) + 2);
        _recordFault(pool, 2, "second", false);
        assertTrue(receiver.verifyObjectiveIncident(pool, 2, "second"));
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "second", start));
        _revoke(recovery);
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "second", start));
    }
    function testProofRecurrenceRejectsPermanentPredecessorAndRefreshedOverlap() public {
        _useIrrevocableSource();
        bytes32 pool = bytes32("pool");
        uint64 start = uint64(vm.getBlockTimestamp());
        _recordFault(pool, 1, "principal", true);
        _recordFault(pool, 2, "first", false);
        vm.warp(uint256(start) + 1);
        _recordFault(pool, 2, "second", false);
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "second", start));
        vm.warp(uint256(start) + 2);
        _recordRecovery(pool, 1, "principal");
        _recordRecovery(pool, 2, "first");
        vm.warp(uint256(start) + 3);
        _recordFault(pool, 1, "new", false);
        _recordFault(pool, 2, "second", false);
        assertFalse(receiver.verifiedRecurrence(pool, 1, "principal", "new", start));
        assertFalse(receiver.verifiedRecurrence(pool, 2, "first", "second", start));
    }
    function testPermanentPrincipalDrainDoesNotExpire()public{
        bytes32 pool=keccak256("drained pool");bytes32 evidence=keccak256("principal evidence");
        uint64 first=uint64(block.timestamp);
        Receiver.Proof memory incident=_proof(keccak256(abi.encode("INCIDENT_V1",pool,uint8(1),evidence,first)),
            keccak256(abi.encode(first,true)),0);
        assertTrue(receiver.submitIncident(pool,1,evidence,first,true,incident));
        vm.warp(block.timestamp+30 days);
        assertTrue(receiver.verifyObjectiveIncident(pool,1,evidence));
    }
    function testPermanentPrincipalDrainIgnoresEvenAnEarlierClearanceRecord()public{
        bytes32 pool=keccak256("drain with unrelated clearance");bytes32 evidence=keccak256("principal evidence");
        uint64 cleared=uint64(vm.getBlockTimestamp());
        Receiver.Proof memory recovery=_proof(keccak256(abi.encode("INCIDENT_CLEAR_V1",pool,uint8(1),evidence,cleared)),
            keccak256(abi.encode(cleared)),0);
        assertTrue(receiver.submitIncidentClearance(pool,1,evidence,cleared,recovery));
        vm.warp(vm.getBlockTimestamp()+1);
        uint64 observed=uint64(vm.getBlockTimestamp());
        Receiver.Proof memory incident=_proof(keccak256(abi.encode("INCIDENT_V1",pool,uint8(1),evidence,observed)),
            keccak256(abi.encode(observed,true)),0);
        assertTrue(receiver.submitIncident(pool,1,evidence,observed,true,incident));
        assertTrue(receiver.verifyObjectiveIncident(pool,1,evidence));
    }
    function testRevokedClearanceCannotSuppressAnUnexpiredIncident()public{
        bytes32 pool=keccak256("pool with revoked recovery");bytes32 evidence=keccak256("fault");
        uint64 first=uint64(vm.getBlockTimestamp());
        Receiver.Proof memory incident=_proof(keccak256(abi.encode("INCIDENT_V1",pool,uint8(2),evidence,first)),
            keccak256(abi.encode(first,false)),0);
        receiver.submitIncident(pool,2,evidence,first,false,incident);
        vm.warp(vm.getBlockTimestamp()+1 hours);
        uint64 cleared=uint64(vm.getBlockTimestamp());
        Receiver.Proof memory recovery=_proof(keccak256(abi.encode("INCIDENT_CLEAR_V1",pool,uint8(2),evidence,cleared)),
            keccak256(abi.encode(cleared)),0);
        receiver.submitIncidentClearance(pool,2,evidence,cleared,recovery);
        assertFalse(receiver.verifyObjectiveIncident(pool,2,evidence));
        assertFalse(receiver.verifyObjectiveClearance(pool,2,evidence));
        assertEq(receiver.currentObjectiveIncident(pool,2),evidence);
        _revoke(recovery);
        assertTrue(receiver.verifyObjectiveIncident(pool,2,evidence));
        assertEq(receiver.currentObjectiveIncident(pool,2),evidence);
        assertFalse(receiver.submitIncident(pool,2,evidence,first,false,incident));
    }
    function testIrrevocableClearanceIsExactAndExpiresWhenFaultReturns()public{
        _useIrrevocableSource();
        bytes32 pool=bytes32("pool");bytes32 evidence=bytes32("incident");
        uint64 t=uint64(vm.getBlockTimestamp());
        Receiver.Proof memory p=_proof(keccak256(abi.encode("INCIDENT_CLEAR_V1",pool,uint8(2),evidence,t)),keccak256(abi.encode(t)),0);
        receiver.submitIncidentClearance(pool,2,evidence,t,p);
        assertTrue(receiver.verifyObjectiveClearance(pool,2,evidence));
        assertFalse(receiver.verifyObjectiveClearance(pool,2,bytes32("different")));
        vm.warp(uint256(t)+1);++t;
        p=_proof(keccak256(abi.encode("INCIDENT_V1",pool,uint8(2),evidence,t)),keccak256(abi.encode(t,false)),0);
        receiver.submitIncident(pool,2,evidence,t,false,p);
        assertFalse(receiver.verifyObjectiveClearance(pool,2,evidence));
    }

    function testSafetyCompanyAndRecoveryProofsUseSeparateNamespaces()public{
        _useIrrevocableSource();
        bytes32 pool=keccak256("canonical pool");bytes32 value=keccak256("canonical safe state");
        Receiver.Proof memory p=_proof(keccak256(abi.encode("SAFETY_V1",pool,uint64(3))),value,0);
        assertTrue(receiver.verifySafety(pool,3,value,abi.encode(p)));
        assertFalse(receiver.verifyPoolRecovery(pool,value,abi.encode(p)));
        p=_proof(keccak256(abi.encode("POOL_RECOVERY_V1",pool,value,address(receiver))),value,0);
        assertTrue(receiver.verifyPoolRecovery(pool,value,abi.encode(p)));
        assertFalse(receiver.verifyInstallationRecovery(pool,value,abi.encode(p)));
        assertFalse(receiver.verifyReceiverRecovery(1,pool,value,address(receiver),abi.encode(p)));
        p=_proof(keccak256(abi.encode("INSTALLATION_RECOVERY_V1",pool,value,address(receiver))),value,0);
        assertTrue(receiver.verifyInstallationRecovery(pool,value,abi.encode(p)));
        address replacement=address(0xBEEF);
        p=_proof(keccak256(abi.encode("POOL_RECOVERY_V1",pool,value,replacement)),value,0);
        assertTrue(receiver.verifyReceiverRecovery(0,pool,value,replacement,abi.encode(p)));
        assertFalse(receiver.verifyReceiverRecovery(0,pool,value,address(0xCAFE),abi.encode(p)));
        p=_proof(keccak256(abi.encode("INSTALLATION_RECOVERY_V1",pool,value,replacement)),value,0);
        assertTrue(receiver.verifyReceiverRecovery(1,pool,value,replacement,abi.encode(p)));
        bytes32 model=keccak256("company model");
        p=_proof(keccak256(abi.encode("COMPANY_INSTALLATION",uint256(8453),endpoint,model,value)),value,0);
        assertTrue(receiver.verifyCompanyInstallation(8453,endpoint,model,value,abi.encode(p)));
        assertFalse(receiver.verifyCompanyInstallation(1,endpoint,model,value,abi.encode(p)));
    }
    function testRevocableOpRootCannotAuthorizeOtherOneWayGatewayActions()public{
        bytes32 pool=keccak256("pool");bytes32 value=keccak256("value");
        Receiver.Proof memory p=_proof(keccak256(abi.encode("SAFETY_V1",pool,uint64(3))),value,0);
        assertFalse(receiver.verifySafety(pool,3,value,abi.encode(p)));
        p=_proof(keccak256(abi.encode("POOL_RECOVERY_V1",pool,value,address(receiver))),value,0);
        assertFalse(receiver.verifyPoolRecovery(pool,value,abi.encode(p)));
        p=_proof(keccak256(abi.encode("INSTALLATION_RECOVERY_V1",pool,value,address(receiver))),value,0);
        assertFalse(receiver.verifyInstallationRecovery(pool,value,abi.encode(p)));
        assertFalse(receiver.verifyReceiverRecovery(1,pool,value,address(receiver),abi.encode(p)));
        bytes32 model=keccak256("model");
        p=_proof(keccak256(abi.encode("COMPANY_INSTALLATION",uint256(8453),endpoint,model,value)),value,0);
        assertFalse(receiver.verifyCompanyInstallation(8453,endpoint,model,value,abi.encode(p)));
    }
}

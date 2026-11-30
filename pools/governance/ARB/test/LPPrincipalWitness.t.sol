// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Vm} from "forge-std/Vm.sol";
import {Test} from "forge-std/Test.sol";
import {LPPrincipalWitness,IIncidentArbSys} from "../src/LPPrincipalWitness.sol";
import {ObjectivePoolSafety} from "../src/ObjectivePoolSafety.sol";

contract LPPrincipalWitnessTest is Test {
    LPPrincipalWitness internal witness;
    string internal fixture;
    LPPrincipalWitness.Binding internal binding;
    function setUp() public {
        vm.chainId(42161);witness=new LPPrincipalWitness();fixture=vm.readFile("test/fixtures/principal-witness.json");
        binding=LPPrincipalWitness.Binding(vm.parseJsonAddress(fixture,".binding.vault"),vm.parseJsonAddress(fixture,".binding.manager"),vm.parseJsonAddress(fixture,".binding.npm"),vm.parseJsonAddress(fixture,".binding.dex"),vm.parseJsonAddress(fixture,".binding.token0"),vm.parseJsonAddress(fixture,".binding.token1"),vm.parseJsonBytes32(fixture,".binding.vaultCode"),vm.parseJsonBytes32(fixture,".binding.managerCode"));
    }
    function _case(string memory prefix,uint256 i) private view returns(LPPrincipalWitness.Proof memory p){
        string memory k=string.concat(prefix,"[",vm.toString(i),"]");
        p.header=vm.parseJsonBytes(fixture,string.concat(k,".header"));p.parentHeader=vm.parseJsonBytes(fixture,string.concat(k,".parentHeader"));
        p.receipt=vm.parseJsonBytes(fixture,string.concat(k,".receipt"));p.transactionIndex=vm.parseJsonUint(fixture,string.concat(k,".transactionIndex"));p.tokenIndex=vm.parseJsonUint(fixture,string.concat(k,".tokenIndex"));
        p.receiptProof=abi.decode(vm.parseJson(fixture,string.concat(k,".receiptProof")),(bytes[]));
        p.vaultAccountProof=abi.decode(vm.parseJson(fixture,string.concat(k,".vaultAccountProof")),(bytes[]));
        p.sharesProof=abi.decode(vm.parseJson(fixture,string.concat(k,".sharesProof")),(bytes[]));
        p.managerAccountProof=abi.decode(vm.parseJson(fixture,string.concat(k,".managerAccountProof")),(bytes[]));
        p.positionProof=abi.decode(vm.parseJson(fixture,string.concat(k,".positionProof")),(bytes[]));
        p.precedingReceipts=abi.decode(vm.parseJson(fixture,string.concat(k,".precedingReceipts")),(bytes[]));
        p.precedingProofs=abi.decode(vm.parseJson(fixture,string.concat(k,".precedingProofs")),(bytes[][]));
    }
    function _anchor(LPPrincipalWitness.Proof memory p) private {
        vm.mockCall(address(100),abi.encodeCall(IIncidentArbSys.arbBlockHash,(uint256(100))),abi.encode(keccak256(p.header)));
        witness.anchor(p.header);
    }
    function testAllPositivePrincipalWitnesses() public {
        for(uint256 i;i<5;++i){LPPrincipalWitness.Proof memory p=_case(".valid",i);_anchor(p);
            uint256 gasBefore=gasleft();
            bytes32 id=witness.verify(p,binding);
            uint256 proofGas=gasBefore-gasleft();
            assertTrue(id!=bytes32(0));
            // Include caller-side encoding/return overhead in the same conservative gas ceiling.
            assertLt(proofGas,3_000_000,"bounded one-incident proof");
        }
    }
    function testEveryFalsePositiveOrForgeryRejected() public {
        for(uint256 i;i<31;++i){LPPrincipalWitness.Proof memory p=_case(".invalid",i);_anchor(p);
            vm.expectRevert();witness.verify(p,binding);
        }
    }
    function testUnanchoredHeaderAndWrongChainCannotBeTrusted() public {
        LPPrincipalWitness.Proof memory p=_case(".valid",0);vm.expectRevert();witness.verify(p,binding);
        vm.mockCall(address(100),abi.encodeCall(IIncidentArbSys.arbBlockHash,(uint256(100))),abi.encode(bytes32(uint256(7))));
        vm.expectRevert();witness.anchor(p.header);_anchor(p);vm.chainId(1);vm.expectRevert();witness.verify(p,binding);
    }
    function testBackfillRequiresAuthenticatedChildAndEveryParentLink() public {
        LPPrincipalWitness.Proof memory p=_case(".valid",0);bytes[] memory ancestors=new bytes[](1);ancestors[0]=p.parentHeader;
        vm.expectRevert();witness.anchorAncestors(p.header,ancestors);_anchor(p);
        assertEq(witness.anchorAncestors(p.header,ancestors),keccak256(p.parentHeader));assertTrue(witness.anchored(keccak256(p.parentHeader)));
        ancestors[0]=p.header;vm.expectRevert();witness.anchorAncestors(p.header,ancestors);
        vm.chainId(1);ancestors[0]=p.parentHeader;vm.expectRevert();witness.anchorAncestors(p.header,ancestors);
    }
    function testBaseUsesCanonicalNativeBlockhashAndAllPrincipalProofChecks()public{
        vm.chainId(8453);witness=new LPPrincipalWitness();vm.roll(101);
        for(uint256 i;i<5;++i){LPPrincipalWitness.Proof memory p=_case(".valid",i);vm.setBlockhash(100,keccak256(p.header));witness.anchor(p.header);assertTrue(witness.verify(p,binding)!=0);}
        LPPrincipalWitness.Proof memory bad=_case(".invalid",0);vm.setBlockhash(100,keccak256(bad.header));witness.anchor(bad.header);vm.expectRevert();witness.verify(bad,binding);
        vm.roll(357);LPPrincipalWitness.Proof memory old=_case(".valid",0);vm.expectRevert();witness.anchor(old.header);
    }
    function testBaseAcceptsCanonicalOpDepositPrefixesWithNonceAndVersion()public{
        vm.chainId(8453);witness=new LPPrincipalWitness();vm.roll(101);
        fixture=vm.readFile("test/fixtures/principal-witness-op.json");
        for(uint256 i;i<2;++i){LPPrincipalWitness.Proof memory p=_case(".valid",i);vm.setBlockhash(100,keccak256(p.header));witness.anchor(p.header);assertTrue(witness.verify(p,binding)!=0);}
    }
    /// @dev Synthetic canonical trie/precompile seam, not a real-world exploit.
    /// Exercises the real witness -> incident -> governance-only consume path.
    function testPrincipalIncidentIsSourceBoundAndCanBeRatifiedOnlyOnce() public {
        vm.etch(binding.vault,bytes("native vault runtime"));vm.etch(binding.manager,bytes("native manager runtime"));
        address engine=address(0x900);address pause=address(0x901);address treasury=address(0x902);
        vm.etch(engine,hex"00");vm.etch(pause,hex"00");vm.etch(treasury,hex"00");
        _read(binding.vault,"rangeManager()",abi.encode(binding.manager));_read(binding.vault,"pauseController()",abi.encode(pause));
        _read(binding.vault,"treasuryAddress()",abi.encode(treasury));_read(binding.vault,"token0()",abi.encode(binding.token0));
        _read(binding.vault,"token1()",abi.encode(binding.token1));_read(binding.vault,"botModule()",abi.encode(address(0)));
        _read(binding.vault,"feeRebate()",abi.encode(address(0)));_read(binding.vault,"commissionRate()",abi.encode(uint256(1000)));
        _read(binding.manager,"positionManager()",abi.encode(binding.npm));_read(binding.manager,"pool()",abi.encode(binding.dex));
        _read(pause,"safe()",abi.encode(address(0x5AFE)));_read(treasury,"company()",abi.encode(address(0xC0)));
        _read(pause,"objectiveSafetyLayout()",abi.encode(uint256(1),uint256(3),uint256(16)));
        ObjectivePoolSafety safety=new ObjectivePoolSafety(address(this),witness);safety.registerPool(binding.vault,engine,address(0),0);
        LPPrincipalWitness.Proof memory p=_case(".valid",0);_anchor(p);
        vm.recordLogs();
        bytes32 id=safety.reportPrincipalDrain(binding.vault,p);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 eventId = keccak256("SafeClosureRequested(address,bytes32)");
        bool requested;
        for(uint256 i; i<logs.length; ++i) {
            if(logs[i].emitter==address(safety) && logs[i].topics[0]==eventId){
                assertEq(logs[i].topics[1], bytes32(uint256(uint160(binding.vault))));
                assertEq(logs[i].topics[2], id);
                requested=true;
            }
        }
        assertTrue(requested);
        vm.recordLogs();safety.reportPrincipalDrain(binding.vault,p);
        assertEq(vm.getRecordedLogs().length, 0);
        safety.assertEvidence(binding.vault,1,id);vm.expectRevert();safety.assertEvidence(binding.manager,1,id);
        vm.prank(address(0xBAD));vm.expectRevert();safety.ratifyPrincipalDrain(binding.vault,id);
        safety.ratifyPrincipalDrain(binding.vault,id);assertTrue(safety.principalRatified(binding.vault));
        vm.expectRevert();safety.assertEvidence(binding.vault,1,id);vm.expectRevert();safety.ratifyPrincipalDrain(binding.vault,id);
        assertEq(safety.incidentCount(),1);assertTrue(safety.isPrincipalDrain(binding.vault,id));
    }
    function _read(address target,string memory signature,bytes memory value) private {
        vm.mockCall(target,abi.encodeWithSignature(signature),value);
    }
    function testWrongPoolTokenAndCodeHashRejected() public {
        LPPrincipalWitness.Proof memory p=_case(".valid",0);_anchor(p);binding.vaultCode=bytes32(uint256(7));
        vm.expectRevert();witness.verify(p,binding);binding.vaultCode=vm.parseJsonBytes32(fixture,".binding.vaultCode");
        binding.token0=address(0xBAD);vm.expectRevert();witness.verify(p,binding);
    }
}

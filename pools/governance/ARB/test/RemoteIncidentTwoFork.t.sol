// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {GovernanceTreasuryInstallationGuard} from "../src/GovernanceTreasuryInstallationGuard.sol";
import {GovernanceChainGateway as Gateway} from "../src/GovernanceChainGateway.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {Test} from "forge-std/Test.sol";
import {GovernanceRemoteIncidentEmitter} from "../src/GovernanceRemoteIncidentEmitter.sol";
import {GovernanceChainReceiver, GovernanceCCIPMessage} from "../src/GovernanceChainReceiver.sol";
import {RemoteSafetyFixture} from "./RemoteIncidentEmitter.t.sol";
import {ObjectivePoolSafety} from "../src/ObjectivePoolSafety.sol";
import {LPPrincipalWitness} from "../src/LPPrincipalWitness.sol";
import {SafetyReadFixture} from "./ObjectivePoolSafety.t.sol";

/// @notice Two real-chain state forks. The CCIP send executes against Base's
/// actual router. Delivery is deliberately injected at the Arbitrum router
/// boundary: it does not assert that an off-chain CCIP network delivered it.
contract RemoteIncidentTwoForkTest is Test {
    PoolCatalogue public catalogue;
    function founder() external view returns(address) { return address(this); }

    function _authenticatedDelivery(GovernanceChainReceiver recipient,address endpoint,uint8 kind,bytes32 subject,bytes32 value) private returns(bytes memory) {
        bytes32 id=keccak256(abi.encode(address(recipient),kind,subject,value));
        GovernanceCCIPMessage.Inbound memory message=GovernanceCCIPMessage.Inbound(id,recipient.BASE_SELECTOR(),abi.encode(endpoint),
            abi.encode(kind,subject,value,uint64(0),uint8(0),uint256(8453)),new GovernanceCCIPMessage.TokenAmount[](0));
        vm.prank(recipient.router());
        recipient.ccipReceive(message);
        return abi.encode(id);
    }

    function testIndependentRecoveryReaderAtArbitrumRouterBoundary() public {
        string memory arbRpc=vm.envOr("ARBITRUM_FORK_RPC_URL",string(""));
        if(bytes(arbRpc).length==0){vm.skip(true);return;}
        vm.createSelectFork(arbRpc);
        assertEq(block.chainid,42161);
        emit log_named_uint("Recovery Arbitrum fork block",block.number);
        catalogue=new PoolCatalogue(address(this),address(this),new GovernanceTreasuryInstallationGuard());
        catalogue.configureGovernance(address(this));
        LiquidHubVaultRegistry registry=new LiquidHubVaultRegistry(address(this));
        registry.configureProtocol(address(this),address(catalogue),address(this));
        Gateway gateway=new Gateway(address(this),address(catalogue),address(registry));
        catalogue.configureChainGateway(address(gateway));
        registry.configureChainGateway(address(gateway));
        registry.sealProtocolBootstrap();
        catalogue.sealInstallation();
        address router=0x141fa059441E0ca23ce184B6A78bafD2A517DdE8;
        address endpoint=address(0xC0DE);
        GovernanceChainReceiver old=new GovernanceChainReceiver(address(gateway),router,8453,15971525489660198786,endpoint,address(0xE));
        GovernanceChainReceiver anchor=new GovernanceChainReceiver(address(gateway),router,8453,15971525489660198786,endpoint,address(0xE));
        catalogue.admissionRegistry().registerRecoveryAuthority(8453,address(anchor),address(anchor).codehash);
        gateway.configureCompanyReceiver(8453,address(old));
        address vault=address(0xCAFE);
        bytes32 model=keccak256("manual model");
        bytes32 installation=keccak256("manual installation");
        bytes memory proof=_authenticatedDelivery(old,endpoint,3,keccak256(abi.encode(uint256(8453),vault,model,installation)),installation);
        bytes32 pool=gateway.registerCompanyRemotePool(8453,vault,model,installation,proof);
        GovernanceChainReceiver next=new GovernanceChainReceiver(address(gateway),router,8453,15971525489660198786,endpoint,address(0xE));
        catalogue.publishChainReceiver(8453,address(next),address(next).codehash);
        bytes32 state=gateway.recoveryStateHash(pool);
        proof=_authenticatedDelivery(next,endpoint,4,pool,state);
        vm.expectRevert(); gateway.recoverPoolReceiver(pool,proof);
        proof=_authenticatedDelivery(anchor,endpoint,4,pool,state);
        gateway.recoverPoolReceiver(pool,proof);
        assertEq(gateway.recoveredPoolReceiver(pool),address(next));
        assertEq(gateway.recoveryEpoch(pool),1);
    }

    function testBaseRouterSendAndArbitrumReceiverForkBoundary() public {
        string memory baseRpc = vm.envOr("BASE_FORK_RPC_URL", string(""));
        string memory arbRpc = vm.envOr("ARBITRUM_FORK_RPC_URL", string(""));
        vm.skip(bytes(baseRpc).length == 0 || bytes(arbRpc).length == 0);

        uint256 baseFork = vm.createFork(baseRpc);
        uint256 arbFork = vm.createFork(arbRpc);
        vm.selectFork(baseFork);
        assertEq(block.chainid, 8453);
        emit log_named_uint("Base fork block", block.number);
        RemoteSafetyFixture safe = new RemoteSafetyFixture();
        SafetyReadFixture vault = new SafetyReadFixture();
        SafetyReadFixture manager = new SafetyReadFixture();
        SafetyReadFixture engine = new SafetyReadFixture();
        SafetyReadFixture pause = new SafetyReadFixture();
        SafetyReadFixture treasury = new SafetyReadFixture();
        vault.set("rangeManager()", abi.encode(address(manager)));
        vault.set("pauseController()", abi.encode(address(pause)));
        vault.set("treasuryAddress()", abi.encode(address(treasury)));
        pause.set("objectiveSafetyLayout()", abi.encode(uint256(1),uint256(3),uint256(16)));
        pause.set("safe()", abi.encode(address(safe)));
        treasury.set("company()", abi.encode(address(this)));
        ObjectivePoolSafety safety = new ObjectivePoolSafety(address(this), new LPPrincipalWitness());
        safety.registerPool(address(vault), address(engine), address(0), 0);
        vm.etch(address(manager), hex"00");
        bytes32 evidence = safety.observe(address(vault), ObjectivePoolSafety.Kind.CodeChanged, address(0), address(0));
        assertTrue(evidence != bytes32(0));
        GovernanceRemoteIncidentEmitter emitter = new GovernanceRemoteIncidentEmitter(address(safe), address(safety));

        vm.selectFork(arbFork);
        assertEq(block.chainid, 42161);
        emit log_named_uint("Arbitrum fork block", block.number);
        address arbRouter = 0x141fa059441E0ca23ce184B6A78bafD2A517DdE8;
        GovernanceChainReceiver receiver = new GovernanceChainReceiver(
            address(new RemoteSafetyFixture()), arbRouter, 8453, 15971525489660198786,
            address(0xC0DE), address(emitter)
        );

        vm.selectFork(baseFork);
        vm.prank(address(safe));
        emitter.bindReceiver(address(receiver));
        bytes32 instance = bytes32("fork-instance");
        bytes32 poolId = emitter.canonicalPoolId(address(vault), instance);
        uint64 sourceTimestamp = uint64(block.timestamp);
        uint256 fee = emitter.quoteIncident(address(vault), instance, 1, evidence, false);
        assertGt(fee, 0);
        vm.deal(address(this), fee);
        bytes32 messageId = emitter.relayIncident{value: fee}(address(vault), instance, 1, evidence, false);
        assertTrue(messageId != bytes32(0));

        vm.selectFork(arbFork);
        if (block.timestamp < sourceTimestamp) vm.warp(sourceTimestamp);
        GovernanceCCIPMessage.Inbound memory inbound;
        inbound.messageId = messageId;
        inbound.sourceChainSelector = 15971525489660198786;
        inbound.sender = abi.encode(address(emitter));
        inbound.data = abi.encode(uint8(2), poolId, evidence, sourceTimestamp, uint8(1), uint256(8453));
        inbound.destTokenAmounts = new GovernanceCCIPMessage.TokenAmount[](0);
        vm.expectRevert(); receiver.ccipReceive(inbound);
        vm.prank(arbRouter); receiver.ccipReceive(inbound);
        assertTrue(receiver.verifyObjectiveIncident(poolId, 1, evidence));
        vm.prank(arbRouter); vm.expectRevert(); receiver.ccipReceive(inbound);
        vm.warp(uint256(sourceTimestamp) + 6 hours + 1);
        assertFalse(receiver.verifyObjectiveIncident(poolId, 1, evidence));
    }
}

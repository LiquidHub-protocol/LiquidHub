// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {GovernanceExposureJournal, IMultichainExposureHub} from "../src/GovernanceExposureJournal.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";
import {GovernanceCheckpointJournal} from "../src/multichain/GovernanceCheckpointJournal.sol";
import {MultichainExposureHub} from "../src/multichain/MultichainExposureHub.sol";
import {GovernanceChainActivationGate, IActivationMembership} from "../src/multichain/GovernanceChainActivationGate.sol";
import {GovernanceMultichainFactory} from "../src/multichain/GovernanceMultichainFactory.sol";
import {CanonicalFinalityStore} from "../src/multichain/CanonicalFinalityStore.sol";
import {ICanonicalExposureHistory} from "../src/multichain/GovernanceCrossChainTypes.sol";

/// @notice Initial governance ports, before sealing the exposure journal and
/// admission constitution. Addresses/consensus policy are explicit deployment
/// inputs; no candidate or deployment script is an authority for state roots.
contract DeployMultichainGovernancePorts is Script {
    event MultichainPorts(
        address hub,
        address activationGate,
        address exporter,
        address finalityStore,
        address receiverFactory,
        address stateVerifier,
        address timeHistory,
        address ethereumStateOracle
    );

    function run()
        external
        returns (MultichainExposureHub hub, GovernanceMultichainFactory factory, GovernanceCheckpointJournal exporter)
    {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        address bootstrap = vm.envAddress("BOOTSTRAP_INSTALLER");
        address admissions = vm.envAddress("GOVERNANCE_ADMISSION_REGISTRY");
        GovernanceExposureJournal exposure = GovernanceExposureJournal(vm.envAddress("GOVERNANCE_EXPOSURE_JOURNAL_ADDRESS"));
        GovernanceMembership membership = GovernanceMembership(vm.envAddress("GOVERNANCE_MEMBERSHIP_ADDRESS"));
        bytes32 network = vm.envBytes32("GOVERNANCE_NETWORK_ID");
        address oracle = vm.envAddress("GOVERNANCE_ETHEREUM_STATE_ORACLE");
        address router = vm.envAddress("GOVERNANCE_FINALITY_CCIP_ROUTER");
        require(
            bootstrap == exposure.bootstrap() && !exposure.installationSealed()
                && address(exposure.multichainHub()) == address(0),
            "initial journal ports only"
        );
        require(
            address(membership.exposure()) == address(exposure) && admissions.code.length != 0 && network != 0,
            "governance binding"
        );
        vm.startBroadcast();
        CanonicalFinalityStore finality = new CanonicalFinalityStore(bootstrap, oracle, router);
        hub = new MultichainExposureHub(bootstrap, ICanonicalExposureHistory(address(exposure)));
        finality.configureExposureHub(address(hub));
        finality.configureAdmissions(admissions);
        hub.configure(admissions);
        GovernanceChainActivationGate gate = new GovernanceChainActivationGate(hub, IActivationMembership(address(membership)));
        hub.configureActivationGate(address(gate));
        hub.sealInstallation();
        factory = new GovernanceMultichainFactory(admissions, finality);
        exporter = new GovernanceCheckpointJournal(address(exposure), address(membership), network);
        exposure.configureMultichainHub(IMultichainExposureHub(address(hub)));
        vm.stopBroadcast();
        emit MultichainPorts(
            address(hub),
            address(gate),
            address(exporter),
            address(finality),
            address(factory),
            address(factory.verifier()),
            address(membership.timeHistory()),
            oracle
        );
    }
}

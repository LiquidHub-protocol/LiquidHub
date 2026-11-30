// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceTreasuryInstallationGuard}from "../src/GovernanceTreasuryInstallationGuard.sol";
import {Script} from "forge-std/Script.sol";
import {GovernanceExposureJournal} from "../src/GovernanceExposureJournal.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {ObjectivePoolSafety} from "../src/ObjectivePoolSafety.sol";
import {LPPrincipalWitness} from "../src/LPPrincipalWitness.sol";
import {IObjectivePoolSafety} from "../src/interfaces/IObjectivePoolSafety.sol";
import {IGovernanceExposureJournal, IPoolCatalogue} from "../src/interfaces/IGovernanceIntegration.sol";

contract DeployTechnicalGovernance is Script {
    event GovernanceDeployment(address governance, address membership, address exposure, address catalogue);
    event CapitalSnapshotsDeployment(address capitalSnapshots);
    event ObjectiveSafetyDeployment(address safety,address principalWitness);
    event TreasuryInstallationGuardDeployment(address treasuryInstallationGuard);

    function run() external returns (TechnicalGovernance governance) {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        address founder = vm.envAddress("FOUNDER_SAFE_ADDRESS");
        require(founder != address(0) && founder == vm.envAddress("SAFE_ADDRESS"), "Governance Safe must match pool SAFE_ADDRESS");
        address founderVotingWallet = vm.envAddress("FOUNDER_GOVERNANCE_WALLET");
        require(founderVotingWallet != address(0) && founderVotingWallet != founder, "Separate founder voting wallet required");
        address bootstrap = vm.envAddress("BOOTSTRAP_INSTALLER");
        address[] memory nominees = vm.envAddress("GOVERNANCE_INITIAL_NOMINEES", ",");
        // Include the actual dynamic nominee list before starting the deployment.
        require(type(TechnicalGovernance).creationCode.length
            + abi.encode(founder, bootstrap, address(0), address(0), address(0), nominees).length <= 49_152,
            "Governor initcode exceeds EVM limit");
        // No owner/threshold checks that block initial contract construction.
        // The nominee list does not waive any financial qualification.
        vm.startBroadcast();
        GovernanceExposureJournal exposure = new GovernanceExposureJournal(bootstrap);
        GovernanceTreasuryInstallationGuard treasuryGuard=new GovernanceTreasuryInstallationGuard();
        PoolCatalogue catalogue = new PoolCatalogue(founder, bootstrap,treasuryGuard);
        emit TreasuryInstallationGuardDeployment(address(treasuryGuard));
        GovernanceMembership members =
            new GovernanceMembership(founderVotingWallet, founder, bootstrap, IGovernanceExposureJournal(address(exposure)));
        governance = new TechnicalGovernance(
            founder,
            bootstrap,
            IGovernanceExposureJournal(address(exposure)),
            IPoolCatalogue(address(catalogue)),
            members,
            nominees
        );
        emit CapitalSnapshotsDeployment(address(governance.electorateSnapshots().capitalSnapshots()));
        members.configureGovernance(address(governance));
        catalogue.configureGovernance(address(governance));
        exposure.configureCatalogue(IPoolCatalogue(address(catalogue)));
        LPPrincipalWitness witness=new LPPrincipalWitness();
        ObjectivePoolSafety safety=new ObjectivePoolSafety(address(governance),witness);
        governance.configureSafetyVerifier(IObjectivePoolSafety(address(safety)));
        emit ObjectiveSafetyDeployment(address(safety),address(witness));
        vm.stopBroadcast();
        emit GovernanceDeployment(
            address(governance), address(governance.membership()), address(exposure), address(catalogue)
        );
    }
}

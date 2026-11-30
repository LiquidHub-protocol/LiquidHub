// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {GovernanceExposureJournal} from "../src/GovernanceExposureJournal.sol";

contract SealGovernanceInstallation is Script {
    function run() external {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        TechnicalGovernance g = TechnicalGovernance(vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS"));
        GovernanceExposureJournal e = GovernanceExposureJournal(address(g.exposure()));
        PoolCatalogue c = PoolCatalogue(address(g.catalogue()));
        require(address(e.multichainHub()).code.length!=0,"Install the permanent multichain journal port first");
        require(c.admissionRegistry().installationSealed(),"Seal the fully configured admission constitution first");
        require(address(c.admissionRegistry().extensions()).code.length!=0&&address(c.admissionRegistry().networkAdmissions()).code.length!=0,"Permanent extension ports missing");
        vm.startBroadcast();
        if (!e.installationSealed()) e.sealInstallation();
        if (!c.installationSealed()) c.sealInstallation();
        // Each nominee must qualify and personally claim a seat. Refresh a stale
        // electorate with prepareBootstrapElectorate before retrying this final step.
        g.sealInstallation();
        vm.stopBroadcast();
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {PoolCatalogue} from "liquidhub-governance/PoolCatalogue.sol";
import {GovernanceAdmissionRegistry} from "liquidhub-governance/GovernanceAdmissionRegistry.sol";
import {CanonicalSuiteDeployer} from "../src/CanonicalSuiteDeployer.sol";
import {UniswapV3SuiteValidator} from "../src/UniswapV3SuiteValidator.sol";
import {FactoryTypes as F} from "../src/FactoryTypes.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";

/// @notice One-time local constitution preparation. Does not register a Safe,
/// admit a remote chain, seal the registry or sign on behalf of the founder.
contract ConfigurePublicAdmissions is Script {
    function run() external {
        require(block.chainid==vm.envUint("CHAINID"),"CHAINID mismatch");
        GovernanceAdmissionRegistry admissions=PoolCatalogue(vm.envAddress("POOL_CATALOGUE_ADDRESS")).admissionRegistry();
        address deployer=vm.envAddress("CANONICAL_SUITE_DEPLOYER_ADDRESS");
        require(address(CanonicalSuiteDeployer(deployer).registry())==address(admissions),"Canonical deployer mismatch");
        string[] memory files=vm.envString("GOVERNANCE_PROTECTED_TEMPLATE_FILES",",");
        string memory genesis=vm.readFile(vm.envString("GOVERNANCE_EXTENSION_GENESIS_FILE"));
        bytes32[] memory portable=vm.parseJsonBytes32Array(genesis,".protectedTemplates");
        require(files.length>0&&portable.length==3&&files.length+portable.length<=16,"Template count");
        bytes32[] memory received=new bytes32[](files.length+portable.length);
        uint256 count;
        for(uint256 i;i<files.length+portable.length;i++){
            bytes32 root=i<files.length?vm.parseJsonBytes32(vm.readFile(files[i]),".templateRoot"):portable[i-files.length];
            require(root!=0,"Empty template root");bool exists;
            for(uint256 j;j<count;j++)if(received[j]==root)exists=true;
            if(!exists)received[count++]=root;
        }
        bytes32[] memory roots=new bytes32[](count);
        for(uint256 i;i<count;i++)roots[i]=received[i];
        // No candidate-chosen finality source is enabled by this local step.
        // A concrete remote verifier must be independently received before it
        // can be part of a first-deployment constitution.
        bytes32[] memory verifiers=new bytes32[](0);
        // This received local family cannot grant custody to an arbitrary
        // candidate position manager. New DEX kernels need separate reception.
        UniswapV3SuiteValidator v=UniswapV3SuiteValidator(vm.envAddress("POOL_VALIDATOR_ADDRESS"));
        F.ChainBindings memory b=v.chainBindings();
        bytes32[] memory venues=new bytes32[](3);
        for(uint8 i;i<3;++i)venues[i]=keccak256(abi.encode(block.chainid,G.Profile(i),b.uniswapFactory,b.positionManager,b.swapRouter,
            i==1?v.approvedAaveProvider():address(0),i==1?v.approvedAavePool():address(0),v.approvedVenuesHash()));
        bytes32 stableRoot=vm.envBytes32("FACTORY_STABLE_PAIRS_ROOT");
        require(stableRoot!=bytes32(0)&&stableRoot==v.stablePairsRoot(),"Received STABLE pair root mismatch");
        vm.startBroadcast();admissions.configure(roots,verifiers,deployer,venues,v.usdFeedsRoot(),stableRoot);vm.stopBroadcast();
    }
}

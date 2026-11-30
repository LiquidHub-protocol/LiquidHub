// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import {Script} from "forge-std/Script.sol";
import {FactoryTypes as F} from "../src/FactoryTypes.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {UniswapV3SuiteValidator} from "../src/UniswapV3SuiteValidator.sol";

contract DeployV3Validator is Script {
    event V3PolicyDeployed(address validator, address marketRisk, bytes32 domain);

    function run() external returns (UniswapV3SuiteValidator validator, UniswapV3MarketRisk risk) {
        require(block.chainid == vm.envUint("CHAINID"), "CHAINID mismatch");
        address founderSafe = vm.envAddress("FOUNDER_SAFE_ADDRESS");
        address localSafe = vm.envAddress("SAFE_ADDRESS");
        if (block.chainid == 42161) {
            require(localSafe != address(0) && localSafe == founderSafe, "Arbitrum factory Safe mismatch");
        }
        F.ChainBindings memory b = F.ChainBindings(
            founderSafe,
            vm.envAddress("TECHNICAL_GOVERNANCE_ADDRESS"),
            vm.envAddress("VAULT_REGISTRY_ADDRESS"),
            vm.envAddress("DEPOSITOR_VOTING_ADDRESS"),
            vm.envAddress("GOVERNANCE_EXPOSURE_JOURNAL_ADDRESS"),
            vm.envAddress("TREASURY_ADDRESS"),
            vm.envAddress("UNISWAP_FACTORY_ADDRESS"),
            vm.envAddress("POSITION_MANAGER_ADDRESS"),
            vm.envAddress("SWAP_ROUTER_ADDRESS"),
            vm.envAddress("USDC_ADDRESS"),
            vm.envAddress("NATIVE_ORACLE_ADDRESS"),
            localSafe
        );
        vm.startBroadcast();
        address existing = vm.envOr("POOL_MARKET_RISK_ADDRESS", address(0));
        risk = existing == address(0) ? new UniswapV3MarketRisk(b.registry) : UniswapV3MarketRisk(existing);
        require(risk.registry() == b.registry, "Risk registry mismatch");
        require(address(risk.startupValidation()).code.length != 0, "Missing native startup validator");
        string memory approvedRoutes = vm.envOr("FACTORY_APPROVED_VENUE_LEAVES", string(""));
        bytes32[] memory venueLeaves = bytes(approvedRoutes).length == 0
            ? new bytes32[](0) : vm.envBytes32("FACTORY_APPROVED_VENUE_LEAVES", ",");
        bytes32 stableRoot = vm.envBytes32("FACTORY_STABLE_PAIRS_ROOT");
        require(stableRoot != bytes32(0), "Received STABLE pair root required");
        validator = new UniswapV3SuiteValidator(
            b,
            vm.envBytes32("FACTORY_USD_FEEDS_ROOT"),
            stableRoot,
            vm.envAddress("SEQUENCER_UPTIME_FEED_ADDRESS"),
            risk,
            vm.envOr("FACTORY_AAVE_PROVIDER_ADDRESS", address(0)),
            vm.envOr("FACTORY_AAVE_POOL_ADDRESS", address(0)),
            venueLeaves
        );
        vm.stopBroadcast();
        emit V3PolicyDeployed(address(validator), address(risk), validator.configurationDomain());
    }
}

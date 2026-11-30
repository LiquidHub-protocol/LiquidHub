// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {ApprovedPoolFactory} from "../src/ApprovedPoolFactory.sol";
import {FactoryTypes as F,IPoolSuiteValidator} from "../src/FactoryTypes.sol";
import {UniswapV3SuiteValidator} from "../src/UniswapV3SuiteValidator.sol";
import {UniswapV3MarketRisk} from "../src/UniswapV3MarketRisk.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {IPoolCatalogue} from "liquidhub-governance/interfaces/IGovernanceIntegration.sol";
import {RangeStrategyEngine} from "standard/RangeStrategyEngine.sol";

/// @dev An independently compiled future family, not a changed DEX label.
/// Factory, validator runtime/domain and engine constructor all change. The
/// implementation retains the protocol's existing suite/strategy interfaces.
contract FuturePoolFactory is ApprovedPoolFactory {
    constructor(address governance_,address founder_,IPoolCatalogue catalogue_)
        ApprovedPoolFactory(governance_,founder_,catalogue_){}
    function requiredInitialEdge() external pure returns(uint16){return 300;}
}

contract FutureStrategyEngine is RangeStrategyEngine {
    constructor(address manager,address hedge,address treasury,StrategyProfile profile,InitialConfig memory config)
        RangeStrategyEngine(manager,hedge,treasury,profile,config){
        require(config.minEdgeBps>=300,"Future family initial edge policy");
    }
    function initialEdgeFloor()external pure returns(uint16){return 300;}
}

/// @dev A separately compiled validator preserving all native custody checks.
/// Its exact runtime is approved as a new family, never accepted by a label.
contract FutureSuiteValidator is UniswapV3SuiteValidator {
    constructor(F.ChainBindings memory b,bytes32 feeds,bytes32 stable,address sequencer,
        UniswapV3MarketRisk risk,address provider,address pool,bytes32[] memory venues)
        UniswapV3SuiteValidator(b,feeds,stable,sequencer,risk,provider,pool,venues){}
    function requiredInitialEdge() external pure returns(uint16){return 300;}
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {AutonomousRevenueLib} from "standard/AutonomousRevenueLib.sol";
import {ProtocolAccountingLib} from "standard/ProtocolAccountingLib.sol";
import {RangeOperations} from "standard/RangeOperations.sol";
import {Treasury} from "standard/Treasury.sol";
import {SequencerCheckedAggregator} from "standard/SequencerCheckedAggregator.sol";
import {ISwapRouter} from "v3-periphery/contracts/interfaces/ISwapRouter.sol";
import {FactoryTypes as F} from "../src/FactoryTypes.sol";
import {UniswapV3MarketRisk, IRiskConversionFeed, IRiskConversionFactory} from "../src/UniswapV3MarketRisk.sol";

contract ForkAccountingFixture {
    address public immutable token0;
    address public immutable token1;
    address public immutable pool;
    address public constant positionManager = address(0); // Empty LP; real transferable tokens are held by this manager.
    constructor(address a,address b,address p) { token0=a; token1=b; pool=p; }
    function rangeManager() external view returns(address){return address(this);}
    function getOwnerPositions() external pure returns(uint256[] memory){return new uint256[](0);}
    function pendingDepositTotals() external pure returns(uint256,uint256){return(0,0);}
    function config() external pure returns(RangeOperations.RangeConfig memory c){c.token0Decimals=18;c.token1Decimals=6;}
    function marketPortfolioValueAtPrices(uint128 p0,uint128 p1) external view returns(uint256){
        return ProtocolAccountingLib.marketValueAtPrices(address(this),p0,p1);
    }
}

interface IForkWeth { function deposit() external payable; }

contract FreshConversionPolicyFixture {
    function assetSealed(address) external pure returns(bool) { return false; }
}

/// @notice Use the pinned market observations on each network, including fee-tier routing and real USD feeds.
contract TreasuryRouteQualificationForkTest is Test {
    address[] private accountingVaults;
    function marketAccountingVaultCount(address) external view returns(uint256){return accountingVaults.length;}
    function marketAccountingVaultAt(address,uint256 i) external view returns(address){return accountingVaults[i];}

    function testArbitrumSourceReceiptsAndFullTreasuryTranche() public {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC",string(""));
        if (bytes(rpc).length == 0) { vm.skip(true); return; }
        vm.createSelectFork(rpc,501800198);
        _check(0x82aF49447D8a07e3bd95BD0d56f35241523fBab1,0xaf88d065e77c8cC2239327C5EDb3A432268e5831,
            0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612,0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3,
            0x1F98431c8aD98523631AE4a59f267346ea31F984);
    }

    function testBaseSourceReceiptsAndFullTreasuryTranche() public {
        string memory rpc = vm.envOr("BASE_FORK_RPC_URL",string(""));
        if (bytes(rpc).length == 0) { vm.skip(true); return; }
        vm.createSelectFork(rpc,54887180);
        vm.setEvmVersion("prague");
        _check(0x4200000000000000000000000000000000000006,0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913,
            0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70,0x7e860098F58bBFC8648a4311b374B1D669a2bc6B,
            0xc35DADB65012eC5796536bD9864eD8773aBc74C4);
    }

    function _check(address token,address stable,address feed0,address feed1,address dex) private {
        F.PoolConfig memory c;
        c.token0 = token; c.token1 = stable; c.feed0 = feed0; c.feed1 = feed1;
        c.maxAge0 = 2 days; c.maxAge1 = 2 days; c.decimals0 = 18; c.decimals1 = 6;
        c.token0Route = abi.encodePacked(token,uint24(500),stable);
        c.conversionMaxInput[0] = block.chainid == 42161 ? 1 ether : 0.02 ether; c.conversionMinUsdc[0] = 1e6;
        c.conversionCooldown[0] = 1 hours; c.conversionSlippageBps[0] = 100;
        UniswapV3MarketRisk risk = new UniswapV3MarketRisk(address(this));
        address treasury = address(new FreshConversionPolicyFixture());
        risk.validateConversionRoutes(abi.encode(c),dex,treasury,stable);
        if (block.chainid == 8453) {
            c.conversionMaxInput[0] = 1 ether;
            vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
            risk.validateConversionRoutes(abi.encode(c),dex,treasury,stable);
            c.conversionMaxInput[0] = 0.02 ether;
        }
        address router = block.chainid == 42161 ? 0xE592427A0AEce92De3Edee1F18E0157C05861564
            : 0xFB7eF66a7e61224DD6FcD0D7d9C3be5C8B049b9f;
        _checkInheritedQuote(c,risk,router);
        vm.deal(address(this),2 ether);
        IForkWeth(token).deposit{value:2 ether}();
        ERC20(token).approve(router,2 ether);
        _convert(c,router,0.002 ether);
        _convert(c,router,c.conversionMaxInput[0]);
        _checkSharedMarks(c,risk,IRiskConversionFactory(dex).getPool(token,stable,500));
        c.conversionMinUsdc[0] = 1000e6;
        vm.expectRevert(UniswapV3MarketRisk.InvalidConfiguration.selector);
        risk.validateConversionRoutes(abi.encode(c),dex,treasury,stable);
    }

    function _checkInheritedQuote(F.PoolConfig memory c,UniswapV3MarketRisk risk,address backup) private {
        bool arb = block.chainid == 42161;
        address primary = arb ? 0x8A21F6768C1f8075791D08546Dadf6daA0bE820c : 0x1b81D678ffb9C0263b24A97847620C99d213eB14;
        address sequencer = arb ? 0xFdB631F5EE196F0ed6FAa767959853A9F217697D : 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
        Treasury t = new Treasury(c.token1,primary,10e6,false,0);
        t.setSwapFeed(c.token0,address(new SequencerCheckedAggregator(c.feed0,sequencer,1 hours)),100,2 days);
        t.setSwapFeed(c.token1,address(new SequencerCheckedAggregator(c.feed1,sequencer,1 hours)),100,2 days);
        t.setSwapPoolFee(c.token0,arb ? 500 : 100);
        t.setPublicConversion(c.token0,c.conversionMaxInput[0],1e6,1 hours);
        t.setConversionBountyCooldown(6 hours,100);
        t.installGovernancePolicy(address(this),address(this),address(this));
        t.sealAsset(c.token0);
        t.sealAsset(c.token1);
        t.sealConfiguration();
        t.approveConversionFallback(c.token0,address(0),backup,500);
        vm.mockCallRevert(primary,abi.encodeWithSignature("factory()"),"primary route unavailable");
        F.PoolConfig memory inherited = abi.decode(abi.encode(c),(F.PoolConfig));
        inherited.token0Route = "";
        inherited.conversionSlippageBps[0] = 0;
        risk.validateConversionRoutes(abi.encode(inherited),address(0),address(t),c.token1);
        vm.clearMockedCalls();
        assertEq(t.swapFeedSlippageBps(c.token0),100);
        assertEq(t.swapPoolFees(c.token0),arb ? 500 : 100);
        (,,,address approved,uint24 fee) = t.conversionFallback().backups(c.token0);
        assertEq(approved,backup);
        assertEq(fee,500);
    }

    function _checkSharedMarks(F.PoolConfig memory c,UniswapV3MarketRisk risk,address market) private {
        address first = address(new ForkAccountingFixture(c.token0,c.token1,market));
        address second = address(new ForkAccountingFixture(c.token0,c.token1,market));
        accountingVaults.push(first);
        accountingVaults.push(second);
        assertTrue(ERC20(c.token0).transfer(first,0.1 ether));
        assertTrue(ERC20(c.token0).transfer(second,0.2 ether));
        assertTrue(ERC20(c.token1).transfer(second,1e6));
        (,int256 nativeUsd,,,) = IRiskConversionFeed(c.feed0).latestRoundData();
        (,int256 stableUsd,,,) = IRiskConversionFeed(c.feed1).latestRoundData();
        (,,uint256 invested) = risk.capacity(market,c.token0,c.token1,18,6,uint256(nativeUsd),uint256(stableUsd));
        assertEq(invested,uint256(nativeUsd)/10 + uint256(nativeUsd)/5 + uint256(stableUsd));
    }

    function _convert(F.PoolConfig memory c,address router,uint256 input) private {
        (uint256 minimum,uint160 limit) = AutonomousRevenueLib.bounds(c.token0,c.token1,input,
            c.feed0,c.feed1,c.maxAge0,c.maxAge1,c.conversionSlippageBps[0]);
        uint256 beforeInput = ERC20(c.token0).balanceOf(address(this));
        uint256 beforeOutput = ERC20(c.token1).balanceOf(address(this));
        uint256 received = ISwapRouter(router).exactInputSingle(ISwapRouter.ExactInputSingleParams(
            c.token0,c.token1,500,address(this),block.timestamp,input,minimum,limit));
        assertEq(beforeInput-ERC20(c.token0).balanceOf(address(this)),input);
        assertEq(ERC20(c.token1).balanceOf(address(this))-beforeOutput,received);
        assertGe(received,minimum);
    }
}

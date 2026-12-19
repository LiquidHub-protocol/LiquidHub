// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

interface IRiskNativeHedge {
    function weth() external view returns (address);
    function usdc() external view returns (address);
}

interface IHedgeLiquidityJournal {
    function minimumHedgeAvailable(address gate, address hedge, uint256 minimumUsd8, uint256 price0, uint256 price1)
        external view returns (bool);
}

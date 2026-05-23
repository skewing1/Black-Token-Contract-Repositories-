// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IXogPriceOracle
 * @notice XOG/USD oracle interface. 8 decimal precision (Chainlink-compatible).
 * Implementations: admin-pushed for early launch, Uniswap V3 TWAP later.
 */
interface IXogPriceOracle {
    function latestPrice() external view returns (int256 price, uint256 updatedAt);
    function decimals() external view returns (uint8);
}

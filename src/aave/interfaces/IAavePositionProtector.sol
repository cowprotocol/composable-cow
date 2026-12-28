// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

/// @notice Protects one borrower's position by repaying debt with a collateral sale.
interface IAavePositionProtector {
    /// @notice Returns whether the Protector permits the handler to build the order.
    function isProtectionNeeded() external view returns (bool);
}

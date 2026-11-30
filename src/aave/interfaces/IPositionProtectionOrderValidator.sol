// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

interface IPositionProtectionOrderValidator {
    /// @notice Checks whether a setup can sell this amount of collateral before the order expires.
    /// @param setupId The setup registered with ComposableCoW.
    /// @param sellAmount The collateral to sell, in token base units.
    /// @param validTo The order expiry.
    /// @param sender The caller forwarded by ComposableCoW, which distinguishes a preview from settlement.
    /// @return sellToken The collateral token.
    /// @return buyToken The debt token.
    function validateOrder(bytes32 setupId, uint256 sellAmount, uint32 validTo, address sender)
        external
        view
        returns (address sellToken, address buyToken);
}

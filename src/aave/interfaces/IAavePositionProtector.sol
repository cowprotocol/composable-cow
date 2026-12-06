// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

/// @notice Protects one borrower's position by repaying debt with a collateral sale.
interface IAavePositionProtector {
    /// @notice Checks the sell limit against the registered cap and the position against its HF trigger. During settlement, verifies the authorized quote.
    /// @param sellLimit Maximum collateral the order may sell, in token base units.
    /// @param quoteHash Hash of the encoded quote used to build the order.
    /// @return True when the rule permits this order at the current stage of the loan.
    function isOrderEligible(uint256 sellLimit, bytes32 quoteHash) external view returns (bool);
}

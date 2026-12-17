// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

/// @title Milkman expected output calculator
/// @author mfw78
/// @notice Quotes an output amount for a proposed token swap.
interface IExpectedOutCalculator {
    /// @notice Returns the expected output amount for a swap.
    /// @param _amountIn The input amount in base units.
    /// @param _fromToken The token being sold.
    /// @param _toToken The token being bought.
    /// @param _data Calculator-specific quote parameters.
    function getExpectedOut(uint256 _amountIn, IERC20 _fromToken, IERC20 _toToken, bytes calldata _data)
        external
        view
        returns (uint256);
}

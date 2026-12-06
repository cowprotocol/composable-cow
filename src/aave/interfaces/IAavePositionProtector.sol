// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Protects one borrower's position by repaying debt with a collateral sale.
interface IAavePositionProtector {
    /// @notice Checks the sell limit against the registered cap and the position against its HF trigger. During settlement, verifies the authorized quote.
    function isOrderEligible(uint256 sellLimit, bytes32 quoteHash) external view returns (bool);
}

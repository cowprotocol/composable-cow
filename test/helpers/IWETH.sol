// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.0;

import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

interface IWETH is IERC20 {
    /// @notice Wraps the ETH sent by the caller into an equal amount of WETH.
    function deposit() external payable;
}

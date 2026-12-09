// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";

/// @notice Forwards a single loan's callback to the local Settlement.
contract MockFlashLoanRouter {
    address internal immutable SETTLEMENT;

    constructor(address settlement) {
        SETTLEMENT = settlement;
    }

    function borrowerCallBack(bytes calldata data) external {
        // There are no more loans. The rest of the callback is the Settlement call.
        assert(bytes32(data[:32]) == 0);
        Address.functionCall(SETTLEMENT, data[32:]);
    }
}

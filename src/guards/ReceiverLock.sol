// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.0 <0.9.0;

import {BaseSwapGuard} from "./BaseSwapGuard.sol";
import {IConditionalOrder, GPv2Order} from "../interfaces/IConditionalOrder.sol";

/**
 * @title Receiver lock
 * @notice Allows orders only when the owner receives the proceeds.
 * @author mfw78 <mfw78@rndlabs.xyz>
 */
contract ReceiverLock is BaseSwapGuard {
    /**
     * @notice Accepts the zero receiver, which sends proceeds to the order owner.
     * @param order The order being verified
     */
    function verify(
        GPv2Order.Data calldata order,
        bytes32,
        IConditionalOrder.ConditionalOrderParams calldata,
        bytes calldata
    ) external pure override returns (bool) {
        return order.receiver == address(0);
    }
}

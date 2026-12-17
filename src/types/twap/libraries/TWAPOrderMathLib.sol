// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.0 <0.9.0;

import {IConditionalOrder} from "../../../interfaces/IConditionalOrder.sol";

// --- error strings

/// @dev No discrete order is valid before the start of the TWAP conditional order.
string constant BEFORE_TWAP_START = "before twap start";
/// @dev No discrete order is valid after it's last part.
string constant AFTER_TWAP_FINISH = "after twap finish";

/**
 * @title CoWProtocol TWAP Order Math Library
 * @notice Calculates the expiry of the current TWAP part.
 * @dev TWAP Math is separated to facilitate easier unit testing / SMT verification.
 * @author mfw78 <mfw78@rndlabs.xyz>
 */
library TWAPOrderMathLib {
    /**
     * @notice Calculates the `validTo` timestamp for part of a TWAP order.
     * @param startTime The start time of the TWAP order.
     * @param numParts The number of parts to split the order into.
     * @param frequency The frequency of each part (in seconds).
     * @param span The span of each part (in seconds, or 0 for the whole epoch).
     * @return validTo The inclusive expiry timestamp of the current part.
     */
    function calculateValidTo(uint256 startTime, uint256 numParts, uint256 frequency, uint256 span)
        internal
        view
        returns (uint256 validTo)
    {
        // Order validation enforces these inclusive bounds before calling this function.
        // solhint-disable gas-strict-inequalities
        assert(numParts > 1 && numParts <= type(uint32).max);
        assert(frequency > 0 && frequency <= 365 days);
        assert(span <= frequency);
        // solhint-enable gas-strict-inequalities

        unchecked {
            /// @dev Order is not valid before the start (order commences at `t0`).
            if (startTime > block.timestamp) revert IConditionalOrder.OrderNotValid(BEFORE_TWAP_START);

            // numParts fits in 32 bits and frequency is at most 365 days, so their product fits in 57 bits.
            // startTime is at most the current timestamp, leaving room for the whole schedule.
            if (!(block.timestamp < startTime + (numParts * frequency))) {
                revert IConditionalOrder.OrderNotValid(AFTER_TWAP_FINISH);
            }

            // The start check prevents underflow. Flooring by the nonzero frequency selects the current part.
            uint256 part = (block.timestamp - startTime) / frequency;
            // calculate the `validTo` timestamp (inclusive as per `GPv2Order`)
            if (span == 0) {
                // part < numParts, so the end of this part is within the schedule.
                // frequency > 0, making the subtraction safe even for the first part.
                return startTime + ((part + 1) * frequency) - 1;
            }

            // 0 < span <= frequency, so this expiry also fits within the schedule.
            validTo = startTime + (part * frequency) + span - 1;

            // Settlement enforces validTo when the current part's span has already ended.
        }
    }
}

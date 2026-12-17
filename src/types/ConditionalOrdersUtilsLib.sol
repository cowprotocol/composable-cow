// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

/**
 * @title Conditional order utilities
 * @notice Calculates validity buckets and converts oracle prices between decimal scales.
 * @author mfw78 <mfw78@rndlabs.xyz>
 */
library ConditionalOrdersUtilsLib {
    uint256 internal constant MAX_BPS = 10000;

    /**
     * @notice Returns the end of the current validity bucket.
     * @param validity The width of the validity bucket in seconds.
     * @return validTo The timestamp at the start of the next bucket.
     */
    function validToBucket(uint32 validity) internal view returns (uint32 validTo) {
        // forge-lint: disable-next-line(divide-before-multiply) -- flooring to the start of the bucket is the point
        validTo = ((uint32(block.timestamp) / validity) * validity) + validity;
    }

    /**
     * @notice Scales a price returned by a Chainlink-like oracle to the requested number of decimals.
     * @param oraclePrice return by a chainlink-like oracle
     * @param fromDecimals the decimals the oracle returned (e.g. 8 for USDC)
     * @param toDecimals the amount of decimals the price should be scaled to
     */
    function scalePrice(int256 oraclePrice, uint8 fromDecimals, uint8 toDecimals) internal pure returns (int256) {
        if (fromDecimals < toDecimals) {
            return oraclePrice * int256(10 ** uint256(toDecimals - fromDecimals));
        } else if (fromDecimals > toDecimals) {
            return oraclePrice / int256(10 ** uint256(fromDecimals - toDecimals));
        }
        return oraclePrice;
    }
}

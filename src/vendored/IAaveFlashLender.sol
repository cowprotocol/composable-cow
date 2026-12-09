// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.0 <0.9.0;

/// @notice Aave V3 Pool methods used to quote and borrow the debt asset.
interface IAaveFlashLender {
    /// @notice Lends one asset and collects principal plus premium after the receiver's callback.
    function flashLoanSimple(
        address receiver,
        address asset,
        uint256 amount,
        bytes calldata params,
        uint16 referralCode
    ) external;

    /// @notice Returns the pool settings for this asset as a bitmap.
    function getConfiguration(address asset) external view returns (uint256);

    /// @notice Total flash-loan premium in basis points.
    function FLASHLOAN_PREMIUM_TOTAL() external view returns (uint128);
}

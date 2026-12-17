// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

interface CoWSettlement {
    function domainSeparator() external view returns (bytes32);

    /// @notice Executed amount for the UID, or the maximum uint256 value after invalidation.
    function filledAmount(bytes calldata orderUid) external view returns (uint256);

    /// @notice Relayer authorized to transfer sell tokens for Settlement.
    function vaultRelayer() external view returns (address);
}

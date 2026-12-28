// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

interface CoWSettlement {
    function domainSeparator() external view returns (bytes32);

    /// @notice Relayer authorized to transfer sell tokens for Settlement.
    function vaultRelayer() external view returns (address);
}

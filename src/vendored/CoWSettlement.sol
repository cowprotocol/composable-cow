// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

// Keep the vendored interface name available to existing importers.
/// @title CoW settlement domain
/// @author CoW Protocol Developers
/// @notice Exposes the EIP-712 domain used to sign orders.
interface CoWSettlement { // solhint-disable-line interface-starts-with-i
    /// @notice Returns the settlement contract's EIP-712 domain separator.
    function domainSeparator() external view returns (bytes32);
}

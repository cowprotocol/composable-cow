// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
import {GPv2Signing} from "cowprotocol/contracts/mixins/GPv2Signing.sol";

import {ICowSettlement} from "../../lib/flash-loan-router/src/interface/ICowSettlement.sol";
import {Loan} from "../../lib/flash-loan-router/src/library/Loan.sol";
import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";

/// @notice Locates the Protector's EIP-1271 signature in the standard router callback.
library AaveProtectionSettlement {
    /// @dev The router forwards a loan count, settlement calldata, and any remaining loan records.
    /// The signed order preimage in the signature supplies the UID. Settlement authenticates
    /// the actual trade against that same preimage when it calls the Protector's EIP-1271 verifier.
    function orderSignature(bytes calldata callbackData, address protector)
        internal
        pure
        returns (bytes memory signature)
    {
        uint256 remainingLoans = uint256(bytes32(callbackData[:32]));
        uint256 settlementEnd = callbackData.length - remainingLoans * Loan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlement = callbackData[32:settlementEnd];
        require(bytes4(settlement[:4]) == ICowSettlement.settle.selector, IAavePositionProtector.InvalidLoan());

        (,, GPv2Trade.Data[] memory trades) = abi.decode(settlement[4:], (uint256, uint256, GPv2Trade.Data[]));
        for (uint256 i; i < trades.length; ++i) {
            GPv2Trade.Data memory trade = trades[i];
            bytes memory encoded = trade.signature;
            if (encoded.length <= 20 || address(bytes20(encoded)) != protector) continue;
            (,,,, GPv2Signing.Scheme scheme) = GPv2Trade.extractFlags(trade.flags);
            if (scheme != GPv2Signing.Scheme.Eip1271) continue;
            require(signature.length == 0, IAavePositionProtector.InvalidLoan());

            // GPv2 prefixes each EIP-1271 signature with its 20-byte verifier address.
            signature = new bytes(encoded.length - 20);
            assembly ("memory-safe") {
                mcopy(add(signature, 32), add(encoded, 52), mload(signature))
            }
        }
        require(signature.length != 0, IAavePositionProtector.InvalidLoan());
    }
}

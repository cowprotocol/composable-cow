// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
import {GPv2Signing} from "cowprotocol/contracts/mixins/GPv2Signing.sol";

import {ICowSettlement} from "../../lib/flash-loan-router/src/interface/ICowSettlement.sol";
import {Loan} from "../../lib/flash-loan-router/src/library/Loan.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";

/// @notice Finds which borrower's position protection rule a CoW settlement is filling.
library AaveProtectionSettlement {
    uint256 private constant ROUTER_HEADER_SIZE = 32;
    uint256 private constant SIGNER_SIZE = 20;

    /// @notice Reads the protection rule and signed order from the single trade owned by this protector.
    function orderFromCallback(bytes calldata callbackData, IConditionalOrder handler)
        internal
        view
        returns (bytes32 id, GPv2Order.Data memory order, bytes memory signature)
    {
        // Skip the loan count at the start and the remaining loan records at the end.
        uint256 remainingLoans = uint256(bytes32(callbackData[:ROUTER_HEADER_SIZE]));
        uint256 settlementEnd = callbackData.length - remainingLoans * Loan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlement = callbackData[ROUTER_HEADER_SIZE:settlementEnd];
        require(bytes4(settlement[:4]) == ICowSettlement.settle.selector, IAavePositionProtector.InvalidLoan());

        // Decode the trade list. CoW decodes the rest of the call when it settles.
        (,, GPv2Trade.Data[] memory trades) = abi.decode(settlement[4:], (uint256, uint256, GPv2Trade.Data[]));
        for (uint256 i; i < trades.length; ++i) {
            GPv2Trade.Data memory trade = trades[i];
            bytes memory encoded = trade.signature;
            if (trade.receiver != address(this) || encoded.length <= SIGNER_SIZE) continue;
            (,,,, GPv2Signing.Scheme scheme) = GPv2Trade.extractFlags(trade.flags);
            if (scheme != GPv2Signing.Scheme.Eip1271 || address(bytes20(encoded)) != address(this)) continue;

            // A loan must belong to a single trade from this contract.
            require(id == bytes32(0), IAavePositionProtector.InvalidLoan());

            // CoW puts the signer's address before the signature bytes.
            signature = new bytes(encoded.length - SIGNER_SIZE);
            assembly ("memory-safe") {
                mcopy(add(signature, 32), add(add(encoded, 32), SIGNER_SIZE), mload(signature))
            }
            ComposableCoW.PayloadStruct memory auth;
            (order, auth) = abi.decode(signature, (GPv2Order.Data, ComposableCoW.PayloadStruct));
            id = abi.decode(auth.params.staticInput, (bytes32));
            require(auth.params.handler == handler && id != bytes32(0), IAavePositionProtector.InvalidLoan());
        }
        require(id != bytes32(0), IAavePositionProtector.InvalidLoan());
    }
}

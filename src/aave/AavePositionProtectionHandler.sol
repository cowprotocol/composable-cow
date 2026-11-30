// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

import {BaseConditionalOrder} from "../BaseConditionalOrder.sol";
import {IConditionalOrder, IConditionalOrderGenerator} from "../interfaces/IConditionalOrder.sol";
import {IPositionProtectionOrderValidator} from "./interfaces/IPositionProtectionOrderValidator.sol";

/// @notice Turns a repayment quote into a CoW sell order for a position protection rule.
contract AavePositionProtectionHandler is BaseConditionalOrder {
    /// @notice The amounts, order metadata, and expiry supplied with a repayment quote.
    struct Quote {
        uint256 sellAmount;
        uint256 buyAmount;
        string appDataSuffix; // Exact JSON bytes after the setup ID in appData.
        uint32 validTo;
    }

    /// @inheritdoc IConditionalOrderGenerator
    function getTradeableOrder(
        address owner,
        address sender,
        bytes32,
        bytes calldata staticInput,
        bytes calldata offchainInput
    ) public view override returns (GPv2Order.Data memory) {
        // Keep watching the position until a quote is available.
        if (offchainInput.length == 0) revert IConditionalOrder.PollTryNextBlock("repayment quote required");
        Quote memory quote = abi.decode(offchainInput, (Quote));
        require(quote.buyAmount != 0, IConditionalOrder.OrderNotValid("invalid repayment quote"));

        // ComposableCoW checks that the protector registered this setup.
        bytes32 setupId = abi.decode(staticInput, (bytes32));
        (address sellToken, address buyToken) =
            IPositionProtectionOrderValidator(owner).validateOrder(setupId, quote.sellAmount, quote.validTo, sender);

        // Re-enabling protection changes the order hash even when the quote matches.
        bytes32 appData = keccak256(
            abi.encodePacked(
                '{"metadata":{"utm":{"utmContent":"aave-rule-',
                Strings.toHexString(uint256(setupId), 32),
                '"',
                quote.appDataSuffix
            )
        );

        return GPv2Order.Data({
            sellToken: IERC20(sellToken),
            buyToken: IERC20(buyToken),
            receiver: owner,
            sellAmount: quote.sellAmount,
            buyAmount: quote.buyAmount,
            validTo: quote.validTo,
            appData: appData,
            // The signed sell amount already includes the quoted fee and matches the flash loan.
            feeAmount: 0,
            kind: GPv2Order.KIND_SELL,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
    }
}

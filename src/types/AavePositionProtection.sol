// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

import {BaseConditionalOrder} from "../BaseConditionalOrder.sol";
import {IConditionalOrder, IConditionalOrderGenerator} from "../interfaces/IConditionalOrder.sol";

interface IAaveProtectionTrigger {
    /// @notice Whether the position can be protected or this exact order is already settling.
    function isOrderEligible(bytes calldata staticInput, GPv2Order.Data calldata order) external view returns (bool);
}

/// @notice Turns a repayment quote into a CoW sell order for a position protection rule.
contract AavePositionProtection is BaseConditionalOrder {
    /// @notice The token pair, amounts, order metadata, and expiry supplied with a repayment quote.
    struct Quote {
        IERC20 sellToken;
        IERC20 buyToken;
        uint256 sellAmount;
        uint256 buyAmount;
        bytes32 appData;
        uint32 validTo;
    }

    /// @inheritdoc IConditionalOrderGenerator
    function getTradeableOrder(
        address owner,
        address,
        bytes32,
        bytes calldata staticInput,
        bytes calldata offchainInput
    ) public view override returns (GPv2Order.Data memory order) {
        // Watchtower must supply a quote.
        if (offchainInput.length == 0) revert IConditionalOrder.PollTryNextBlock("repayment quote required");

        Quote memory quote = abi.decode(offchainInput, (Quote));
        require(
            address(quote.sellToken) != address(0) && address(quote.buyToken) != address(0)
                && quote.sellToken != quote.buyToken && quote.sellAmount != 0 && quote.buyAmount != 0,
            IConditionalOrder.OrderNotValid("invalid repayment quote")
        );

        order = GPv2Order.Data({
            sellToken: quote.sellToken,
            buyToken: quote.buyToken,
            receiver: owner,
            sellAmount: quote.sellAmount,
            buyAmount: quote.buyAmount,
            validTo: quote.validTo,
            appData: quote.appData,
            feeAmount: 0, // Watchtower includes the CoW fee in sellAmount
            kind: GPv2Order.KIND_SELL,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
        if (!IAaveProtectionTrigger(owner).isOrderEligible(staticInput, order)) {
            revert IConditionalOrder.PollTryNextBlock("position outside protection trigger");
        }
    }
}

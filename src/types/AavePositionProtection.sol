// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IAavePositionProtector} from "../aave/interfaces/IAavePositionProtector.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

import {BaseConditionalOrder} from "../BaseConditionalOrder.sol";
import {IConditionalOrder, IConditionalOrderGenerator} from "../interfaces/IConditionalOrder.sol";

/// @notice Builds a full-fill buy order for the debt token needed to repay a flash loan.
/// @author CoW Foundation
contract AavePositionProtection is BaseConditionalOrder {
    /// @notice The amounts, order metadata, and expiry supplied with a repayment quote.
    struct Quote {
        /// @notice Collateral token the Protector may sell.
        IERC20 sellToken;
        /// @notice Debt token the order must buy.
        IERC20 buyToken;
        /// @notice Maximum collateral the order may sell, including fees, in token base units.
        uint256 sellAmount;
        /// @notice Debt token amount the order must buy in full, in token base units.
        uint256 buyAmount;
        /// @notice Hash of the app data document submitted to the Orderbook.
        bytes32 appData;
        /// @notice Unix timestamp when the CoW order expires.
        uint32 validTo;
    }

    /// @inheritdoc IConditionalOrderGenerator
    function getTradeableOrder(address owner, address, bytes32, bytes calldata, bytes calldata offchainInput)
        public
        view
        override
        returns (GPv2Order.Data memory order)
    {
        // Watchtower must supply a quote.
        if (offchainInput.length == 0) revert IConditionalOrder.PollTryNextBlock("repayment quote required");

        Quote memory quote = abi.decode(offchainInput, (Quote));
        require(
            address(quote.sellToken) != address(0) && address(quote.buyToken) != address(0)
                && quote.sellToken != quote.buyToken && quote.sellAmount != 0 && quote.buyAmount != 0,
            IConditionalOrder.OrderNotValid("invalid repayment quote")
        );

        // The Protector registered this order with ComposableCoW, so it is the order owner.
        require(
            IAavePositionProtector(owner).isOrderEligible(), IConditionalOrder.PollTryNextBlock("position ineligible")
        );

        order = GPv2Order.Data({
            sellToken: quote.sellToken,
            buyToken: quote.buyToken,
            receiver: owner,
            sellAmount: quote.sellAmount,
            buyAmount: quote.buyAmount,
            validTo: quote.validTo,
            appData: quote.appData,
            feeAmount: 0, // Watchtower includes the CoW fee in sellAmount.
            kind: GPv2Order.KIND_BUY,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
    }
}

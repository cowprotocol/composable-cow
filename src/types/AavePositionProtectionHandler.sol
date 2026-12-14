// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IAavePositionProtector} from "../aave/interfaces/IAavePositionProtector.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";

import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

import {BaseConditionalOrder} from "../BaseConditionalOrder.sol";
import {IConditionalOrder, IConditionalOrderGenerator} from "../interfaces/IConditionalOrder.sol";

/// @notice Builds a partially fillable buy order for the debt token needed to repay a flash loan.
/// @author CoW Foundation
contract AavePositionProtectionHandler is BaseConditionalOrder {
    error InvalidOrderLength();
    error ZeroSellToken();
    error ZeroBuyToken();
    error IdenticalTokens();
    error ZeroSellAmount();
    error ZeroBuyAmount();
    error ExpiredQuote();

    /// @notice The amounts, order metadata, and expiry supplied with a repayment quote.
    struct Quote {
        /// @notice Collateral token the Protector may sell.
        IERC20 sellToken;
        /// @notice Debt token the order must buy.
        IERC20 buyToken;
        /// @notice Maximum collateral the order may sell, including fees, in token base units.
        uint256 sellAmount;
        /// @notice Total debt token amount to buy, in token base units.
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
        // Watchtower must supply an encoded quote.
        if (offchainInput.length == 0) revert IConditionalOrder.PollTryNextBlock("repayment quote required");

        // Quote has six static ABI words.
        require(offchainInput.length == 6 * 32, InvalidOrderLength());
        Quote memory quote = abi.decode(offchainInput, (Quote));
        require(address(quote.sellToken) != address(0), ZeroSellToken());
        require(address(quote.buyToken) != address(0), ZeroBuyToken());
        require(quote.sellToken != quote.buyToken, IdenticalTokens());
        require(quote.sellAmount != 0, ZeroSellAmount());
        require(quote.buyAmount != 0, ZeroBuyAmount());
        require(quote.validTo > block.timestamp, ExpiredQuote());

        // Check the current position and whether this order can start or continue.
        require(
            IAavePositionProtector(owner).isProtectionNeeded(
                address(quote.sellToken), address(quote.buyToken), quote.validTo
            ),
            IConditionalOrder.PollTryNextBlock("position ineligible")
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
            partiallyFillable: true,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
    }
}

// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IAavePositionProtector} from "../aave/interfaces/IAavePositionProtector.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

import {BaseConditionalOrder} from "../BaseConditionalOrder.sol";
import {IConditionalOrder, IConditionalOrderGenerator} from "../interfaces/IConditionalOrder.sol";

/// @notice Builds a full-fill buy order for the debt token needed to repay a flash loan.
contract AavePositionProtection is BaseConditionalOrder {
    /// @notice The amounts, order metadata, and expiry supplied with a repayment quote.
    struct Quote {
        IERC20 sellToken;
        IERC20 buyToken;
        uint256 sellAmount;
        uint256 buyAmount;
        string appDataSuffix; // Exact JSON bytes after the loan principal tag in appData.
        uint32 validTo;
        uint256 loanPrincipal; // Debt tokens to borrow and repay on behalf of the borrower.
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
                && quote.sellToken != quote.buyToken && quote.sellAmount != 0 && quote.loanPrincipal != 0
                && quote.buyAmount >= quote.loanPrincipal,
            IConditionalOrder.OrderNotValid("invalid repayment quote")
        );
        require(
            IAavePositionProtector(owner).isOrderEligible(quote.sellAmount, keccak256(offchainInput)),
            IConditionalOrder.PollTryNextBlock("position or sell limit ineligible")
        );

        // The signed order commits to the loan principal even if Aave's fee changes after quoting.
        bytes32 appData = keccak256(
            abi.encodePacked(
                '{"metadata":{"utm":{"utmContent":"aave-loan-',
                Strings.toString(quote.loanPrincipal),
                '"',
                quote.appDataSuffix
            )
        );

        order = GPv2Order.Data({
            sellToken: quote.sellToken,
            buyToken: quote.buyToken,
            receiver: owner,
            sellAmount: quote.sellAmount,
            buyAmount: quote.buyAmount,
            validTo: quote.validTo,
            appData: appData,
            feeAmount: 0, // Watchtower includes the CoW fee in sellAmount.
            kind: GPv2Order.KIND_BUY,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
    }
}

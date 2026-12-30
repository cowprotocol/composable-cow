// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {ISpoke, ReserveFlags} from "aave-v4/src/spoke/interfaces/ISpoke.sol";
import {ReserveFlagsMap} from "aave-v4/src/spoke/libraries/ReserveFlagsMap.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {GPv2Settlement, GPv2Trade, GPv2Signing} from "cowprotocol/contracts/GPv2Settlement.sol";
import {IERC20 as Token} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Loan} from "../vendored/IFlashLoanRouter.sol";
import {IAavePositionProtector} from "../aave/interfaces/IAavePositionProtector.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";

import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

import {BaseConditionalOrder} from "../BaseConditionalOrder.sol";
import {IConditionalOrder, IConditionalOrderGenerator} from "../interfaces/IConditionalOrder.sol";

interface ILeveragePosition {
    function borrower() external view returns (address);
    function leveragePosition(address sell, address buy, uint32 validTo)
        external
        view
        returns (uint256, uint256, uint256);
}

/// @notice Builds a BUY for debt repayment or leverage.
/// @author CoW Foundation
contract AavePositionProtectionHandler is BaseConditionalOrder {
    error InvalidOrderLength();
    error ZeroSellToken();
    error ZeroBuyToken();
    error IdenticalTokens();
    error ZeroSellAmount();
    error ZeroBuyAmount();
    error ExpiredQuote();

    /// @notice Repayment sells collateral for debt tokens. Leverage reverses the pair.
    struct Quote {
        IERC20 sellToken;
        IERC20 buyToken;
        /// @notice Maximum amount the order may sell, including fees, in token base units.
        uint256 sellAmount;
        /// @notice Total amount to buy, in token base units.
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
        // Quote has six static ABI words.
        require(offchainInput.length == 6 * 32, InvalidOrderLength());
        Quote memory quote = abi.decode(offchainInput, (Quote));
        require(address(quote.sellToken) != address(0), ZeroSellToken());
        require(address(quote.buyToken) != address(0), ZeroBuyToken());
        require(quote.sellToken != quote.buyToken, IdenticalTokens());
        require(quote.sellAmount != 0, ZeroSellAmount());
        require(quote.buyAmount != 0, ZeroBuyAmount());
        require(quote.validTo > block.timestamp, ExpiredQuote());

        address sell = address(quote.sellToken);
        address buy = address(quote.buyToken);
        bool repay = IAavePositionProtector(owner).isProtectionNeeded(sell, buy, quote.validTo);
        require(
            repay || _canLeverage(owner, sell, buy, quote.validTo),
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
            partiallyFillable: repay,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
    }

    function _canLeverage(address owner, address sell, address buy, uint32 validTo) internal view returns (bool) {
        (bool ok, bytes memory data) =
            owner.staticcall(abi.encodeCall(ILeveragePosition.leveragePosition, (sell, buy, validTo)));
        // Only V4 returns debt, health factor and borrow allowance for this pair.
        return ok && data.length == 3 * 32;
    }

    /// @notice Estimate collateral to buy or sell for one V4 pair. Include fees in the debt change per whole token.
    function collateralForTarget(address owner, uint256 debtChangePerToken) external view returns (uint256) {
        if (debtChangePerToken == 0) return 0;
        IAavePositionProtector.PositionQuoteData[] memory inputs = IAavePositionProtector(owner).quoteInputs();
        if (inputs.length != 1) return 0;
        IAavePositionProtector.PositionQuoteData memory q = inputs[0];
        uint256 collateralValue = q.collateralOraclePrice * q.position.collateralFactorBps * 1e14;
        if (collateralValue == 0 || q.debtOraclePrice == 0) return 0;

        if (q.needsProtection) {
            if (q.position.collateralBalance == 0) return 0;
        } else if (
            !_canLeverage(owner, address(q.pair.debtToken), address(q.pair.collateralToken), uint32(block.timestamp + 1))
        ) {
            return 0;
        }
        uint256 target = q.config.targetHF;
        uint256 requiredValue =
            Math.mulDiv(q.debtOraclePrice * target, debtChangePerToken, 10 ** uint256(q.debtDecimals));
        if (requiredValue <= collateralValue) return 0;
        uint256 hf = q.position.healthFactor;
        uint256 gap = hf > target ? hf - target : target - hf;
        uint256 debt = ISpoke(q.config.market).getUserAccountData(ILeveragePosition(owner).borrower()).totalDebtValueRay;
        return Math.mulDiv(
            Math.mulDiv(debt, gap, 1e27), 10 ** uint256(q.collateralDecimals), requiredValue - collateralValue
        ) / 1e18;
    }

    /// @notice Checks the two tokens chosen for the sale because the health factor covers the whole account.
    function selectedReserves(
        ISpoke spoke,
        address borrower,
        IAavePositionProtector.TokenPair calldata tokens,
        IAavePositionProtector.ReservePairV4 calldata pair
    ) external view returns (bool eligible, uint16 collateralFactorBps) {
        ISpoke.Reserve memory collateral = spoke.getReserve(pair.collateralReserveId);
        uint256 collateralReserveId = pair.collateralReserveId;
        (bool collateralEnabled,) = spoke.getUserReserveStatus(collateralReserveId, borrower);
        // The borrower must turn on collateral for this reserve.
        if (!collateralEnabled) return (false, 0);

        ISpoke.UserPosition memory supply = spoke.getUserPosition(collateralReserveId, borrower);
        // That setting can stay on with no shares left.
        if (supply.suppliedShares == 0) return (false, 0);

        collateralFactorBps =
            spoke.getDynamicReserveConfig(collateralReserveId, collateral.dynamicConfigKey).collateralFactor;

        // Check the saved factor now and use the latest factor to size the sale.
        uint16 savedFactor = supply.dynamicConfigKey == collateral.dynamicConfigKey
            ? collateralFactorBps
            : spoke.getDynamicReserveConfig(collateralReserveId, supply.dynamicConfigKey).collateralFactor;
        if (savedFactor == 0) return (false, collateralFactorBps);

        // Aave accepts repayments on frozen debt but blocks deposits of frozen collateral.
        ISpoke.Reserve memory debt = spoke.getReserve(pair.debtReserveId);
        if (collateral.underlying != address(tokens.collateralToken) || debt.underlying != address(tokens.debtToken)) {
            return (false, 0);
        }
        uint8 blockedCollateralFlags = ReserveFlagsMap.PAUSED_MASK | ReserveFlagsMap.FROZEN_MASK;
        eligible = (ReserveFlags.unwrap(collateral.flags) & blockedCollateralFlags) == 0
            && (ReserveFlags.unwrap(debt.flags) & ReserveFlagsMap.PAUSED_MASK) == 0
            && _hubAllowsTransfers(spoke, collateral) && _hubAllowsTransfers(spoke, debt);
    }

    /// @notice Checks if the Hub lets the Spoke move this asset.
    /// @param spoke Spoke that uses the Hub.
    /// @param reserve Reserve for this asset.
    /// @return True if the Spoke is active and transfers are open.
    function _hubAllowsTransfers(ISpoke spoke, ISpoke.Reserve memory reserve) internal view returns (bool) {
        IHub.SpokeConfig memory hubConfig = IHub(address(reserve.hub)).getSpokeConfig(reserve.assetId, address(spoke));
        return hubConfig.active && !hubConfig.halted;
    }

    function loanOrder(bytes calldata callbackData, bytes32 domainSeparator)
        external
        view
        returns (
            GPv2Trade.Data memory trade,
            bytes memory uid,
            IAavePositionProtector.TokenPair memory pair,
            bool leverage
        )
    {
        // The first 32 bytes give the loan count. The settlement call comes next, then the remaining loans.
        uint256 settlementEnd = callbackData.length - uint256(bytes32(callbackData[:32])) * Loan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlementCall = callbackData[32:settlementEnd];

        // Accept only calls to settle.
        require(bytes4(settlementCall[:4]) == GPv2Settlement.settle.selector, IAavePositionProtector.InvalidLoan());

        // Read the tokens and trades and skip the pointer to clearing prices.
        (address[] memory tokens,, GPv2Trade.Data[] memory trades) =
            abi.decode(settlementCall[4:], (address[], uint256, GPv2Trade.Data[]));

        for (uint256 i; i < trades.length; ++i) {
            trade = trades[i];

            // Look for the calling protector's address in the first 20 bytes of the signature.
            if (trade.signature.length <= 20 || address(bytes20(trade.signature)) != msg.sender) continue;

            // Only ERC-1271 asks this protector to check the signature.
            GPv2Order.Data memory order;
            {
                GPv2Signing.Scheme scheme;
                (order.kind, order.partiallyFillable, order.sellTokenBalance, order.buyTokenBalance, scheme) =
                    GPv2Trade.extractFlags(trade.flags);
                if (scheme != GPv2Signing.Scheme.Eip1271) continue;
            }

            // Use the signed token pair for the whole loan.
            order.sellToken = IERC20(tokens[trade.sellTokenIndex]);
            order.buyToken = IERC20(tokens[trade.buyTokenIndex]);
            leverage = !order.partiallyFillable;
            pair.collateralToken = Token(address(leverage ? order.buyToken : order.sellToken));
            pair.debtToken = Token(address(leverage ? order.sellToken : order.buyToken));
            require(
                order.kind == GPv2Order.KIND_BUY && trade.receiver == msg.sender && trade.feeAmount == 0
                    && trade.executedAmount != 0 && trade.executedAmount <= trade.buyAmount,
                IAavePositionProtector.InvalidLoan()
            );
            if (leverage) {
                require(
                    trades.length == 1 && settlementEnd == callbackData.length
                        && trade.executedAmount == trade.buyAmount,
                    IAavePositionProtector.InvalidLoan()
                );
            }
            // The signed totals determine the UID even on a partial repayment.
            order.receiver = trade.receiver;
            order.sellAmount = trade.sellAmount;
            order.buyAmount = trade.buyAmount;
            order.validTo = trade.validTo;
            order.appData = trade.appData;
            uid = abi.encodePacked(GPv2Order.hash(order, domainSeparator), trade.receiver, trade.validTo);
            return (trade, uid, pair, leverage);
        }
        revert IAavePositionProtector.InvalidLoan();
    }
}

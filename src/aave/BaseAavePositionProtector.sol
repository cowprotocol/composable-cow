// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CoWSettlement} from "../vendored/CoWSettlement.sol";
import {IAaveFlashLender} from "../vendored/IAaveFlashLender.sol";
import {AavePositionProtectionHandler} from "../types/AavePositionProtectionHandler.sol";
import {IFlashLoanRouter} from "../vendored/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {ERC1271Forwarder} from "../ERC1271Forwarder.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {ConditionalOrdersUtilsLib} from "../types/ConditionalOrdersUtilsLib.sol";
import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";

/// @notice Shared logic for selling collateral through CoW to repay Aave debt.
/// @author CoW Foundation
abstract contract BaseAavePositionProtector is ERC1271Forwarder, IAavePositionProtector {
    using SafeERC20 for IERC20;

    /// @notice A health factor of 1 is the liquidation threshold, written as 1e18.
    uint256 internal constant MIN_HEALTH_FACTOR = 1e18;

    /// @notice Borrower whose debt we repay.
    address internal immutable BORROWER;
    /// @notice Aave V3 pool that lends and collects the debt tokens.
    IAaveFlashLender internal immutable FLASH_LENDER;
    /// @notice Router that can start a fill.
    IFlashLoanRouter internal immutable FLASHLOAN_ROUTER;
    /// @notice Handler for orders this protector registers.
    AavePositionProtectionHandler internal immutable HANDLER;
    /// @notice Settlement verifies the selected trade.
    CoWSettlement internal immutable SETTLEMENT;
    /// @notice Relayer that can pull sold collateral.
    address internal immutable VAULT_RELAYER;

    /// @notice Sets when the borrower can edit the config and CoW can fill it.
    LoanPhase internal transient activePhase;
    /// @notice Hash of the loan amount and data Aave must return once.
    bytes32 internal transient expectedCallbackHash;
    /// @notice Identifies the order and registration data chosen for this loan.
    /// @dev The hash covers the ERC-1271 signature, including its 20 byte owner prefix.
    bytes32 internal transient activeSignatureHash;
    /// @notice The price check and the event after repayment both need the amount spent after refunds.
    uint256 internal transient collateralSpent;

    /// @inheritdoc IAavePositionProtector
    PositionProtectionConfig public override config;

    /// @notice Exact sell and buy token combinations approved by the borrower.
    mapping(IERC20 collateral => mapping(IERC20 debt => bool)) internal approved;

    /// @notice Only the borrower can change protection.
    modifier onlyBorrower() {
        require(msg.sender == BORROWER, BorrowerOnly());
        _;
    }

    /// @notice Allow config changes only between loans.
    modifier whenIdle() {
        require(activePhase == LoanPhase.Idle, InvalidConfig());
        _;
    }

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        CoWSettlement settlement_,
        IAaveFlashLender flashLender_,
        IFlashLoanRouter router_,
        address borrower_
    ) ERC1271Forwarder(registry) {
        require(
            address(handler_) != address(0) && address(registry) != address(0) && address(settlement_) != address(0)
                && address(flashLender_) != address(0) && address(router_) != address(0) && borrower_ != address(0),
            InvalidDeployment()
        );

        address vaultRelayer_ = settlement_.vaultRelayer();
        require(vaultRelayer_ != address(0), InvalidDeployment());

        HANDLER = AavePositionProtectionHandler(address(handler_));
        BORROWER = borrower_;
        FLASH_LENDER = flashLender_;
        FLASHLOAN_ROUTER = router_;
        SETTLEMENT = settlement_;
        VAULT_RELAYER = vaultRelayer_;
    }

    /// @inheritdoc IAavePositionProtector
    function cancel() external override onlyBorrower whenIdle {
        // Clear the config before removing the standing order.
        delete config;
        composableCoW.remove(composableCoW.hash(_orderParams()));
    }

    /// @inheritdoc IAavePositionProtector
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external
        override
    {
        // A loan needs a config that exists and has time left.
        require(_isProtectionActive(config.market, config.expiry), InvalidConfig());

        // Only the router may borrow this debt token from the configured lender.
        require(
            msg.sender == address(FLASHLOAN_ROUTER) && lender == address(FLASH_LENDER) && activePhase == LoanPhase.Idle,
            InvalidLoan()
        );

        (GPv2Trade.Data memory trade, bytes memory uid, TokenPair memory pair, bool leverage) =
            HANDLER.loanOrder(callbackData, SETTLEMENT.domainSeparator());
        require(approved[pair.collateralToken][pair.debtToken], InvalidConfig());
        require(
            trade.validTo > block.timestamp && (config.expiry == 0 || trade.validTo <= config.expiry),
            InvalidOrderExpiry()
        );
        require(token == address(pair.debtToken), InvalidLoan());
        if (leverage) {
            return _increaseLeverage(pair, amount, trade, uid, callbackData);
        }

        Position memory position = _position(config, pair);

        // For a partial fill, size the flashloan according to the buy amount.
        if (trade.executedAmount < trade.buyAmount) {
            uint256 maxBps = ConditionalOrdersUtilsLib.MAX_BPS;
            // Leave room for the flashloan premium in the partial fill amount.
            uint256 maxPrincipal =
                Math.mulDiv(trade.executedAmount, maxBps, maxBps + FLASH_LENDER.FLASHLOAN_PREMIUM_TOTAL());
            amount = Math.min(amount, maxPrincipal);
        }
        require(amount != 0 && amount <= position.debt, InvalidLoan());

        // The borrower can still be protected below the liquidation threshold.
        require(
            _isInTriggerRange(position.healthFactor, config.deleverageTriggerHF),
            IneligibleHealthFactor(position.healthFactor)
        );

        // Calculate the maximum collateral to sell for this fill's share of the buy amount.
        uint256 sellLimit = Math.mulDiv(trade.sellAmount, trade.executedAmount, trade.buyAmount);
        require(sellLimit != 0 && sellLimit <= position.allowance, InsufficientCollateralAllowance());
        require(sellLimit <= position.collateralBalance, UnsupportedPosition());

        uint256 filled = _flashLoan(pair, amount, trade, uid, callbackData, sellLimit);

        // Check the actual collateral debit and position after Aave collects its loan.
        require(collateralSpent <= sellLimit, InsufficientCollateralAllowance());
        require(_debtBalance(pair) < position.debt, DebtNotReduced());
        uint256 finalHF = _healthFactor(config.market);

        // A full or final fill must reach the target. An intermediate fill must improve health.
        if (filled == trade.buyAmount) {
            require(finalHF >= config.targetHF, TargetHealthFactorMissed(finalHF));
        } else {
            require(finalHF > position.healthFactor, IneligibleHealthFactor(finalHF));
        }

        emit ProtectionUsed(collateralSpent, finalHF);
    }

    // Only repayment withdraws collateral. A leverage BUY sells the loan instead.
    function _flashLoan(
        TokenPair memory pair,
        uint256 amount,
        GPv2Trade.Data memory trade,
        bytes memory uid,
        bytes calldata callbackData,
        uint256 sellLimit
    ) internal returns (uint256 filled) {
        // Save the starting balances to check after repayment.
        uint256 collateralBefore = _balance(pair.collateralToken, address(this));
        uint256 fundsBefore = _balance(pair.debtToken, address(this));

        // Bind Aave's callback and the upcoming Settlement signature to this trade.
        bytes memory data = abi.encode(sellLimit, trade.executedAmount, callbackData, fundsBefore, pair);
        activeSignatureHash = keccak256(trade.signature);
        expectedCallbackHash = keccak256(abi.encode(amount, keccak256(data)));

        uint256 filledBefore = SETTLEMENT.filledAmount(uid);
        activePhase = LoanPhase.InLoan;
        FLASH_LENDER.flashLoanSimple(address(this), address(pair.debtToken), amount, data, 0);

        // This hash stays set if Aave skips the callback.
        require(expectedCallbackHash == bytes32(0), InvalidLoan());

        // Repayment must leave both starting balances intact and no allowance for Aave.
        require(
            _balance(pair.collateralToken, address(this)) == collateralBefore
                && _balance(pair.debtToken, address(this)) == fundsBefore
                && pair.debtToken.allowance(address(this), address(FLASH_LENDER)) == 0,
            UnexpectedTokenMovement()
        );

        // Settlement tracks the cumulative BUY. This loan must cover exactly one fill.
        filled = SETTLEMENT.filledAmount(uid);
        require(filled == filledBefore + trade.executedAmount, InvalidLoan());

        delete activePhase;
    }

    /// @inheritdoc IAavePositionProtector
    function executeOperation(address asset, uint256 principal, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool accepted)
    {
        // Accept only Aave's callback for the requested loan.
        require(
            msg.sender == address(FLASH_LENDER) && initiator == address(this) && activePhase == LoanPhase.InLoan
                && expectedCallbackHash == keccak256(abi.encode(principal, keccak256(data))),
            InvalidLoan()
        );

        // Clear the hash to accept the callback only once.
        delete expectedCallbackHash;

        (uint256 sellLimit, uint256 buyAmount, bytes memory callbackData, uint256 originalFunds, TokenPair memory pair)
        = abi.decode(data, (uint256, uint256, bytes, uint256, TokenPair));
        require(asset == address(pair.debtToken), InvalidLoan());

        require(_balance(pair.debtToken, address(this)) == originalFunds + principal, UnexpectedTokenMovement());
        uint256 flashLoanRepayment = principal + premium;
        // A zero collateral limit means we sell the loan to buy collateral.
        if (sellLimit == 0) {
            return _supplyAndBorrow(pair, principal, buyAmount, callbackData, originalFunds, flashLoanRepayment);
        }

        // The trade must cover both the flash loan and its fee.
        require(buyAmount >= flashLoanRepayment, InvalidLoan());

        // Read oracle prices before changing the position.
        uint256 priceNumerator;
        uint256 priceDenominator;
        {
            (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals) =
                _marketPrices(pair);
            require(collateralPrice != 0 && debtPrice != 0, InvalidOraclePrice());
            priceNumerator = collateralPrice * (ConditionalOrdersUtilsLib.MAX_BPS - config.maxOraclePriceDiscountBps)
                * 10 ** uint256(debtDecimals);
            priceDenominator = debtPrice * 10 ** uint256(collateralDecimals) * ConditionalOrdersUtilsLib.MAX_BPS;
        }

        // Pay down the borrower's existing debt with the loan.
        _repayPositionDebt(pair, principal);

        // Sell through CoW and return any unsold collateral.
        collateralSpent = _settleOrder(pair, sellLimit, buyAmount, callbackData);

        // Check the oracle price floor against collateral spent after refunds.
        uint256 minimum = Math.mulDiv(collateralSpent, priceNumerator, priceDenominator, Math.Rounding.Up);
        require(buyAmount >= minimum, PriceBelowOracleFloor(buyAmount, minimum));

        // Set aside repayment from this sale alone.
        uint256 available = _balance(pair.debtToken, address(this)) - originalFunds;
        require(available >= flashLoanRepayment, UnexpectedTokenMovement());

        // If the sale brings in more than the loan and fee, send the difference to the borrower.
        if (available > flashLoanRepayment) {
            pair.debtToken.safeTransfer(BORROWER, available - flashLoanRepayment);
        }

        // Aave collects the loan and fee after this callback returns.
        pair.debtToken.forceApprove(address(FLASH_LENDER), flashLoanRepayment);
        return true;
    }

    /// @notice Returns the borrower whose debt we repay.
    /// @return Borrower address set at deployment.
    function borrower() external view returns (address) {
        return BORROWER;
    }

    /// @inheritdoc IAavePositionProtector
    function isProtectionActive() external view override returns (bool) {
        return _isProtectionActive(config.market, config.expiry);
    }

    /// @inheritdoc IAavePositionProtector
    function isProtectionNeeded(address sellToken, address buyToken, uint32 validTo)
        external
        view
        override
        returns (bool)
    {
        // The position already passed the trigger check before the flash loan.
        if (activePhase == LoanPhase.Settling) return approved[IERC20(sellToken)][IERC20(buyToken)];
        if (activePhase != LoanPhase.Idle) return false;

        PositionProtectionConfig memory currentConfig = config;
        TokenPair memory pair = TokenPair(IERC20(sellToken), IERC20(buyToken));
        if (!approved[pair.collateralToken][pair.debtToken]) return false;
        if (!_isProtectionActive(currentConfig.market, currentConfig.expiry)) return false;
        if (validTo <= block.timestamp || (currentConfig.expiry != 0 && validTo > currentConfig.expiry)) {
            return false;
        }

        return _position(currentConfig, pair).collateralBalance != 0;
    }

    /// @notice Verifies a fill or previews an order between loans.
    /// @param digest EIP-712 hash of the order to check.
    /// @param signature Encoded order and registration data for ComposableCoW.
    /// @return ERC-1271 success value for a valid order.
    function isValidSignature(bytes32 digest, bytes memory signature) public view override returns (bytes4) {
        // Restore the owner prefix to compare against the chosen signature.
        if (msg.sender == address(SETTLEMENT)) {
            require(
                activePhase == LoanPhase.Settling
                    && keccak256(abi.encodePacked(address(this), signature)) == activeSignatureHash,
                InvalidLoan()
            );
        } else {
            // Other callers can preview orders between loans.
            require(activePhase == LoanPhase.Idle, InvalidLoan());
        }

        // Check the order hash, registered handler and any swap guard.
        return super.isValidSignature(digest, signature);
    }

    /// @notice Returns one quote per pair while protection is active.
    function _quoteInputs(TokenPair[] storage pairs) internal view returns (PositionQuoteData[] memory inputs) {
        PositionProtectionConfig memory currentConfig = config;
        if (!_isProtectionActive(currentConfig.market, currentConfig.expiry)) return new PositionQuoteData[](0);

        inputs = new PositionQuoteData[](pairs.length);
        for (uint256 i; i < inputs.length; ++i) {
            PositionQuoteData memory quote = inputs[i];
            quote.config = currentConfig;
            quote.pair = pairs[i];
            quote.position = _position(currentConfig, quote.pair);
            quote.needsProtection = _isInTriggerRange(quote.position.healthFactor, currentConfig.deleverageTriggerHF);

            // Skip prices and fees when neither trade is available.
            if (
                quote.position.collateralBalance == 0
                    && (
                        currentConfig.leverageTriggerHF == 0
                            || quote.position.healthFactor < currentConfig.leverageTriggerHF
                    )
            ) continue;
            (quote.collateralOraclePrice, quote.debtOraclePrice, quote.collateralDecimals, quote.debtDecimals) =
                _marketPrices(quote.pair);
            if (quote.collateralOraclePrice == 0 || quote.debtOraclePrice == 0) {
                quote.position.collateralBalance = 0;
                continue;
            }
            quote.flashLender = address(FLASH_LENDER);
            quote.flashLoanFeeBps = FLASH_LENDER.FLASHLOAN_PREMIUM_TOTAL();
        }
    }

    /// @notice The borrower can set a config before borrowing or approving collateral, and change it later.
    /// @dev Each adapter declares setProtection in its own interface and applies onlyBorrower and whenIdle at entry.
    /// @param newConfig Market and shared limits chosen in the adapter.
    function _setProtection(PositionProtectionConfig memory newConfig) internal {
        require(
            newConfig.market != address(0) && newConfig.deleverageTriggerHF > MIN_HEALTH_FACTOR
                && newConfig.targetHF > newConfig.deleverageTriggerHF
                && newConfig.maxOraclePriceDiscountBps < ConditionalOrdersUtilsLib.MAX_BPS
                && (newConfig.expiry == 0 || block.timestamp < newConfig.expiry),
            InvalidConfig()
        );

        // Save the config before registering the standing order.
        config = newConfig;
        composableCoW.create(_orderParams(), true);
    }

    /// @notice Drop old approvals on replacement. Cancellation only needs to deactivate the config.
    function _clearPairs(TokenPair[] storage pairs) internal {
        while (pairs.length != 0) {
            TokenPair storage pair = pairs[pairs.length - 1];
            delete approved[pair.collateralToken][pair.debtToken];
            pairs.pop();
        }
    }

    /// @notice Approve one distinct token pair for the next registration.
    function _approvePair(IERC20 collateral, IERC20 debt) internal {
        require(
            address(collateral) != address(0) && address(debt) != address(0) && collateral != debt,
            UnsupportedPosition()
        );
        require(!approved[collateral][debt], InvalidConfig());
        approved[collateral][debt] = true;
    }

    /// @notice Sells through CoW and returns unsold collateral to the position or wallet.
    /// @param pair Selected collateral and debt tokens.
    /// @param sellLimit Most collateral the trade can sell.
    /// @param buyAmount Debt tokens due to the protector.
    /// @param callbackData Settlement data to return to the router unchanged.
    /// @return debit Amount withdrawn minus the refund, or zero if the refund covers it.
    function _settleOrder(TokenPair memory pair, uint256 sellLimit, uint256 buyAmount, bytes memory callbackData)
        internal
        returns (uint256)
    {
        IERC20 collateral = pair.collateralToken;
        uint256 withdrawn = _withdrawCollateral(pair, sellLimit);

        uint256 unused = _swap(collateral, pair.debtToken, sellLimit, buyAmount, callbackData);
        if (unused == 0) return withdrawn;

        uint256 refunded = _refundUnusedCollateral(pair, unused);
        return withdrawn > refunded ? withdrawn - refunded : 0;
    }

    function _swap(IERC20 sell, IERC20 buy, uint256 sellLimit, uint256 buyAmount, bytes memory callbackData)
        internal
        returns (uint256 unused)
    {
        uint256 beforeSwap = _balance(buy, address(this));
        sell.forceApprove(VAULT_RELAYER, sellLimit);
        activePhase = LoanPhase.Settling;
        FLASHLOAN_ROUTER.borrowerCallBack(callbackData);
        activePhase = LoanPhase.InLoan;
        require(_balance(buy, address(this)) >= beforeSwap + buyAmount, UnexpectedTokenMovement());
        unused = sell.allowance(address(this), VAULT_RELAYER);
        if (unused != 0) sell.forceApprove(VAULT_RELAYER, 0);
    }

    function _increaseLeverage(TokenPair memory, uint256, GPv2Trade.Data memory, bytes memory, bytes calldata)
        internal
        virtual
    {
        revert InvalidLoan();
    }

    function _supplyAndBorrow(TokenPair memory, uint256, uint256, bytes memory, uint256, uint256)
        internal
        virtual
        returns (bool)
    {
        revert InvalidLoan();
    }

    /// @notice Checks that the config exists and has time left.
    /// @param market Market address, or zero for no config.
    /// @param expiry When the config expires, or zero for no expiry.
    /// @return True if the config exists and has time left.
    function _isProtectionActive(address market, uint32 expiry) internal view returns (bool) {
        return market != address(0) && (expiry == 0 || block.timestamp < expiry);
    }

    /// @notice Returns the parameters for this protector's standing order.
    /// @dev ComposableCoW tracks the protector as owner. The protector tracks the borrower and config.
    /// @return Handler, zero salt and empty static input.
    function _orderParams() internal view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(HANDLER, bytes32(0), "");
    }

    /// @notice Checks whether the health factor allows a fill.
    /// @param hf Current health factor, with 1 written as 1e18.
    /// @param deleverageTriggerHF Highest health factor that permits debt repayment.
    /// @return True at or below the trigger, including positions open to liquidation.
    function _isInTriggerRange(uint256 hf, uint64 deleverageTriggerHF) internal pure returns (bool) {
        return hf <= deleverageTriggerHF;
    }

    /// @notice Reads the holder's current token balance.
    /// @param token Token to read.
    /// @param holder Account holding the tokens.
    /// @return Current balance in token units.
    function _balance(IERC20 token, address holder) internal view returns (uint256) {
        return token.balanceOf(holder);
    }

    /// @notice Sends unsold collateral back to the position or wallet.
    /// @param pair Selected collateral and debt tokens.
    /// @param amount Unsold collateral in base units of the underlying token.
    /// @return refunded Credit to the position or wallet in underlying base units, capped at the unsold amount.
    function _refundUnusedCollateral(TokenPair memory pair, uint256 amount)
        internal
        virtual
        returns (uint256 refunded);

    /// @notice Withdraws the sale amount and measures what left the position.
    /// @param pair Selected collateral and debt tokens.
    /// @param collateralAmount Withdrawal limit in underlying base units.
    /// @return spent Actual withdrawal in underlying base units, within the borrower's allowance.
    function _withdrawCollateral(TokenPair memory pair, uint256 collateralAmount)
        internal
        virtual
        returns (uint256 spent);

    /// @notice Uses the borrowed funds to repay the borrower's existing Aave debt.
    /// @param pair Selected collateral and debt tokens.
    /// @param principal Borrowed amount to repay, in debt token base units.
    function _repayPositionDebt(TokenPair memory pair, uint256 principal) internal virtual;

    /// @notice Reads prices and token decimals from the borrower's market.
    /// @param pair Selected collateral and debt tokens.
    /// @return collateralPrice Oracle value of one whole collateral token.
    /// @return debtPrice Value of one whole debt token in the same oracle units.
    /// @return collateralDecimals Decimal places in the collateral token.
    /// @return debtDecimals Decimal places in the debt token.
    function _marketPrices(TokenPair memory pair)
        internal
        view
        virtual
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals);

    /// @notice Reads the debt, health factor and collateral available to sell.
    /// @param currentConfig Market and trigger to check.
    /// @param pair Selected collateral and debt tokens.
    /// @return position Sellable collateral is zero unless the pair, health factor and approval allow a sale.
    function _position(PositionProtectionConfig memory currentConfig, TokenPair memory pair)
        internal
        view
        virtual
        returns (Position memory position);

    /// @notice Reads what the borrower still owes in this reserve.
    /// @param pair Debt reserve to check.
    /// @return Debt still owed in debt token base units.
    function _debtBalance(TokenPair memory pair) internal view virtual returns (uint256);

    /// @notice Reads the borrower's health factor in this market.
    /// @param market Pool or Spoke where the borrower holds the position.
    /// @return hf Health factor for the whole account, where 1e18 means 1.
    function _healthFactor(address market) internal view virtual returns (uint256 hf);
}

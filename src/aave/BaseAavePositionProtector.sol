// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CoWSettlement} from "../vendored/CoWSettlement.sol";
import {IAaveFlashLender} from "../vendored/IAaveFlashLender.sol";
import {GPv2Settlement} from "cowprotocol/contracts/GPv2Settlement.sol";

import {IFlashLoanRouter, Loan} from "../vendored/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {ERC1271Forwarder} from "../ERC1271Forwarder.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {ConditionalOrdersUtilsLib} from "../types/ConditionalOrdersUtilsLib.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20 as OrderToken} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
import {GPv2Signing} from "cowprotocol/contracts/mixins/GPv2Signing.sol";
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
    IConditionalOrder internal immutable HANDLER;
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

    /// @notice Settlement and collateral totals for one signed BUY, including after it closes.
    struct PartialProgress {
        /// @notice Debt tokens bought so far, in debt-token base units.
        uint256 filled;
        /// @notice Collateral debited across all fills after refunds, in collateral-token base units.
        uint256 collateralSpent;
        /// @notice True once the target is reached or a config change retires this order.
        bool closed;
        /// @notice Signed order expiry, in Unix seconds.
        uint32 validTo;
    }

    /// @notice Digest of the last unfinished order. It can continue above the trigger until it expires.
    bytes32 internal activeOrderDigest;
    /// @notice Fill history by signed digest. Settlement overwrites its own counter on invalidation.
    mapping(bytes32 digest => PartialProgress) public partialProgress;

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

        HANDLER = handler_;
        BORROWER = borrower_;
        FLASH_LENDER = flashLender_;
        FLASHLOAN_ROUTER = router_;
        SETTLEMENT = settlement_;
        VAULT_RELAYER = vaultRelayer_;
    }

    /// @inheritdoc IAavePositionProtector
    function cancel() external override onlyBorrower whenIdle {
        // Clear the config and active order before notifying Settlement and ComposableCoW.
        delete config;
        _invalidateActiveOrder();
        composableCoW.remove(composableCoW.hash(_orderParams()));
    }

    /// @inheritdoc IAavePositionProtector
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external
        override
    {
        PositionProtectionConfig memory currentConfig = config;

        // A loan needs a config that exists and has time left.
        require(_isProtectionActive(currentConfig.market, currentConfig.expiry), InvalidConfig());

        // Only the router may borrow this debt token from the configured lender.
        require(
            msg.sender == address(FLASHLOAN_ROUTER) && lender == address(FLASH_LENDER) && activePhase == LoanPhase.Idle
                && token == address(currentConfig.debtToken) && amount != 0,
            InvalidLoan()
        );

        Position memory position = _position(currentConfig);

        // Borrow at most what the position owes in this reserve.
        require(amount <= position.debt, InvalidLoan());

        (GPv2Trade.Data memory trade, bytes32 digest) = _validateLoanOrder(currentConfig, callbackData);
        require(_canFill(currentConfig, digest, position.healthFactor), IneligibleHealthFactor(position.healthFactor));

        // Rounding each fill's share down keeps the sum within the signed sell amount.
        uint256 sellLimit = Math.mulDiv(trade.sellAmount, trade.executedAmount, trade.buyAmount);
        require(sellLimit != 0 && sellLimit <= position.allowance, InsufficientCollateralAllowance());
        require(sellLimit <= position.collateralBalance, UnsupportedPosition());

        // Save the starting balances to check after repayment.
        uint256 collateralBefore = _balance(currentConfig.collateralToken, address(this));
        uint256 fundsBefore = _balance(currentConfig.debtToken, address(this));

        // Bind Aave's callback and the upcoming Settlement signature to this trade.
        bytes memory data = abi.encode(sellLimit, trade.executedAmount, callbackData, fundsBefore);
        activeSignatureHash = keccak256(trade.signature);
        expectedCallbackHash = keccak256(abi.encode(amount, keccak256(data)));

        // Aave calls executeOperation, which clears expectedCallbackHash before using the loan.
        activePhase = LoanPhase.InLoan;
        FLASH_LENDER.flashLoanSimple(address(this), token, amount, data, 0);

        // This hash stays set if Aave skips the callback.
        require(expectedCallbackHash == bytes32(0), InvalidLoan());

        // Repayment must leave both starting balances intact and no allowance for Aave.
        require(
            _balance(currentConfig.collateralToken, address(this)) == collateralBefore
                && _balance(currentConfig.debtToken, address(this)) == fundsBefore
                && currentConfig.debtToken.allowance(address(this), lender) == 0,
            UnexpectedTokenMovement()
        );

        // Check the actual collateral debit and position after Aave collects its loan.
        require(collateralSpent <= sellLimit, InsufficientCollateralAllowance());
        require(_debtBalance(currentConfig) < position.debt, DebtNotReduced());
        uint256 finalHF = _healthFactor(currentConfig.market);

        // Settlement must have filled exactly the piece selected for this flash loan.
        PartialProgress storage progress = partialProgress[digest];
        bytes memory uid = abi.encodePacked(digest, address(this), trade.validTo);
        uint256 filled = SETTLEMENT.filledAmount(uid);
        require(filled == progress.filled + trade.executedAmount, InvalidLoan());

        // A fill may stop below target only if health improved and some of the order remains.
        bool reachedTarget = finalHF >= currentConfig.targetHF;
        if (!reachedTarget) {
            require(filled < trade.buyAmount, TargetHealthFactorMissed(finalHF));
            require(finalHF > position.healthFactor, IneligibleHealthFactor(finalHF));
        }

        // Record the real totals before invalidating a remainder. Keep the loan locked through that call.
        progress.filled = filled;
        progress.collateralSpent += collateralSpent;
        progress.closed = reachedTarget;
        progress.validTo = trade.validTo;
        activeOrderDigest = reachedTarget ? bytes32(0) : digest;
        if (reachedTarget && filled < trade.buyAmount) SETTLEMENT.invalidateOrder(uid);

        emit ProtectionUsed(collateralSpent, finalHF);
        delete activePhase;
    }

    /// @inheritdoc IAavePositionProtector
    function executeOperation(address asset, uint256 principal, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool accepted)
    {
        PositionProtectionConfig memory currentConfig = config;

        // Accept only Aave's callback for the requested loan.
        require(
            msg.sender == address(FLASH_LENDER) && initiator == address(this) && activePhase == LoanPhase.InLoan
                && asset == address(currentConfig.debtToken)
                && expectedCallbackHash == keccak256(abi.encode(principal, keccak256(data))),
            InvalidLoan()
        );

        // Clear the hash to accept the callback only once.
        delete expectedCallbackHash;

        (uint256 sellLimit, uint256 buyAmount, bytes memory callbackData, uint256 originalFunds) =
            abi.decode(data, (uint256, uint256, bytes, uint256));

        // The trade must cover both the flash loan and its fee.
        uint256 flashLoanRepayment = principal + premium;
        require(buyAmount >= flashLoanRepayment, InvalidLoan());

        // Read oracle prices before changing the position.
        uint256 priceNumerator;
        uint256 priceDenominator;
        {
            (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals) =
                _marketPrices(currentConfig);
            priceNumerator = collateralPrice
                * (ConditionalOrdersUtilsLib.MAX_BPS - currentConfig.maxOraclePriceDiscountBps)
                * 10 ** uint256(debtDecimals);
            priceDenominator = debtPrice * 10 ** uint256(collateralDecimals) * ConditionalOrdersUtilsLib.MAX_BPS;
        }

        // Check that the full loan arrived.
        require(
            _balance(currentConfig.debtToken, address(this)) == originalFunds + principal, UnexpectedTokenMovement()
        );

        // Pay down the borrower's existing debt with the loan.
        _repayPositionDebt(currentConfig, principal);

        // Sell through CoW and return any unsold collateral.
        collateralSpent = _settleOrder(currentConfig, sellLimit, buyAmount, callbackData);

        // Check the oracle price floor against collateral spent after refunds.
        uint256 minimum = Math.mulDiv(collateralSpent, priceNumerator, priceDenominator, Math.Rounding.Up);
        require(buyAmount >= minimum, PriceBelowOracleFloor(buyAmount, minimum));

        // Set aside repayment from this sale alone.
        uint256 available = _balance(currentConfig.debtToken, address(this)) - originalFunds;
        require(available >= flashLoanRepayment, UnexpectedTokenMovement());

        // If the sale brings in more than the loan and fee, send the difference to the borrower.
        if (available > flashLoanRepayment) {
            currentConfig.debtToken.safeTransfer(BORROWER, available - flashLoanRepayment);
        }

        // Aave collects the loan and fee after this callback returns.
        currentConfig.debtToken.forceApprove(address(FLASH_LENDER), flashLoanRepayment);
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
    function isOrderEligible(GPv2Order.Data calldata order) external view override returns (bool) {
        PositionProtectionConfig memory currentConfig = config;
        // An unfilled quote can survive a config update if its tokens and expiry still fit.
        if (
            !_isProtectionActive(currentConfig.market, currentConfig.expiry)
                || address(order.sellToken) != address(currentConfig.collateralToken)
                || address(order.buyToken) != address(currentConfig.debtToken) || order.validTo <= block.timestamp
                || (currentConfig.expiry != 0 && order.validTo > currentConfig.expiry)
        ) return false;
        bytes32 digest = GPv2Order.hash(order, SETTLEMENT.domainSeparator());
        if (partialProgress[digest].closed) return false;
        // The position already passed the trigger check before the flash loan.
        if (activePhase == LoanPhase.Settling) return true;
        if (activePhase != LoanPhase.Idle) return false;
        Position memory position = _position(currentConfig);
        return position.collateralBalance != 0 && _canFill(currentConfig, digest, position.healthFactor);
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

    /// @inheritdoc IAavePositionProtector
    function quoteInputs() public view virtual override returns (PositionQuoteData memory inputs) {
        PositionProtectionConfig memory currentConfig = config;
        if (!_isProtectionActive(currentConfig.market, currentConfig.expiry)) return inputs;

        inputs.config = currentConfig;
        inputs.position = _position(currentConfig);
        inputs.needsProtection = inputs.position.healthFactor <= currentConfig.triggerHF;

        // Skip prices and fees when the adapter reports no collateral to sell.
        if (inputs.position.collateralBalance == 0) return inputs;

        (inputs.collateralOraclePrice, inputs.debtOraclePrice, inputs.collateralDecimals, inputs.debtDecimals) =
            _marketPrices(currentConfig);
        inputs.flashLender = address(FLASH_LENDER);
        inputs.flashLoanFeeBps = FLASH_LENDER.FLASHLOAN_PREMIUM_TOTAL();
    }

    /// @notice The borrower can set a config before borrowing or approving collateral, and change it later.
    /// @dev Each adapter declares registerProtection in its own interface and applies onlyBorrower and whenIdle at entry.
    /// @param newConfig Market, tokens and limits chosen in the adapter.
    function _registerProtection(PositionProtectionConfig memory newConfig) internal {
        require(
            newConfig.market != address(0) && newConfig.triggerHF > MIN_HEALTH_FACTOR
                && newConfig.targetHF > newConfig.triggerHF
                && newConfig.maxOraclePriceDiscountBps < ConditionalOrdersUtilsLib.MAX_BPS
                && (newConfig.expiry == 0 || block.timestamp < newConfig.expiry),
            InvalidConfig()
        );

        require(
            address(newConfig.collateralToken) != address(0) && address(newConfig.debtToken) != address(0)
                && newConfig.collateralToken != newConfig.debtToken,
            UnsupportedPosition()
        );

        // Save the new config and retire the previous remainder before registering the standing order.
        config = newConfig;
        _invalidateActiveOrder();
        composableCoW.create(_orderParams(), true);
    }

    /// @notice Closes the active BUY on a config change and preserves its actual fill totals.
    function _invalidateActiveOrder() internal {
        bytes32 digest = activeOrderDigest;
        if (digest == bytes32(0)) return;

        PartialProgress storage progress = partialProgress[digest];
        bytes memory uid = abi.encodePacked(digest, address(this), progress.validTo);
        progress.closed = true;
        delete activeOrderDigest;
        SETTLEMENT.invalidateOrder(uid);
    }

    /// @notice Finds our first ERC-1271 trade and checks its tokens and expiry.
    /// @param currentConfig Config used for this loan.
    /// @param callbackData Settlement call and remaining loans from the router.
    /// @return trade Trade with the signature and amounts for this loan.
    /// @return digest Signed order hash used by Settlement to track fills.
    function _validateLoanOrder(PositionProtectionConfig memory currentConfig, bytes calldata callbackData)
        internal
        view
        returns (GPv2Trade.Data memory trade, bytes32 digest)
    {
        // The first 32 bytes give the loan count. The settlement call comes next, then the remaining loans.
        uint256 remainingLoans = uint256(bytes32(callbackData[:32]));
        uint256 settlementEnd = callbackData.length - remainingLoans * Loan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlementCall = callbackData[32:settlementEnd];

        // Accept only calls to settle.
        require(bytes4(settlementCall[:4]) == GPv2Settlement.settle.selector, InvalidLoan());

        // Read the tokens and trades and skip the pointer to clearing prices.
        (address[] memory tokens,, GPv2Trade.Data[] memory trades) =
            abi.decode(settlementCall[4:], (address[], uint256, GPv2Trade.Data[]));

        for (uint256 i; i < trades.length; ++i) {
            trade = trades[i];

            // Look for this protector's address in the first 20 bytes of the signature.
            if (trade.signature.length <= 20 || address(bytes20(trade.signature)) != address(this)) continue;

            // Only ERC-1271 asks this protector to check the signature.
            GPv2Order.Data memory order;
            GPv2Signing.Scheme scheme;
            (order.kind, order.partiallyFillable, order.sellTokenBalance, order.buyTokenBalance, scheme) =
                GPv2Trade.extractFlags(trade.flags);
            if (scheme != GPv2Signing.Scheme.Eip1271) continue;

            // Sell the config's collateral token and buy its debt token.
            require(
                tokens[trade.sellTokenIndex] == address(currentConfig.collateralToken)
                    && tokens[trade.buyTokenIndex] == address(currentConfig.debtToken),
                InvalidConfig()
            );

            // The order must expire in the future and no later than any expiry set in the config.
            require(
                trade.validTo > block.timestamp && (currentConfig.expiry == 0 || trade.validTo <= currentConfig.expiry),
                InvalidOrderExpiry()
            );

            require(
                order.partiallyFillable && order.kind == GPv2Order.KIND_BUY && trade.receiver == address(this)
                    && trade.feeAmount == 0 && trade.executedAmount != 0 && trade.executedAmount <= trade.buyAmount,
                InvalidLoan()
            );
            // Hash the signed totals. executedAmount belongs to this fill and is excluded from the digest.
            order.sellToken = OrderToken(address(currentConfig.collateralToken));
            order.buyToken = OrderToken(address(currentConfig.debtToken));
            order.receiver = trade.receiver;
            order.sellAmount = trade.sellAmount;
            order.buyAmount = trade.buyAmount;
            order.validTo = trade.validTo;
            order.appData = trade.appData;
            return (trade, GPv2Order.hash(order, SETTLEMENT.domainSeparator()));
        }
        revert InvalidLoan();
    }

    /// @notice Sells through CoW and returns unsold collateral to the position or wallet.
    /// @param currentConfig Config used for this loan.
    /// @param sellLimit Most collateral the trade can sell.
    /// @param buyAmount Debt tokens due to the protector.
    /// @param callbackData Settlement data to return to the router unchanged.
    /// @return debit Amount withdrawn minus the refund, or zero if the refund covers it.
    function _settleOrder(
        PositionProtectionConfig memory currentConfig,
        uint256 sellLimit,
        uint256 buyAmount,
        bytes memory callbackData
    ) internal returns (uint256) {
        IERC20 collateral = currentConfig.collateralToken;
        uint256 withdrawn = _withdrawCollateral(currentConfig, sellLimit);

        IERC20 debt = currentConfig.debtToken;
        uint256 debtBeforeSwap = _balance(debt, address(this));
        collateral.forceApprove(VAULT_RELAYER, sellLimit);

        // Settlement can use the chosen signature only during this call.
        activePhase = LoanPhase.Settling;
        FLASHLOAN_ROUTER.borrowerCallBack(callbackData);
        activePhase = LoanPhase.InLoan;

        // The swap must add at least the buy amount to the debt token balance.
        require(_balance(debt, address(this)) >= debtBeforeSwap + buyAmount, UnexpectedTokenMovement());

        // The unused allowance is the collateral left to refund.
        uint256 unused = collateral.allowance(address(this), VAULT_RELAYER);
        if (unused == 0) return withdrawn;

        // Clear the relayer's approval before returning the collateral.
        collateral.forceApprove(VAULT_RELAYER, 0);

        uint256 refunded = _refundUnusedCollateral(currentConfig, unused);
        return withdrawn > refunded ? withdrawn - refunded : 0;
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

    /// @notice The trigger starts an order. Only the same unexpired order can continue up to target.
    function _canFill(PositionProtectionConfig memory currentConfig, bytes32 digest, uint256 hf)
        internal
        view
        returns (bool)
    {
        return activeOrderDigest != bytes32(0) && block.timestamp < partialProgress[activeOrderDigest].validTo
            ? digest == activeOrderDigest && hf < currentConfig.targetHF
            : hf <= currentConfig.triggerHF;
    }

    /// @notice Reads the holder's current token balance.
    /// @param token Token to read.
    /// @param holder Account holding the tokens.
    /// @return Current balance in token units.
    function _balance(IERC20 token, address holder) internal view returns (uint256) {
        return token.balanceOf(holder);
    }

    /// @notice Sends unsold collateral back to the position or wallet.
    /// @param currentConfig The config's market and token pair.
    /// @param amount Unsold collateral in base units of the underlying token.
    /// @return refunded Credit to the position or wallet in underlying base units, capped at the unsold amount.
    function _refundUnusedCollateral(PositionProtectionConfig memory currentConfig, uint256 amount)
        internal
        virtual
        returns (uint256 refunded);

    /// @notice Withdraws the sale amount and measures what left the position.
    /// @param currentConfig The config's market and token pair.
    /// @param collateralAmount Withdrawal limit in underlying base units.
    /// @return spent Actual withdrawal in underlying base units, within the borrower's allowance.
    function _withdrawCollateral(PositionProtectionConfig memory currentConfig, uint256 collateralAmount)
        internal
        virtual
        returns (uint256 spent);

    /// @notice Uses the borrowed funds to repay the borrower's existing Aave debt.
    /// @param currentConfig The config's market and debt reserve.
    /// @param principal Borrowed amount to repay, in debt token base units.
    function _repayPositionDebt(PositionProtectionConfig memory currentConfig, uint256 principal) internal virtual;

    /// @notice Reads prices and token decimals from the borrower's market.
    /// @param currentConfig The market and the two tokens to look up.
    /// @return collateralPrice Oracle value of one whole collateral token.
    /// @return debtPrice Value of one whole debt token in the same oracle units.
    /// @return collateralDecimals Decimal places in the collateral token.
    /// @return debtDecimals Decimal places in the debt token.
    function _marketPrices(PositionProtectionConfig memory currentConfig)
        internal
        view
        virtual
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals);

    /// @notice Reads the debt, health factor and collateral available to sell.
    /// @param currentConfig Market and tokens to check.
    /// @return position Sellable collateral is zero unless the pair, health factor and approval allow a sale.
    function _position(PositionProtectionConfig memory currentConfig)
        internal
        view
        virtual
        returns (Position memory position);

    /// @notice Reads what the borrower still owes in this reserve.
    /// @param currentConfig The market and debt reserve to check.
    /// @return Debt still owed in debt token base units.
    function _debtBalance(PositionProtectionConfig memory currentConfig) internal view virtual returns (uint256);

    /// @notice Reads the borrower's health factor in this market.
    /// @param market Pool or Spoke where the borrower holds the position.
    /// @return hf Health factor for the whole account, where 1e18 means 1.
    function _healthFactor(address market) internal view virtual returns (uint256 hf);
}

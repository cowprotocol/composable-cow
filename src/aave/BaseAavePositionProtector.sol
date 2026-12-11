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

/// @notice Shared rules for selling collateral through CoW to repay Aave debt.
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

    /// @notice Sets when the borrower can edit the rule and CoW can fill it.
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

    struct PartialProgress {
        uint256 filled;
        uint256 collateralSpent;
        bool closed;
    }

    struct Fill {
        bytes32 digest;
        bytes uid;
        uint32 validTo;
        uint256 previous;
        uint256 buyTotal;
        uint256 sellTotal;
    }

    /// @notice A replacement registration invalidates every previously quoted partial signature.
    uint256 public registrationGeneration;
    bytes32 public activePartialDigest;
    uint32 private activePartialExpiry;
    mapping(bytes32 digest => PartialProgress) public partialProgress;

    function _retireRegistration() private {
        if (activePartialDigest != bytes32(0)) {
            partialProgress[activePartialDigest].closed = true;
            SETTLEMENT.invalidateOrder(abi.encodePacked(activePartialDigest, address(this), activePartialExpiry));
            delete activePartialDigest;
        }
        ++registrationGeneration;
    }

    function _hasLivePartial() internal view returns (bool) {
        return activePartialDigest != bytes32(0) && block.timestamp < activePartialExpiry;
    }

    /// @notice A quote is valid for one registration and, after its first fill, one digest.
    function partialOrderEligible(bytes32 digest, uint256 generation) external view returns (bool) {
        PositionProtectionConfig memory settings = config;
        if (
            generation != registrationGeneration || !_isProtectionActive(settings.market, settings.expiry)
                || partialProgress[digest].closed
        ) return false;
        if (activePhase == LoanPhase.Settling) return true;
        if (activePhase != LoanPhase.Idle) return false;
        Position memory position = _position(settings);
        if (position.collateralBalance == 0) return false;
        return _hasLivePartial()
            ? digest == activePartialDigest && position.healthFactor < settings.targetHF
            : _isInTriggerRange(position.healthFactor, settings.triggerHF);
    }

    /// @notice Only the borrower can change protection.
    modifier onlyBorrower() {
        require(msg.sender == BORROWER, BorrowerOnly());
        _;
    }

    /// @notice Allow rule changes only between loans.
    modifier whenIdle() {
        require(activePhase == LoanPhase.Idle, InvalidRule());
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
        _retireRegistration();
        delete config;
        composableCoW.remove(composableCoW.hash(_orderParams()));
    }

    /// @inheritdoc IAavePositionProtector
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external
        override
    {
        PositionProtectionConfig memory settings = config;

        // A loan needs a rule that exists and has time left.
        require(_isProtectionActive(settings.market, settings.expiry), InvalidRule());

        // Only the router may borrow this debt token from the configured lender.
        require(
            msg.sender == address(FLASHLOAN_ROUTER) && lender == address(FLASH_LENDER) && activePhase == LoanPhase.Idle
                && token == address(settings.debtToken) && amount != 0,
            InvalidLoan()
        );

        Position memory position = _position(settings);

        // Borrow at most what the position owes in this reserve.
        require(amount <= position.debt, InvalidLoan());

        GPv2Trade.Data memory trade = _validateLoanOrder(settings, callbackData);
        Fill memory fill;
        if (trade.flags & 2 != 0) {
            fill = _preparePartial(settings, trade, position.healthFactor);
        } else {
            require(
                !_hasLivePartial() && _isInTriggerRange(position.healthFactor, settings.triggerHF),
                IneligibleHealthFactor(position.healthFactor)
            );
        }

        // The allowance must cover the most the order can sell.
        require(trade.sellAmount <= position.allowance, InsufficientCollateralAllowance());

        // The reserve must hold enough collateral for that sale.
        require(trade.sellAmount <= position.collateralBalance, UnsupportedPosition());

        activeSignatureHash = keccak256(trade.signature);

        _takeLoan(settings, trade, amount, callbackData);

        // The selected debt must fall even if the health factor improves.
        require(_debtBalance(settings) < position.debt, DebtNotReduced());

        // Check the target after Aave collects its loan.
        uint256 finalHF = _healthFactor(settings.market);
        if (fill.uid.length != 0) {
            _finishPartial(fill, trade.buyAmount, trade.sellAmount, position.healthFactor, finalHF, settings.targetHF);
        } else {
            require(finalHF >= settings.targetHF, TargetHealthFactorMissed(finalHF));
        }

        emit ProtectionUsed(collateralSpent, finalHF);
        delete activePhase;
    }

    function _takeLoan(
        PositionProtectionConfig memory settings,
        GPv2Trade.Data memory trade,
        uint256 amount,
        bytes calldata callbackData
    ) private {
        // Save the starting balances to check after repayment.
        uint256 collateralBefore = _balance(settings.collateralToken, address(this));
        uint256 fundsBefore = _balance(settings.debtToken, address(this));

        // Save what Aave must send back.
        bytes memory data = abi.encode(trade.sellAmount, trade.buyAmount, callbackData, fundsBefore);
        expectedCallbackHash = keccak256(abi.encode(amount, keccak256(data)));

        // Aave calls executeOperation, which clears expectedCallbackHash before using the loan.
        activePhase = LoanPhase.InLoan;
        FLASH_LENDER.flashLoanSimple(address(this), address(settings.debtToken), amount, data, 0);

        // This hash stays set if Aave skips the callback.
        require(expectedCallbackHash == bytes32(0), InvalidLoan());

        // Repayment must leave both starting balances intact and no allowance for Aave.
        require(
            _balance(settings.collateralToken, address(this)) == collateralBefore
                && _balance(settings.debtToken, address(this)) == fundsBefore
                && settings.debtToken.allowance(address(this), address(FLASH_LENDER)) == 0,
            UnexpectedTokenMovement()
        );
    }

    function _preparePartial(PositionProtectionConfig memory settings, GPv2Trade.Data memory trade, uint256 hf)
        private
        view
        returns (Fill memory fill)
    {
        GPv2Order.Data memory order;
        (order.kind, order.partiallyFillable, order.sellTokenBalance, order.buyTokenBalance,) =
            GPv2Trade.extractFlags(trade.flags);
        require(
            order.kind == GPv2Order.KIND_BUY && trade.receiver == address(this) && trade.feeAmount == 0
                && trade.executedAmount != 0 && trade.executedAmount <= trade.buyAmount,
            InvalidLoan()
        );
        order.sellToken = OrderToken(address(settings.collateralToken));
        order.buyToken = OrderToken(address(settings.debtToken));
        order.receiver = trade.receiver;
        order.sellAmount = trade.sellAmount;
        order.buyAmount = trade.buyAmount;
        order.validTo = trade.validTo;
        order.appData = trade.appData;
        fill.digest = GPv2Order.hash(order, SETTLEMENT.domainSeparator());
        fill.uid = abi.encodePacked(fill.digest, address(this), trade.validTo);
        fill.validTo = trade.validTo;
        fill.previous = SETTLEMENT.filledAmount(fill.uid);
        fill.buyTotal = trade.buyAmount;
        fill.sellTotal = trade.sellAmount;
        PartialProgress memory progress = partialProgress[fill.digest];
        require(
            !progress.closed && fill.previous == progress.filled
                && fill.previous <= fill.buyTotal - trade.executedAmount,
            InvalidLoan()
        );
        if (_hasLivePartial()) {
            require(activePartialDigest == fill.digest && hf < settings.targetHF, IneligibleHealthFactor(hf));
        } else {
            require(fill.previous == 0 && _isInTriggerRange(hf, settings.triggerHF), IneligibleHealthFactor(hf));
        }
        trade.sellAmount = Math.min(
            fill.sellTotal - progress.collateralSpent, Math.mulDiv(fill.sellTotal, trade.executedAmount, fill.buyTotal)
        );
        trade.buyAmount = trade.executedAmount;
        require(trade.sellAmount != 0, InsufficientCollateralAllowance());
    }

    function _finishPartial(
        Fill memory fill,
        uint256 piece,
        uint256 sellCap,
        uint256 beforeHF,
        uint256 hf,
        uint256 target
    ) private {
        PartialProgress storage progress = partialProgress[fill.digest];
        uint256 filled = SETTLEMENT.filledAmount(fill.uid);
        require(filled == fill.previous + piece, InvalidLoan());
        require(
            collateralSpent <= sellCap && progress.collateralSpent + collateralSpent <= fill.sellTotal,
            InsufficientCollateralAllowance()
        );
        if (filled == fill.buyTotal) require(hf >= target, TargetHealthFactorMissed(hf));
        else require(hf > beforeHF, IneligibleHealthFactor(hf));
        progress.filled = filled;
        progress.collateralSpent += collateralSpent;
        if (hf >= target) {
            progress.closed = true;
            delete activePartialDigest;
            if (filled < fill.buyTotal) SETTLEMENT.invalidateOrder(fill.uid);
        } else {
            activePartialDigest = fill.digest;
            activePartialExpiry = fill.validTo;
        }
    }

    /// @inheritdoc IAavePositionProtector
    function executeOperation(address asset, uint256 principal, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool accepted)
    {
        PositionProtectionConfig memory settings = config;

        // Accept only Aave's callback for the requested loan.
        require(
            msg.sender == address(FLASH_LENDER) && initiator == address(this) && activePhase == LoanPhase.InLoan
                && asset == address(settings.debtToken)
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
                _marketPrices(settings);
            priceNumerator = collateralPrice * (ConditionalOrdersUtilsLib.MAX_BPS - settings.maxOraclePriceDiscountBps)
                * 10 ** uint256(debtDecimals);
            priceDenominator = debtPrice * 10 ** uint256(collateralDecimals) * ConditionalOrdersUtilsLib.MAX_BPS;
        }

        // Check that the full loan arrived.
        require(_balance(settings.debtToken, address(this)) == originalFunds + principal, UnexpectedTokenMovement());

        // Pay down the borrower's existing debt with the loan.
        _repayPositionDebt(settings, principal);

        // Sell through CoW and return any unsold collateral.
        collateralSpent = _settleOrder(settings, sellLimit, buyAmount, callbackData);

        // Check the oracle price floor against collateral spent after refunds.
        uint256 minimum = Math.mulDiv(collateralSpent, priceNumerator, priceDenominator, Math.Rounding.Up);
        require(buyAmount >= minimum, PriceBelowOracleFloor(buyAmount, minimum));

        // Set aside repayment from this sale alone.
        uint256 available = _balance(settings.debtToken, address(this)) - originalFunds;
        require(available >= flashLoanRepayment, UnexpectedTokenMovement());

        // If the sale brings in more than the loan and fee, send the difference to the borrower.
        if (available > flashLoanRepayment) {
            settings.debtToken.safeTransfer(BORROWER, available - flashLoanRepayment);
        }

        // Aave collects the loan and fee after this callback returns.
        settings.debtToken.forceApprove(address(FLASH_LENDER), flashLoanRepayment);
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
    function isOrderEligible() external view override returns (bool) {
        // The position already passed. Settlement must still check the selected signature.
        if (activePhase == LoanPhase.Settling) return true;

        PositionProtectionConfig memory settings = config;

        // New orders need an active rule and no loan in progress.
        if (activePhase != LoanPhase.Idle || !_isProtectionActive(settings.market, settings.expiry)) return false;

        return _position(settings).collateralBalance != 0;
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
        PositionProtectionConfig memory settings = config;
        if (!_isProtectionActive(settings.market, settings.expiry)) return inputs;

        inputs.config = settings;
        inputs.position = _position(settings);
        inputs.needsProtection = _isInTriggerRange(inputs.position.healthFactor, settings.triggerHF);

        // Skip prices and fees when the adapter reports no collateral to sell.
        if (inputs.position.collateralBalance == 0) return inputs;

        (inputs.collateralOraclePrice, inputs.debtOraclePrice, inputs.collateralDecimals, inputs.debtDecimals) =
            _marketPrices(settings);
        inputs.flashLender = address(FLASH_LENDER);
        inputs.flashLoanFeeBps = FLASH_LENDER.FLASHLOAN_PREMIUM_TOTAL();
    }

    /// @notice The borrower can set a rule before borrowing or approving collateral, and change it later.
    /// @dev Each adapter declares registerProtection in its own interface and applies onlyBorrower and whenIdle at entry.
    /// @param settings Market, tokens and limits chosen in the adapter.
    function _registerProtection(PositionProtectionConfig memory settings) internal {
        require(
            settings.market != address(0) && settings.triggerHF > MIN_HEALTH_FACTOR
                && settings.targetHF > settings.triggerHF
                && settings.maxOraclePriceDiscountBps < ConditionalOrdersUtilsLib.MAX_BPS
                && (settings.expiry == 0 || block.timestamp < settings.expiry),
            InvalidRule()
        );

        require(
            address(settings.collateralToken) != address(0) && address(settings.debtToken) != address(0)
                && settings.collateralToken != settings.debtToken,
            UnsupportedPosition()
        );

        _retireRegistration();
        config = settings;
        composableCoW.create(_orderParams(), true);
    }

    /// @notice Finds our first ERC-1271 trade and checks its tokens and expiry.
    /// @dev Our trades must use the chosen signature. Settlement rejects a second fill of the same full buy order.
    /// @param settings Config used for this loan.
    /// @param callbackData Settlement call and remaining loans from the router.
    /// @return trade Trade with the signature and amounts for this loan.
    function _validateLoanOrder(PositionProtectionConfig memory settings, bytes calldata callbackData)
        internal
        view
        returns (GPv2Trade.Data memory trade)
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
            (,,,, GPv2Signing.Scheme scheme) = GPv2Trade.extractFlags(trade.flags);
            if (scheme != GPv2Signing.Scheme.Eip1271) continue;

            // Sell the rule's collateral token and buy its debt token.
            require(
                tokens[trade.sellTokenIndex] == address(settings.collateralToken)
                    && tokens[trade.buyTokenIndex] == address(settings.debtToken),
                InvalidRule()
            );

            // The order must expire in the future and no later than any expiry set in the config.
            require(
                trade.validTo > block.timestamp && (settings.expiry == 0 || trade.validTo <= settings.expiry),
                InvalidOrderExpiry()
            );

            return trade;
        }
        revert InvalidLoan();
    }

    /// @notice Sells through CoW and returns unsold collateral to the position or wallet.
    /// @param settings Config used for this loan.
    /// @param sellLimit Most collateral the trade can sell.
    /// @param buyAmount Debt tokens due to the protector.
    /// @param callbackData Settlement data to return to the router unchanged.
    /// @return debit Amount withdrawn minus the refund, or zero if the refund covers it.
    function _settleOrder(
        PositionProtectionConfig memory settings,
        uint256 sellLimit,
        uint256 buyAmount,
        bytes memory callbackData
    ) internal returns (uint256) {
        IERC20 collateral = settings.collateralToken;
        uint256 withdrawn = _withdrawCollateral(settings, sellLimit);

        IERC20 debt = settings.debtToken;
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

        uint256 refunded = _refundUnusedCollateral(settings, unused);
        return withdrawn > refunded ? withdrawn - refunded : 0;
    }

    /// @notice Checks that the rule exists and has time left.
    /// @param market Market address, or zero for no rule.
    /// @param expiry When the rule expires, or zero for no expiry.
    /// @return True if the rule exists and has time left.
    function _isProtectionActive(address market, uint32 expiry) internal view returns (bool) {
        return market != address(0) && (expiry == 0 || block.timestamp < expiry);
    }

    /// @notice Returns the parameters for this protector's standing order.
    /// @dev ComposableCoW tracks the protector as owner. The protector tracks the borrower and rule.
    /// @return Handler, zero salt and empty static input.
    function _orderParams() internal view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(HANDLER, bytes32(0), "");
    }

    /// @notice Checks whether the health factor allows a fill.
    /// @param hf Current health factor, with 1 written as 1e18.
    /// @param triggerHF Highest health factor that permits a fill.
    /// @return True at or below the trigger, including positions open to liquidation.
    function _isInTriggerRange(uint256 hf, uint64 triggerHF) internal pure returns (bool) {
        return hf <= triggerHF;
    }

    /// @notice Reads the holder's current token balance.
    /// @param token Token to read.
    /// @param holder Account holding the tokens.
    /// @return Current balance in token units.
    function _balance(IERC20 token, address holder) internal view returns (uint256) {
        return token.balanceOf(holder);
    }

    /// @notice Sends unsold collateral back to the position or wallet.
    /// @param settings The rule's market and token pair.
    /// @param amount Unsold collateral in base units of the underlying token.
    /// @return refunded Credit to the position or wallet in underlying base units, capped at the unsold amount.
    function _refundUnusedCollateral(PositionProtectionConfig memory settings, uint256 amount)
        internal
        virtual
        returns (uint256 refunded);

    /// @notice Withdraws the sale amount and measures what left the position.
    /// @param settings The rule's market and token pair.
    /// @param collateralAmount Withdrawal limit in underlying base units.
    /// @return spent Actual withdrawal in underlying base units, within the borrower's allowance.
    function _withdrawCollateral(PositionProtectionConfig memory settings, uint256 collateralAmount)
        internal
        virtual
        returns (uint256 spent);

    /// @notice Uses the borrowed funds to repay the borrower's existing Aave debt.
    /// @param settings The rule's market and debt reserve.
    /// @param principal Borrowed amount to repay, in debt token base units.
    function _repayPositionDebt(PositionProtectionConfig memory settings, uint256 principal) internal virtual;

    /// @notice Reads prices and token decimals from the borrower's market.
    /// @param settings The market and the two tokens to look up.
    /// @return collateralPrice Oracle value of one whole collateral token.
    /// @return debtPrice Value of one whole debt token in the same oracle units.
    /// @return collateralDecimals Decimal places in the collateral token.
    /// @return debtDecimals Decimal places in the debt token.
    function _marketPrices(PositionProtectionConfig memory settings)
        internal
        view
        virtual
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals);

    /// @notice Reads the debt, health factor and collateral available to sell.
    /// @param settings Market and tokens to check.
    /// @return position Sellable collateral is zero unless the pair, health factor and approval allow a sale.
    function _position(PositionProtectionConfig memory settings)
        internal
        view
        virtual
        returns (Position memory position);

    /// @notice Reads what the borrower still owes in this reserve.
    /// @param settings The market and debt reserve to check.
    /// @return Debt still owed in debt token base units.
    function _debtBalance(PositionProtectionConfig memory settings) internal view virtual returns (uint256);

    /// @notice Reads the borrower's health factor in this market.
    /// @param market Pool or Spoke where the borrower holds the position.
    /// @return hf Health factor for the whole account, where 1e18 means 1.
    function _healthFactor(address market) internal view virtual returns (uint256 hf);
}

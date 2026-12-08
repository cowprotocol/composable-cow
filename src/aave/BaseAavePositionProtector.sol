// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {GPv2Settlement} from "cowprotocol/contracts/GPv2Settlement.sol";

import {IFlashLoanRouter} from "../../lib/flash-loan-router/src/interface/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {ERC1271Forwarder} from "../ERC1271Forwarder.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {ConditionalOrdersUtilsLib} from "../types/ConditionalOrdersUtilsLib.sol";
import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
import {GPv2Signing} from "cowprotocol/contracts/mixins/GPv2Signing.sol";
import {ICowSettlement} from "../../lib/flash-loan-router/src/interface/ICowSettlement.sol";
import {Loan} from "../../lib/flash-loan-router/src/library/Loan.sol";
import {MIN_HEALTH_FACTOR} from "./Constants.sol";
import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";

/// @notice Shares Aave protection rule and settlement logic across markets.
abstract contract BaseAavePositionProtector is ERC1271Forwarder, IAavePositionProtector {
    using SafeERC20 for IERC20;

    /// @notice The account whose debt this protector repays.
    address internal immutable BORROWER;
    /// @notice Aave V3 Pool that lends the debt token and collects the flash-loan repayment.
    IPool internal immutable FLASH_LENDER;
    /// @notice Flash-loan router allowed to start a fill.
    IFlashLoanRouter internal immutable FLASHLOAN_ROUTER;
    /// @notice Conditional order handler used to register and check protection orders.
    IConditionalOrder internal immutable HANDLER;
    /// @notice CoW settlement contract that can verify the order during a fill.
    GPv2Settlement internal immutable SETTLEMENT;
    /// @notice Contract allowed to pull the sell token during CoW settlement.
    address internal immutable VAULT_RELAYER;

    /// @notice Which of the lender callback, CoW signature check and loan completion may run next.
    LoanPhase internal transient activePhase;
    /// @notice Commitment to the principal and callback data sent to the lender. Consumed at callback entry.
    bytes32 internal transient expectedCallbackHash;
    /// @notice Hash of the selected trade's full ERC-1271 signature, including GPv2's 20-byte owner prefix.
    bytes32 internal transient activeSignatureHash;
    /// @notice Collateral spent after refunds, carried from the callback to the post-repayment event.
    uint256 internal transient netCollateralDebit;

    /// @notice Selected market, token pair and borrower policy. A zero market means no registered rule.
    PositionProtectionConfig internal config;

    /// @notice Restricts changes to the borrower whose collateral funds the rule.
    modifier onlyBorrower() {
        require(msg.sender == BORROWER, BorrowerOnly());
        _;
    }

    /// @notice Allows rule changes only when no flash loan is in progress.
    modifier whenIdle() {
        require(activePhase == LoanPhase.Idle, InvalidRule());
        _;
    }

    /// @notice Requires a registered, unexpired rule before a loan can start.
    modifier whenProtectionIsActive() {
        require(_isProtectionActive(), InvalidRule());
        _;
    }

    /// @dev The supplied Settlement must be the one used by the router. Its full-buy and replay checks apply to every trade.
    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        GPv2Settlement settlement_,
        IPool flashLender_,
        IFlashLoanRouter router_,
        address borrower_
    ) ERC1271Forwarder(registry) {
        // Each protector is permanently tied to these protocol contracts and this borrower.
        require(
            address(handler_) != address(0) && address(registry) != address(0) && address(settlement_) != address(0)
                && address(flashLender_) != address(0) && address(router_) != address(0) && borrower_ != address(0),
            InvalidDeployment()
        );

        // Settlement's relayer pulls the collateral sold by the order.
        address vaultRelayer_ = address(settlement_.vaultRelayer());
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
        if (config.market == address(0)) return;

        delete config;
        composableCoW.remove(composableCoW.hash(_orderParams()));
    }

    /// @inheritdoc IAavePositionProtector
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external
        override
        whenProtectionIsActive
    {
        // Only the router can open a loan against the configured lender and debt reserve.
        require(
            msg.sender == address(FLASHLOAN_ROUTER) && lender == address(FLASH_LENDER) && activePhase == LoanPhase.Idle
                && token == address(config.debtToken) && amount != 0,
            InvalidLoan()
        );

        // Check the trade against the borrower's rule while the Aave position still reflects its pre-loan state.
        GPv2Trade.Data memory trade = _validateLoanOrder(callbackData);
        uint256 debtBefore = _validatePosition(amount, trade.sellAmount);
        activeSignatureHash = keccak256(trade.signature);

        // These balances must survive the fill and the lender's collection of repayment.
        uint256 collateralBefore = config.collateralToken.balanceOf(address(this));
        uint256 fundsBefore = config.debtToken.balanceOf(address(this));

        // Commit to the exact principal and data the lender must return.
        bytes memory data = abi.encode(trade.sellAmount, trade.buyAmount, callbackData, fundsBefore);
        expectedCallbackHash = keccak256(abi.encode(amount, keccak256(data)));

        // Open the callback before requesting the loan.
        activePhase = LoanPhase.Borrowing;
        FLASH_LENDER.flashLoanSimple(address(this), token, amount, data, 0);

        // The lender must have returned through our settlement callback.
        require(activePhase == LoanPhase.Repaying, InvalidLoan());

        // A completed loan must preserve prior funds and leave no repayment allowance.
        require(
            config.collateralToken.balanceOf(address(this)) == collateralBefore
                && config.debtToken.balanceOf(address(this)) == fundsBefore
                && config.debtToken.allowance(address(this), lender) == 0,
            UnexpectedTokenMovement()
        );

        // The selected debt must decrease even if the account health factor improved for another reason.
        require(_debtBalance(config) < debtBefore, DebtNotReduced());

        // Check the borrower's target after the lender has collected repayment.
        uint256 finalHF = _healthFactor(config.market);
        require(finalHF >= config.targetHF, TargetHealthFactorMissed(finalHF));

        // Report the net debit and unlock the rule for another fill.
        emit ProtectionUsed(netCollateralDebit, finalHF);
        activePhase = LoanPhase.Idle;
    }

    /// @inheritdoc IAavePositionProtector
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool accepted)
    {
        // Accept only the callback for the exact loan requested by this protector.
        require(
            msg.sender == address(FLASH_LENDER) && initiator == address(this) && activePhase == LoanPhase.Borrowing
                && asset == address(config.debtToken)
                && expectedCallbackHash == keccak256(abi.encode(amount, keccak256(data))),
            InvalidLoan()
        );

        // Consume the callback commitment before making another external call.
        expectedCallbackHash = 0;
        (uint256 sellLimit, uint256 buyAmount, bytes memory callbackData, uint256 originalFunds) =
            abi.decode(data, (uint256, uint256, bytes, uint256));

        // The order must buy enough debt tokens to cover the principal and premium.
        uint256 repayment = amount + premium;
        require(buyAmount >= repayment, InvalidLoan());

        // Snapshot the oracle floor before repayment or settlement changes the position.
        (uint256 priceNumerator, uint256 priceDenominator) = _oraclePriceFloor();

        // Verify the principal arrived before using it to repay the borrower's debt.
        IERC20 debt = config.debtToken;
        require(debt.balanceOf(address(this)) == originalFunds + amount, UnexpectedTokenMovement());

        _repayDebt(config, amount);

        // Apply the oracle floor to the actual collateral debit after refunds.
        netCollateralDebit = _settleOrder(sellLimit, buyAmount, callbackData);
        uint256 minimum = Math.mulDiv(netCollateralDebit, priceNumerator, priceDenominator, Math.Rounding.Up);
        require(buyAmount >= minimum, PriceBelowOracleFloor(buyAmount, minimum));

        // Only surplus from this execution belongs to the borrower. Preserve the earlier balance.
        uint256 available = debt.balanceOf(address(this)) - originalFunds;
        require(available >= repayment, UnexpectedTokenMovement());

        // Return surplus to the borrower before approving the lender for the exact repayment.
        if (available > repayment) {
            debt.safeTransfer(BORROWER, available - repayment);
        }

        debt.forceApprove(address(FLASH_LENDER), repayment);
        return true;
    }

    /// @notice Returns the account whose debt this protector repays.
    /// @return The borrower selected at deployment.
    function borrower() external view returns (address) {
        return BORROWER;
    }

    /// @inheritdoc IAavePositionProtector
    function isOrderEligible() external view override returns (bool) {
        // The position was checked before repayment. Settlement must still present the selected trade's signature.
        if (activePhase == LoanPhase.Settling) return true;

        // A new order needs a live rule and a position with collateral available to sell.
        if (activePhase != LoanPhase.Idle || !_isProtectionActive()) return false;

        return _position(config).collateralBalance != 0;
    }

    /// @inheritdoc IAavePositionProtector
    function registerProtection(PositionProtectionConfig memory settings)
        public
        virtual
        override
        onlyBorrower
        whenIdle
    {
        require(
            settings.triggerHF > MIN_HEALTH_FACTOR && settings.targetHF > settings.triggerHF
                && settings.maxOraclePriceDiscountBps < ConditionalOrdersUtilsLib.MAX_BPS
                && (settings.expiry == 0 || block.timestamp < settings.expiry),
            InvalidRule()
        );
        require(
            address(settings.collateralToken) != address(0) && address(settings.debtToken) != address(0)
                && settings.collateralToken != settings.debtToken,
            UnsupportedPosition()
        );
        config = settings;
        composableCoW.create(_orderParams(), true);
    }

    /// @notice Lets callers preview a CoW order and lets Settlement verify the order selected for a flash loan.
    /// @param digest EIP-712 hash of the order the caller wants to verify.
    /// @param signature Encoded CoW order and its ComposableCoW registration payload.
    /// @return ERC-1271 magic value if ComposableCoW authorizes the order.
    function isValidSignature(bytes32 digest, bytes memory signature) public view override returns (bytes4) {
        // Settlement strips the owner prefix before calling ERC-1271. Rebuild it to match the selected trade.
        if (msg.sender == address(SETTLEMENT)) {
            require(
                activePhase == LoanPhase.Settling
                    && keccak256(abi.encodePacked(address(this), signature)) == activeSignatureHash,
                InvalidLoan()
            );
        } else {
            // The orderbook and other callers may preview an order while the protector is idle.
            require(activePhase == LoanPhase.Idle, InvalidLoan());
        }

        // Bind the signed bytes to the actual trade digest and check the registered handler and any swap guard.
        return super.isValidSignature(digest, signature);
    }

    /// @inheritdoc IAavePositionProtector
    function quoteInputs() public view virtual override returns (PositionQuoteData memory inputs) {
        if (!_isProtectionActive()) return inputs;

        inputs.active = true;
        inputs.config = config;
        inputs.position = _position(config);
        inputs.isTriggered = inputs.position.healthFactor <= config.triggerHF;
        if (inputs.position.collateralBalance == 0) return inputs;

        inputs.canQuote = true;
        inputs.flashLender = address(FLASH_LENDER);
        (inputs.collateralOraclePrice, inputs.debtOraclePrice, inputs.collateralDecimals, inputs.debtDecimals) =
            _marketPrices(config);
        inputs.flashLoanFeeBps = FLASH_LENDER.FLASHLOAN_PREMIUM_TOTAL();
    }

    /// @notice Finds the first ERC-1271 trade for this protector and checks its tokens and expiry against the rule.
    /// @dev Settlement must process every trade. A different signature fails ERC-1271 and a repeated full buy overfills.
    /// @param callbackData Router payload containing the settlement call and any remaining loans.
    /// @return trade Batch entry whose signature and amounts will be used for this loan.
    function _validateLoanOrder(bytes calldata callbackData) private view returns (GPv2Trade.Data memory trade) {
        (address[] memory tokens, GPv2Trade.Data[] memory trades) = _settlementTrades(callbackData);
        for (uint256 i; i < trades.length; ++i) {
            trade = trades[i];

            // Contract signatures start with their verifier address.
            if (trade.signature.length <= 20 || address(bytes20(trade.signature)) != address(this)) continue;

            // Other signing schemes do not call this protector for authorization.
            (,,,, GPv2Signing.Scheme scheme) = GPv2Trade.extractFlags(trade.flags);
            if (scheme != GPv2Signing.Scheme.Eip1271) continue;

            // GPv2 trade token indexes refer to the settlement's token list.
            require(
                tokens[trade.sellTokenIndex] == address(config.collateralToken)
                    && tokens[trade.buyTokenIndex] == address(config.debtToken),
                InvalidRule()
            );

            // The order must be executable now and expire within the rule's lifetime.
            require(
                trade.validTo > block.timestamp && (config.expiry == 0 || trade.validTo <= config.expiry),
                InvalidOrderExpiry()
            );

            return trade;
        }
        revert InvalidLoan();
    }

    /// @notice Checks that this position can fund the requested loan and collateral sale.
    /// @param principal Debt tokens to borrow and repay on the borrower's behalf.
    /// @param sellLimit Maximum collateral the order may spend.
    /// @return Outstanding debt before the loan, used to check that repayment reduced it.
    function _validatePosition(uint256 principal, uint256 sellLimit) private view returns (uint256) {
        Position memory position = _position(config);

        // Unsupported positions report zero debt. The router must request a positive principal.
        require(principal <= position.debt, InvalidLoan());

        // The borrower must have approved the maximum sale.
        require(sellLimit <= position.allowance, InsufficientCollateralAllowance());

        // A healthy or already liquidatable position is outside the protection interval.
        require(
            _isInTriggerRange(position.healthFactor, config.triggerHF), IneligibleHealthFactor(position.healthFactor)
        );

        // The selected reserve must contain enough collateral for the sale.
        require(sellLimit <= position.collateralBalance, UnsupportedPosition());

        return position.debt;
    }

    /// @notice Withdraws collateral, opens the signature window and refunds any unsold collateral.
    /// @param sellLimit Maximum collateral authorized for the trade.
    /// @param buyAmount Debt tokens the protector must receive.
    /// @param callbackData Original settlement payload returned to the router.
    /// @return debit Measured collateral debit less the credit or wallet refund.
    function _settleOrder(uint256 sellLimit, uint256 buyAmount, bytes memory callbackData)
        internal
        returns (uint256 debit)
    {
        IERC20 collateral = config.collateralToken;
        uint256 withdrawn = _withdrawCollateral(config, sellLimit);

        _fillOrder(sellLimit, buyAmount, callbackData);

        // The relayer's remaining approval is the part of the sale limit it did not spend.
        uint256 unused = collateral.allowance(address(this), VAULT_RELAYER);
        if (unused == 0) return withdrawn;

        // Revoke the remaining approval before restoring the unsold collateral.
        collateral.forceApprove(VAULT_RELAYER, 0);
        uint256 restored = _restoreCollateral(config, unused);
        return withdrawn > restored ? withdrawn - restored : 0;
    }

    /// @notice Lets the router settle the selected trade and checks that the debt tokens arrived.
    /// @param sellLimit Maximum collateral the relayer may pull.
    /// @param buyAmount Minimum increase in the protector's debt-token balance.
    /// @param callbackData Original settlement payload returned to the router.
    function _fillOrder(uint256 sellLimit, uint256 buyAmount, bytes memory callbackData) private {
        IERC20 debt = config.debtToken;
        uint256 balanceBefore = debt.balanceOf(address(this));
        config.collateralToken.forceApprove(VAULT_RELAYER, sellLimit);

        // Only this callback may use the selected signature.
        activePhase = LoanPhase.Settling;
        FLASHLOAN_ROUTER.borrowerCallBack(callbackData);
        activePhase = LoanPhase.Repaying;

        // Verify delivery against the balance before the swap so earlier funds cannot cover a short payment.
        require(debt.balanceOf(address(this)) >= balanceBefore + buyAmount, UnexpectedTokenMovement());
    }

    /// @notice Converts the oracle price and allowed discount into a debt-to-collateral exchange rate.
    /// @return numerator Numerator of the minimum debt base units per collateral base unit.
    /// @return denominator Denominator of that rate.
    function _oraclePriceFloor() internal view returns (uint256 numerator, uint256 denominator) {
        (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals) =
            _marketPrices(config);
        uint256 bps = ConditionalOrdersUtilsLib.MAX_BPS;
        // Express the floor as debt base units per collateral base unit.
        numerator = collateralPrice * (bps - config.maxOraclePriceDiscountBps) * 10 ** uint256(debtDecimals);
        denominator = debtPrice * 10 ** uint256(collateralDecimals) * bps;
    }

    /// @notice Checks whether the borrower has registered a rule that has not expired.
    /// @return True while a registered rule is within its lifetime.
    function _isProtectionActive() internal view returns (bool) {
        return config.market != address(0) && (config.expiry == 0 || block.timestamp < config.expiry);
    }

    /// @notice Identifies this protector's single standing order when registering or cancelling it.
    /// @dev ComposableCoW records the calling protector as owner. The borrower and editable rule live on the protector.
    /// @return The handler with zero salt and empty static input, since each protector registers one rule.
    function _orderParams() internal view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(HANDLER, bytes32(0), "");
    }

    /// @notice Checks the interval above liquidation and at or below the configured trigger.
    /// @param hf Current health factor, scaled by 1e18.
    /// @param triggerHF Inclusive upper threshold on the same scale.
    /// @return True when protection may execute at this health factor.
    function _isInTriggerRange(uint256 hf, uint64 triggerHF) internal pure returns (bool) {
        return hf > MIN_HEALTH_FACTOR && hf <= triggerHF;
    }

    /// @notice Reads the trades from the settlement call packed between the router's loan count and remaining loans.
    /// @param callbackData Payload passed by the flash-loan router.
    /// @return tokens Token addresses referenced by trade indexes.
    /// @return trades The batch of trades submitted to CoW Settlement.
    function _settlementTrades(bytes calldata callbackData)
        private
        pure
        returns (address[] memory tokens, GPv2Trade.Data[] memory trades)
    {
        uint256 remainingLoans = uint256(bytes32(callbackData[:32]));
        uint256 settlementEnd = callbackData.length - remainingLoans * Loan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlementCall = callbackData[32:settlementEnd];

        // The callback must contain a call to settle.
        require(bytes4(settlementCall[:4]) == ICowSettlement.settle.selector, InvalidLoan());

        // Skip the offset to clearing prices. Only the tokens and trades are needed before borrowing.
        (tokens,, trades) = abi.decode(settlementCall[4:], (address[], uint256, GPv2Trade.Data[]));
    }

    /// @notice Restores unused collateral and returns the measured position credit or wallet refund, bounded by the unused amount.
    /// @param settings Market and token pair for the current rule.
    /// @param amount Unsold collateral in underlying base units.
    /// @return restored Credit to the position or borrower wallet in underlying base units.
    function _restoreCollateral(PositionProtectionConfig storage settings, uint256 amount)
        internal
        virtual
        returns (uint256 restored);

    /// @notice Withdraws the maximum sale amount and returns the actual debit to the borrower's collateral.
    /// @param settings Market and token pair for the current rule.
    /// @param collateralAmount Maximum sale in underlying base units.
    /// @return spent Measured debit in underlying base units, bounded by the live Aave withdrawal permission.
    function _withdrawCollateral(PositionProtectionConfig storage settings, uint256 collateralAmount)
        internal
        virtual
        returns (uint256 spent);

    /// @notice Repays debt for the borrower and clears the approval used for repayment.
    /// @param settings Market and debt reserve for the current rule.
    /// @param repayment Debt token base units to repay on behalf of the borrower.
    function _repayDebt(PositionProtectionConfig storage settings, uint256 repayment) internal virtual;

    /// @notice Reads oracle prices and decimals from the market holding the position.
    /// @param settings Market and selected token pair.
    /// @return collateralPrice Price of one whole collateral token in oracle units.
    /// @return debtPrice Price of one whole debt token in the same oracle units.
    /// @return collateralDecimals Collateral token decimals.
    /// @return debtDecimals Debt token decimals.
    function _marketPrices(PositionProtectionConfig storage settings)
        internal
        view
        virtual
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals);

    /// @notice Reads position eligibility and, for quotes, the collateral balance and rounding bound.
    /// @param settings Market and selected token pair.
    /// @return position Snapshot with a positive collateral balance only when the pair, health factor and permission allow a sale.
    function _position(PositionProtectionConfig storage settings)
        internal
        view
        virtual
        returns (Position memory position);

    /// @notice Reads the borrower's outstanding debt in the selected reserve.
    /// @param settings Market and selected debt reserve.
    /// @return Debt outstanding in debt token base units.
    function _debtBalance(PositionProtectionConfig storage settings) internal view virtual returns (uint256);

    /// @notice Reads the account health factor from the selected market.
    /// @param market Pool or Spoke holding the position.
    /// @return hf Whole-account health factor scaled by 1e18.
    function _healthFactor(address market) internal view virtual returns (uint256 hf);
}

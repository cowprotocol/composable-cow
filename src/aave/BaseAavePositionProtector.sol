// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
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
    LoanPhase internal transient phase;
    /// @notice Commitment to the principal and callback data sent to the lender. Consumed at callback entry.
    bytes32 internal transient expectedCallbackHash;
    /// @notice EIP-712 digest CoW Settlement may verify while the router executes the trade.
    bytes32 internal transient activeOrderDigest;
    /// @notice Collateral spent after refunds, carried from the callback to the post-repayment event.
    uint256 internal transient netCollateralDebit;

    /// @notice Selected market, token pair and borrower policy. A zero market means no registered rule.
    PositionProtectionConfig internal config;

    /// @notice Restricts changes to the borrower whose collateral funds the rule.
    modifier onlyBorrower() {
        require(msg.sender == BORROWER, BorrowerOnly());
        _;
    }

    /// @notice Keeps the rule fixed until the lender has collected repayment.
    modifier whenIdle() {
        require(phase == LoanPhase.Idle, InvalidRule());
        _;
    }

    /// @notice Allows cancellation of a registered rule, including after expiry.
    modifier whenProtectionIsRegistered() {
        require(config.market != address(0), InvalidRule());
        _;
    }

    /// @notice Requires a registered, unexpired rule before a loan can start.
    modifier whenProtectionIsActive() {
        require(_isProtectionActive(), InvalidRule());
        _;
    }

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
    function cancel() external override onlyBorrower whenIdle whenProtectionIsRegistered {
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
            msg.sender == address(FLASHLOAN_ROUTER) && lender == address(FLASH_LENDER) && phase == LoanPhase.Idle
                && token == address(config.debtToken) && amount != 0,
            InvalidLoan()
        );

        // Verify the order and record the balances that must survive this loan.
        (ValidatedOrder memory terms, uint256 debtBefore) = _validateLoanOrder(callbackData, amount);
        uint256 collateralBefore = config.collateralToken.balanceOf(address(this));
        uint256 fundsBefore = config.debtToken.balanceOf(address(this));

        // Bind the callback to this request before handing control to Aave.
        bytes memory data = abi.encode(terms, callbackData, fundsBefore);
        expectedCallbackHash = keccak256(abi.encode(amount, keccak256(data)));
        phase = LoanPhase.Borrowing;
        FLASH_LENDER.flashLoanSimple(address(this), token, amount, data, 0);

        // The lender must have returned through our settlement callback.
        require(phase == LoanPhase.Repaying, InvalidLoan());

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
        netCollateralDebit = 0;
        phase = LoanPhase.Idle;
    }

    /// @inheritdoc IAavePositionProtector
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool accepted)
    {
        // Accept only the callback for the exact loan requested by this protector.
        require(
            msg.sender == address(FLASH_LENDER) && initiator == address(this) && phase == LoanPhase.Borrowing
                && asset == address(config.debtToken)
                && expectedCallbackHash == keccak256(abi.encode(amount, keccak256(data))),
            InvalidLoan()
        );

        // Consume the callback commitment before making another external call.
        expectedCallbackHash = 0;
        (ValidatedOrder memory terms, bytes memory callbackData, uint256 originalFunds) =
            abi.decode(data, (ValidatedOrder, bytes, uint256));

        // The order must buy enough debt tokens to cover the principal and premium.
        uint256 repayment = amount + premium;
        require(terms.buyAmount >= repayment, InvalidLoan());

        // Snapshot the oracle floor before repayment or settlement changes the position.
        (uint256 priceNumerator, uint256 priceDenominator) = _oraclePriceFloor();

        // Verify the principal arrived before using it to repay the borrower's debt.
        IERC20 debt = config.debtToken;
        require(debt.balanceOf(address(this)) == originalFunds + amount, UnexpectedTokenMovement());

        _repayDebt(config, amount);

        // Apply the oracle floor to the actual collateral debit after refunds.
        netCollateralDebit = _settleOrder(terms, callbackData);
        uint256 minimum = Math.mulDiv(netCollateralDebit, priceNumerator, priceDenominator, Math.Rounding.Up);
        require(terms.buyAmount >= minimum, PriceBelowOracleFloor(terms.buyAmount, minimum));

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
        // The position was checked before repayment. Settlement must still present the exact order digest.
        if (phase == LoanPhase.Settling) return true;

        // A new order needs a live rule and a position with collateral available to sell.
        if (phase != LoanPhase.Idle || !_isProtectionActive()) return false;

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

    /// @notice Answers ERC-1271 signature checks for the protector, which owns the CoW order.
    /// @dev Settlement can spend only during the router callback for this exact digest. Other callers can preview
    /// the signature through ComposableCoW, which checks registration and asks the handler to rebuild the order.
    /// @param digest CoW order digest presented for verification.
    /// @param signature Encoded order and the registry payload that authorizes it.
    /// @return ERC-1271 magic value for an authorized order.
    function isValidSignature(bytes32 digest, bytes memory signature) public view override returns (bytes4) {
        if (phase == LoanPhase.Settling) {
            require(activeOrderDigest == digest, InvalidLoan());
        } else {
            require(msg.sender != address(SETTLEMENT), InvalidLoan());
        }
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

    /// @notice Authenticates the unfilled order and checks its sale against the current Aave position.
    /// @param callbackData Router payload containing the settlement trades.
    /// @param amount Flash-loan principal in debt token base units.
    /// @return terms Sale limit, required proceeds and UID for this fill.
    /// @return debtBefore Selected debt before repayment, used to check that it decreased.
    function _validateLoanOrder(bytes calldata callbackData, uint256 amount)
        internal
        view
        returns (ValidatedOrder memory terms, uint256 debtBefore)
    {
        bytes memory signature = _protectorSignature(callbackData);
        GPv2Order.Data memory order = abi.decode(signature, (GPv2Order.Data));
        bytes32 digest = GPv2Order.hash(order, composableCoW.domainSeparator());

        // The UID binds this digest to this protector and the order expiry. Reject an earlier fill.
        bytes memory uid = new bytes(GPv2Order.UID_LENGTH);
        GPv2Order.packOrderUidParams(uid, digest, address(this), order.validTo);
        require(SETTLEMENT.filledAmount(uid) == 0, InvalidLoan());

        // Only the borrower's selected collateral and debt assets may be traded.
        require(
            address(order.sellToken) == address(config.collateralToken)
                && address(order.buyToken) == address(config.debtToken),
            InvalidRule()
        );

        // The order must still be executable and must expire within the rule's lifetime.
        require(
            order.validTo > block.timestamp && (config.expiry == 0 || order.validTo <= config.expiry),
            InvalidOrderExpiry()
        );

        // Read the borrower's position before repayment can change eligibility.
        Position memory position = _position(config);
        debtBefore = position.debt;

        // A positive principal must fit the outstanding debt. Unsupported positions report zero debt.
        require(amount <= debtBefore, InvalidLoan());

        // Respect the borrower's current Aave withdrawal permission.
        require(order.sellAmount <= position.allowance, InsufficientCollateralAllowance());

        // A healthy or already liquidatable position is outside the protection interval.
        require(
            _isInTriggerRange(position.healthFactor, config.triggerHF), IneligibleHealthFactor(position.healthFactor)
        );

        // The selected reserve must contain enough collateral for the quoted sale.
        require(order.sellAmount <= position.collateralBalance, UnsupportedPosition());

        // Authenticate the full order against the registered handler before passing its terms to the lender.
        super.isValidSignature(digest, signature);

        terms = ValidatedOrder(order.sellAmount, order.buyAmount, uid);
    }

    /// @notice Withdraws collateral, opens the signature window and refunds any unsold collateral.
    /// @param terms Order authenticated before the loan.
    /// @param callbackData Original settlement payload returned to the router.
    /// @return debit Measured collateral debit less the credit or wallet refund.
    function _settleOrder(ValidatedOrder memory terms, bytes memory callbackData) internal returns (uint256 debit) {
        IERC20 collateral = config.collateralToken;
        uint256 withdrawn = _withdrawCollateral(config, terms.sellLimit);

        uint256 debtBeforeSwap = config.debtToken.balanceOf(address(this));
        collateral.forceApprove(VAULT_RELAYER, terms.sellLimit);
        activeOrderDigest = bytes32(terms.uid);

        // Open the signature window only while the router settles this order.
        phase = LoanPhase.Settling;
        FLASHLOAN_ROUTER.borrowerCallBack(callbackData);
        phase = LoanPhase.Repaying;

        activeOrderDigest = bytes32(0);

        // Settlement must record a full fill for the same order UID.
        require(SETTLEMENT.filledAmount(terms.uid) == terms.buyAmount, InvalidLoan());

        // Verify that the proceeds actually arrived.
        require(
            config.debtToken.balanceOf(address(this)) >= debtBeforeSwap + terms.buyAmount, UnexpectedTokenMovement()
        );

        // The allowance left after the sale equals the unsold collateral.
        uint256 unused = collateral.allowance(address(this), VAULT_RELAYER);
        if (unused == 0) {
            return withdrawn;
        }

        // Revoke the remaining approval before refunding the unsold tokens.
        collateral.forceApprove(VAULT_RELAYER, 0);
        uint256 refunded = _refundUnusedCollateral(config, unused);
        return withdrawn > refunded ? withdrawn - refunded : 0;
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

    /// @notice Builds the registry key shared by registration and cancellation. The registry keys it by owner separately.
    /// @return Fixed handler, zero salt and empty static input for this protector.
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

    /// @dev Router data contains the loan count, the settlement call and the remaining loans.
    /// Exactly one ERC-1271 trade must carry this Protector's signature.
    /// @notice Extracts the single ERC-1271 trade signature addressed to this protector.
    /// @param callbackData Router payload containing the settlement call and any remaining loans.
    /// @return signature Encoded CoW order and registry payload without the verifier address.
    function _protectorSignature(bytes calldata callbackData) internal view returns (bytes memory signature) {
        uint256 remainingLoans = uint256(bytes32(callbackData[:32]));
        uint256 settlementEnd = callbackData.length - remainingLoans * Loan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlementCall = callbackData[32:settlementEnd];
        require(bytes4(settlementCall[:4]) == ICowSettlement.settle.selector, InvalidLoan());

        (,, GPv2Trade.Data[] memory trades) = abi.decode(settlementCall[4:], (uint256, uint256, GPv2Trade.Data[]));
        for (uint256 i; i < trades.length; ++i) {
            GPv2Trade.Data memory trade = trades[i];
            bytes memory encoded = trade.signature;
            if (encoded.length <= 20 || address(bytes20(encoded)) != address(this)) continue;
            (,,,, GPv2Signing.Scheme scheme) = GPv2Trade.extractFlags(trade.flags);
            if (scheme != GPv2Signing.Scheme.Eip1271) continue;
            require(signature.length == 0, InvalidLoan());

            // GPv2 prefixes each EIP-1271 signature with its 20-byte verifier address.
            signature = new bytes(encoded.length - 20);
            assembly ("memory-safe") {
                mcopy(add(signature, 32), add(encoded, 52), mload(signature))
            }
        }
        require(signature.length != 0, InvalidLoan());
    }

    /// @notice Refunds unsold collateral and returns the measured position credit or wallet refund, bounded by the unused amount.
    /// @param settings Market and token pair for the current rule.
    /// @param amount Unsold collateral in underlying base units.
    /// @return refunded Credit to the position or borrower wallet in underlying base units.
    function _refundUnusedCollateral(PositionProtectionConfig storage settings, uint256 amount)
        internal
        virtual
        returns (uint256 refunded);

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

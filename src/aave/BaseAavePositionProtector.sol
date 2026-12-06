// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {ReserveConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";
import {DataTypes} from "aave-v3-origin/contracts/protocol/libraries/types/DataTypes.sol";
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
import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";

/// @notice Shares Aave protection rule and settlement logic across markets.
abstract contract BaseAavePositionProtector is ERC1271Forwarder, IAavePositionProtector {
    using SafeERC20 for IERC20;
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;

    /// @notice The stage of the flash loan. Only Settling lets CoW verify a fill.
    enum LoanPhase {
        /// @notice No loan is in progress.
        Idle,
        /// @notice The Protector is waiting for the lender callback.
        Borrowing,
        /// @notice CoW can verify the order authorized for this loan.
        Settling,
        /// @notice The lender can collect repayment.
        Repaying
    }

    /// @notice Terms authenticated against the registered conditional order before borrowing.
    struct OrderTerms {
        /// @notice Maximum collateral the order may sell, in collateral base units.
        uint256 sellLimit;
        /// @notice Debt tokens the order must buy, in debt token base units.
        uint256 buyAmount;
        /// @notice CoW order UID used to check the fill in Settlement.
        bytes uid;
    }

    /// @notice The balances and Aave settings used to check and quote a position.
    struct Position {
        /// @notice Outstanding balance of the selected debt, in debt token base units.
        uint256 debt;
        /// @notice Collateral factor after withdrawal, in basis points.
        uint16 collateralFactorBps;
        /// @notice Collateral the borrower has approved, in collateral base units.
        uint256 allowance;
        /// @notice Whole-position health factor, scaled by 1e18.
        uint256 healthFactor;
        /// @notice Available selected collateral, in collateral base units.
        uint256 collateralBalance;
        /// @notice Additional collateral base units reserved for rounding.
        uint256 collateralDebitBuffer;
    }

    /// @notice Liquidation boundary for health factors scaled by 1e18.
    uint256 internal constant MIN_HEALTH_FACTOR = 1e18;

    /// @notice The account whose debt this protector repays.
    address public immutable borrower;
    /// @notice Aave V3 Pool that lends the debt token and collects the flash-loan repayment.
    IPool internal immutable flashLender;
    /// @notice Flash-loan router allowed to start a fill.
    IFlashLoanRouter internal immutable router;
    /// @notice Conditional order handler used to register and check protection orders.
    IConditionalOrder internal immutable handler;
    /// @notice CoW settlement contract that can verify the order during a fill.
    GPv2Settlement internal immutable settlement;
    /// @notice Contract allowed to pull the sell token during CoW settlement.
    address internal immutable vaultRelayer;
    /// @notice Registry hash of the fixed handler, salt and static input for this Protector.
    bytes32 internal immutable orderParamsHash;

    LoanPhase internal transient phase;
    bytes32 internal transient expectedCallbackHash;
    bytes32 internal transient activeOrderDigest;
    bytes32 internal transient activeQuoteHash;
    uint256 internal transient netCollateralDebit;

    PositionProtectionConfig internal config;
    uint192 internal collateralCap;
    uint32 internal ruleExpiry;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        IPool flashLender_,
        IFlashLoanRouter router_,
        address borrower_
    ) ERC1271Forwarder(registry) {
        require(
            address(handler_).code.length != 0 && address(registry).code.length != 0
                && address(flashLender_).code.length != 0 && address(router_).code.length != 0 && borrower_ != address(0),
            InvalidDeployment()
        );

        GPv2Settlement settlement_ = GPv2Settlement(payable(address(router_.settlementContract())));
        require(address(settlement_).code.length != 0, InvalidDeployment());

        address vaultRelayer_ = address(settlement_.vaultRelayer());
        require(vaultRelayer_.code.length != 0, InvalidDeployment());

        require(registry.domainSeparator() == settlement_.domainSeparator(), InvalidDeployment());

        handler = handler_;
        borrower = borrower_;
        flashLender = flashLender_;
        router = router_;
        settlement = settlement_;
        vaultRelayer = vaultRelayer_;
        orderParamsHash = registry.hash(_orderParams());
    }

    /// @inheritdoc IAavePositionProtector
    function cancel() external override {
        require(msg.sender == borrower, BorrowerOnly());
        require(phase == LoanPhase.Idle && config.market != address(0), InvalidRule());
        _removeProtection();
    }

    /// @inheritdoc IAavePositionProtector
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external
        override
    {
        require(
            msg.sender == address(router) && lender == address(flashLender) && phase == LoanPhase.Idle, InvalidLoan()
        );
        require(_isActive(), InvalidRule());
        require(token == address(config.debtToken) && amount != 0, InvalidLoan());
        (OrderTerms memory terms, uint256 debtBefore) = _validateLoanOrder(callbackData, amount);
        uint256 collateralBefore = config.collateralToken.balanceOf(address(this));
        uint256 fundsBefore = config.debtToken.balanceOf(address(this));
        bytes memory data = abi.encode(terms, callbackData, fundsBefore);
        expectedCallbackHash = keccak256(abi.encode(amount, keccak256(data)));
        phase = LoanPhase.Borrowing;
        flashLender.flashLoanSimple(address(this), token, amount, data, 0);

        require(phase == LoanPhase.Repaying, InvalidLoan());
        require(
            config.collateralToken.balanceOf(address(this)) == collateralBefore
                && config.debtToken.balanceOf(address(this)) == fundsBefore
                && config.debtToken.allowance(address(this), lender) == 0,
            UnexpectedTokenMovement()
        );
        require(_debtBalance(config) < debtBefore, DebtNotReduced());
        uint256 finalHF = _healthFactor(config);
        require(finalHF >= config.targetHF, TargetHealthFactorMissed(finalHF));
        _removeProtection();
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
        require(
            msg.sender == address(flashLender) && initiator == address(this) && phase == LoanPhase.Borrowing
                && asset == address(config.debtToken)
                && expectedCallbackHash == keccak256(abi.encode(amount, keccak256(data))),
            InvalidLoan()
        );
        expectedCallbackHash = 0;
        (OrderTerms memory terms, bytes memory callbackData, uint256 originalFunds) =
            abi.decode(data, (OrderTerms, bytes, uint256));
        uint256 repayment = amount + premium;
        require(terms.buyAmount >= repayment, InvalidLoan());
        (uint256 priceNumerator, uint256 priceDenominator) = _oraclePriceFloor();

        IERC20 debt = config.debtToken;
        require(debt.balanceOf(address(this)) == originalFunds + amount, UnexpectedTokenMovement());
        _repayDebt(config, amount);

        netCollateralDebit = _settleOrder(terms, callbackData);
        uint256 minimum = Math.mulDiv(netCollateralDebit, priceNumerator, priceDenominator, Math.Rounding.Up);
        require(terms.buyAmount >= minimum, PriceBelowOracleFloor(terms.buyAmount, minimum));

        // Only surplus from this execution belongs to the borrower. Preserve the earlier balance.
        uint256 available = debt.balanceOf(address(this)) - originalFunds;
        require(available >= repayment, UnexpectedTokenMovement());
        if (available > repayment) debt.safeTransfer(borrower, available - repayment);
        debt.forceApprove(address(flashLender), repayment);
        return true;
    }

    /// @inheritdoc IAavePositionProtector
    function isOrderEligible(uint256 sellLimit, bytes32 quoteHash) external view override returns (bool) {
        if (sellLimit == 0 || sellLimit > collateralCap) return false;
        // Repayment can raise HF before CoW verifies the order. Only the quote authenticated before repayment can pass now.
        if (phase == LoanPhase.Settling) {
            return activeQuoteHash == quoteHash;
        }
        if (!_isActive()) return false;
        uint256 hf = _healthFactor(config);
        return _isInTriggerRange(hf, config.triggerHF);
    }

    /// @notice Allows settlement to verify only the order authorized for the active loan.
    /// @param digest CoW order digest presented for verification.
    /// @param signature Encoded order and the registry payload that authorizes it.
    /// @return ERC-1271 magic value for an authorized order.
    function isValidSignature(bytes32 digest, bytes memory signature) public view override returns (bytes4) {
        if (msg.sender == address(settlement)) {
            require(phase == LoanPhase.Settling && activeOrderDigest == digest, InvalidLoan());
        }
        return super.isValidSignature(digest, signature);
    }

    /// @notice Saves the current settings and enables this Protector's standing order.
    /// @param settings Market, selected reserves and health factor thresholds.
    /// @param cap Maximum collateral debit in token base units.
    /// @param expiry Unix expiry timestamp, or zero to keep the rule active until filled or cancelled.
    function _registerProtection(PositionProtectionConfig memory settings, uint192 cap, uint32 expiry) internal {
        require(msg.sender == borrower, BorrowerOnly());
        require(phase == LoanPhase.Idle, InvalidRule());
        if (config.market != address(0)) {
            require(ruleExpiry != 0 && block.timestamp >= ruleExpiry, InvalidRule());
            _removeProtection();
        }
        require(
            settings.triggerHF > MIN_HEALTH_FACTOR && settings.targetHF > settings.triggerHF
                && settings.maxOraclePriceDiscountBps < ConditionalOrdersUtilsLib.MAX_BPS && cap != 0
                && (expiry == 0 || block.timestamp < expiry),
            InvalidRule()
        );
        collateralCap = cap;
        ruleExpiry = expiry;
        config = settings;
        require(_position(config, false).debt != 0, UnsupportedPosition());

        composableCoW.create(_orderParams(), true);
    }

    function _validateLoanOrder(bytes calldata callbackData, uint256 amount)
        internal
        returns (OrderTerms memory terms, uint256 debtBefore)
    {
        bytes memory signature = _protectorSignature(callbackData);
        (GPv2Order.Data memory order, ComposableCoW.PayloadStruct memory payload) =
            abi.decode(signature, (GPv2Order.Data, ComposableCoW.PayloadStruct));
        bytes32 digest = GPv2Order.hash(order, composableCoW.domainSeparator());
        require(super.isValidSignature(digest, signature) == this.isValidSignature.selector, InvalidLoan());
        bytes memory uid = new bytes(GPv2Order.UID_LENGTH);
        GPv2Order.packOrderUidParams(uid, digest, address(this), order.validTo);
        require(settlement.filledAmount(uid) == 0, InvalidLoan());
        require(
            address(order.sellToken) == address(config.collateralToken)
                && address(order.buyToken) == address(config.debtToken),
            InvalidRule()
        );
        require(
            order.validTo > block.timestamp && (ruleExpiry == 0 || order.validTo <= ruleExpiry), InvalidOrderExpiry()
        );
        require(order.sellAmount != 0 && order.sellAmount <= collateralCap, InvalidRule());
        Position memory position = _position(config, true);
        debtBefore = position.debt;
        uint256 hf = position.healthFactor;
        require(debtBefore != 0, UnsupportedPosition());
        require(amount <= debtBefore, InvalidLoan());
        require(order.sellAmount <= position.allowance, InsufficientCollateralAllowance());
        require(_isInTriggerRange(hf, config.triggerHF), IneligibleHealthFactor(hf));
        require(order.sellAmount <= position.collateralBalance, UnsupportedPosition());
        activeQuoteHash = keccak256(payload.offchainInput);
        terms = OrderTerms(order.sellAmount, order.buyAmount, uid);
    }

    function _settleOrder(OrderTerms memory terms, bytes memory callbackData) internal returns (uint256 debit) {
        IERC20 collateral = config.collateralToken;
        uint256 withdrawn = _withdrawCollateral(config, terms.sellLimit);
        require(withdrawn <= collateralCap, CollateralCapExceeded());

        uint256 debtBeforeSwap = config.debtToken.balanceOf(address(this));
        activeOrderDigest = bytes32(terms.uid);
        phase = LoanPhase.Settling;
        collateral.forceApprove(vaultRelayer, terms.sellLimit);
        router.borrowerCallBack(callbackData);
        phase = LoanPhase.Repaying;
        activeOrderDigest = bytes32(0);
        activeQuoteHash = bytes32(0);
        require(settlement.filledAmount(terms.uid) == terms.buyAmount, InvalidLoan());
        require(
            config.debtToken.balanceOf(address(this)) >= debtBeforeSwap + terms.buyAmount, UnexpectedTokenMovement()
        );

        uint256 unused = collateral.allowance(address(this), vaultRelayer);
        if (unused == 0) return withdrawn;
        collateral.forceApprove(vaultRelayer, 0);
        uint256 restored = _restoreCollateral(config, unused);
        return withdrawn > restored ? withdrawn - restored : 0;
    }

    function _removeProtection() internal {
        delete config;
        delete collateralCap;
        delete ruleExpiry;
        composableCoW.remove(orderParamsHash);
    }

    /// @notice Restores unused collateral and returns the measured position credit or wallet refund, bounded by the unused amount.
    function _restoreCollateral(PositionProtectionConfig storage settings, uint256 amount)
        internal
        virtual
        returns (uint256 restored);

    /// @notice Withdraws the maximum sale amount and returns the actual debit to the borrower's collateral.
    function _withdrawCollateral(PositionProtectionConfig storage settings, uint256 collateralAmount)
        internal
        virtual
        returns (uint256 spent);

    /// @notice Repays debt for the borrower and clears the approval used for repayment.
    function _repayDebt(PositionProtectionConfig storage settings, uint256 repayment) internal virtual;

    /// @notice Reads the selected pair and the trigger from the same position snapshot.
    function _quoteInputs() internal view returns (PositionQuoteData memory inputs, bool triggered) {
        if (!_isActive()) return (inputs, false);

        inputs.active = true;
        inputs.config = config;
        inputs.expiry = ruleExpiry;

        Position memory position = _position(config, true);
        triggered = position.healthFactor <= config.triggerHF;
        inputs.debtAmount = position.debt;
        inputs.collateralFactorBps = position.collateralFactorBps;
        inputs.allowance = Math.min(position.allowance, collateralCap);
        if (position.collateralBalance == 0) return (inputs, triggered);

        inputs.canQuote = true;
        inputs.flashLender = address(flashLender);
        inputs.collateralBalance = position.collateralBalance;
        inputs.collateralDebitBuffer = position.collateralDebitBuffer;
        (inputs.collateralOraclePrice, inputs.debtOraclePrice, inputs.collateralDecimals, inputs.debtDecimals) =
            _marketPrices(config);
        inputs.flashLoanFeeBps = flashLender.FLASHLOAN_PREMIUM_TOTAL();
    }

    function _oraclePriceFloor() internal view returns (uint256 numerator, uint256 denominator) {
        (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals) =
            _marketPrices(config);
        uint256 bps = ConditionalOrdersUtilsLib.MAX_BPS;
        // Express the floor as debt base units per collateral base unit.
        numerator = collateralPrice * (bps - config.maxOraclePriceDiscountBps) * 10 ** uint256(debtDecimals);
        denominator = debtPrice * 10 ** uint256(collateralDecimals) * bps;
    }

    function _canQuote(Position memory position, PositionProtectionConfig storage settings)
        internal
        view
        returns (bool)
    {
        return position.debt != 0 && position.allowance != 0
            && _isInTriggerRange(position.healthFactor, settings.triggerHF);
    }

    function _isActive() internal view returns (bool) {
        return config.market != address(0) && (ruleExpiry == 0 || block.timestamp < ruleExpiry);
    }

    function _orderParams() internal view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), "");
    }

    /// @notice Reads oracle prices and decimals from the market holding the position.
    function _marketPrices(PositionProtectionConfig storage settings)
        internal
        view
        virtual
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals);

    /// @notice Reads position eligibility and, for quotes, the collateral balance and rounding bound.
    function _position(PositionProtectionConfig storage settings, bool forQuote)
        internal
        view
        virtual
        returns (Position memory position);

    /// @notice Reads the borrower's outstanding debt in the selected reserve.
    function _debtBalance(PositionProtectionConfig storage settings) internal view virtual returns (uint256);

    /// @notice Reads the account health factor from the selected market.
    function _healthFactor(PositionProtectionConfig storage settings) internal view virtual returns (uint256 hf);

    function _isInTriggerRange(uint256 hf, uint64 triggerHF) internal pure returns (bool) {
        return hf > MIN_HEALTH_FACTOR && hf <= triggerHF;
    }

    function _isFlashLoanEnabled(DataTypes.ReserveConfigurationMap memory reserve) internal pure returns (bool) {
        return reserve.getActive() && !reserve.getPaused() && reserve.getFlashLoanEnabled();
    }

    /// @dev Router data contains the loan count, the settlement call and the remaining loans.
    /// Exactly one ERC-1271 trade must carry this Protector's signature.
    function _protectorSignature(bytes calldata callbackData) private view returns (bytes memory signature) {
        uint256 remainingLoans = uint256(bytes32(callbackData[:32]));
        uint256 settlementEnd = callbackData.length - remainingLoans * Loan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlement = callbackData[32:settlementEnd];
        require(bytes4(settlement[:4]) == ICowSettlement.settle.selector, InvalidLoan());

        (,, GPv2Trade.Data[] memory trades) = abi.decode(settlement[4:], (uint256, uint256, GPv2Trade.Data[]));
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
}

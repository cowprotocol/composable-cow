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
import {AavePositionProtection, IAaveProtectionTrigger} from "../types/AavePositionProtection.sol";
import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";

/// @notice Shares Aave protection rule and settlement logic across markets.
abstract contract BaseAavePositionProtector is ERC1271Forwarder, IAavePositionProtector, IAaveProtectionTrigger {
    using SafeERC20 for IERC20;
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;

    /// @notice The stage of the flash loan. Only Settling lets CoW verify a fill.
    enum LoanPhase {
        Idle,
        Borrowing, // Waiting for Aave to send the loan.
        Settling, // The router is settling the order.
        Repaying // The swap is done and Aave can collect repayment.

    }

    /// @notice Terms authenticated against the registered conditional order before borrowing.
    struct OrderTerms {
        uint256 sellLimit;
        uint256 buyAmount;
        bytes uid;
    }

    /// @notice The balances and Aave settings used to check and quote a position.
    struct Position {
        uint256 debt;
        uint16 collateralFactorBps;
        uint256 allowance;
        uint256 healthFactor;
        uint256 collateralBalance;
        uint256 collateralDebitBuffer;
    }

    uint256 private constant MIN_HEALTH_FACTOR = 1e18;

    LoanPhase private transient phase;
    bytes32 private transient pendingCallback;
    bytes32 private transient activeOrderDigest;
    bytes32 private immutable orderDomainSeparator;
    uint256 private transient collateralSpent;

    /// @notice The account whose debt this protector repays.
    address public immutable borrower;
    /// @notice Aave V3 Pool that lends the debt token and collects the flash-loan repayment.
    IPool internal immutable flashLender;
    /// @notice Flash-loan router allowed to start a fill.
    IFlashLoanRouter private immutable router;
    /// @notice Conditional order handler used to register and check protection orders.
    IConditionalOrder internal immutable handler;
    /// @notice CoW settlement contract that can verify the order during a fill.
    GPv2Settlement private immutable settlement;
    /// @notice Contract allowed to pull the sell token during CoW settlement.
    address private immutable vaultRelayer;

    PositionProtectionConfig private config;
    uint192 private collateralCap;
    uint32 private ruleExpiry;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        IPool flashLender_,
        IFlashLoanRouter router_,
        address borrower_
    ) ERC1271Forwarder(registry) {
        require(address(handler_).code.length != 0, InvalidDeployment());
        require(address(registry).code.length != 0, InvalidDeployment());
        require(address(flashLender_).code.length != 0, InvalidDeployment());
        require(address(router_).code.length != 0, InvalidDeployment());
        require(borrower_ != address(0), InvalidDeployment());

        GPv2Settlement settlement_ = GPv2Settlement(payable(address(router_.settlementContract())));
        require(address(settlement_).code.length != 0, InvalidDeployment());
        address vaultRelayer_ = address(settlement_.vaultRelayer());
        require(vaultRelayer_.code.length != 0, InvalidDeployment());
        orderDomainSeparator = registry.domainSeparator();
        require(orderDomainSeparator == settlement_.domainSeparator(), InvalidDeployment());

        handler = handler_;
        borrower = borrower_;
        flashLender = flashLender_;
        router = router_;
        settlement = settlement_;
        vaultRelayer = vaultRelayer_;
    }

    /// @notice Saves the current settings and enables this Protector's standing order.
    function _registerProtection(PositionProtectionConfig memory settings, uint192 cap, uint32 expiry) internal {
        require(msg.sender == borrower, BorrowerOnly());
        require(phase == LoanPhase.Idle, InvalidRule());
        if (config.market != address(0)) {
            require(ruleExpiry != 0 && block.timestamp >= ruleExpiry, InvalidRule());
            _clearProtection();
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

    /// @inheritdoc IAavePositionProtector
    function cancel() external override {
        require(msg.sender == borrower, BorrowerOnly());
        require(phase == LoanPhase.Idle && config.market != address(0), InvalidRule());
        _clearProtection();
    }

    /// @inheritdoc IAavePositionProtector
    function quoteInputs() public view virtual override returns (PositionQuoteData memory inputs) {
        if (!_isActive()) return inputs;

        inputs.active = true;
        inputs.config = config;
        inputs.expiry = ruleExpiry;

        Position memory position = _position(config, true);
        inputs.debtAmount = position.debt;
        inputs.collateralFactorBps = position.collateralFactorBps;
        inputs.allowance = Math.min(position.allowance, collateralCap);
        if (position.collateralBalance == 0) return inputs;

        inputs.canQuote = true;
        inputs.flashLender = address(flashLender);
        inputs.collateralBalance = position.collateralBalance;
        inputs.collateralDebitBuffer = position.collateralDebitBuffer;
        (inputs.collateralOraclePrice, inputs.debtOraclePrice, inputs.collateralDecimals, inputs.debtDecimals) =
            _marketPrices(config);
        inputs.flashLoanFeeBps = flashLender.FLASHLOAN_PREMIUM_TOTAL();
    }

    /// @notice Whether this rule still needs protection, even when a permission prevents quoting.
    function protectionTriggered() external view returns (bool) {
        return _isActive() && _healthFactor(config) <= config.triggerHF;
    }

    /// @inheritdoc IAaveProtectionTrigger
    function isOrderEligible(GPv2Order.Data calldata order) external view override returns (bool) {
        // Repayment can raise HF before CoW verifies the order. The loan already authorized this digest.
        if (phase == LoanPhase.Settling) {
            return activeOrderDigest == GPv2Order.hash(order, orderDomainSeparator);
        }
        if (!_isActive()) return false;
        uint256 hf = _healthFactor(config);
        return _withinTrigger(hf, config.triggerHF);
    }

    /// @notice Allows settlement to verify only the order authorized for the active loan.
    function isValidSignature(bytes32 digest, bytes memory signature) public view override returns (bytes4) {
        if (msg.sender == address(settlement)) {
            require(phase == LoanPhase.Settling && activeOrderDigest == digest, InvalidLoan());
        }
        return super.isValidSignature(digest, signature);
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
        uint256 debtBefore = _debtBalance(config);
        require(amount <= debtBefore, InvalidLoan());

        OrderTerms memory terms = _checkLoanOrder(callbackData, amount);
        uint256 collateralBefore = config.collateralToken.balanceOf(address(this));
        uint256 fundsBefore = config.debtToken.balanceOf(address(this));
        bytes memory data = abi.encode(terms, callbackData, fundsBefore);
        pendingCallback = keccak256(abi.encode(amount, keccak256(data)));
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
        _clearProtection();
        emit ProtectionUsed(collateralSpent, finalHF);
        collateralSpent = 0;
        phase = LoanPhase.Idle;
    }

    function _checkLoanOrder(bytes calldata callbackData, uint256 amount)
        private
        view
        returns (OrderTerms memory terms)
    {
        (GPv2Order.Data memory order, bytes memory uid, uint256 principal) =
            AavePositionProtection(address(handler)).orderFromCallback(callbackData);
        require(principal == amount && settlement.filledAmount(uid) == 0, InvalidLoan());
        require(
            address(order.sellToken) == address(config.collateralToken)
                && address(order.buyToken) == address(config.debtToken),
            InvalidRule()
        );
        require(
            order.validTo > block.timestamp && (ruleExpiry == 0 || order.validTo <= ruleExpiry), InvalidOrderExpiry()
        );
        _requireEligible(order.sellAmount);
        return OrderTerms(order.sellAmount, order.buyAmount, uid);
    }

    /// @inheritdoc IAavePositionProtector
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool accepted)
    {
        require(
            msg.sender == address(flashLender) && initiator == address(this) && phase == LoanPhase.Borrowing
                && asset == address(config.debtToken) && pendingCallback == keccak256(abi.encode(amount, keccak256(data))),
            InvalidLoan()
        );
        pendingCallback = 0;
        (OrderTerms memory terms, bytes memory callbackData, uint256 originalFunds) =
            abi.decode(data, (OrderTerms, bytes, uint256));
        uint256 repayment = amount + premium;
        require(terms.buyAmount >= repayment, InvalidLoan());
        (uint256 priceNumerator, uint256 priceDenominator) = _oraclePriceFloor();

        IERC20 debt = config.debtToken;
        require(debt.balanceOf(address(this)) == originalFunds + amount, UnexpectedTokenMovement());
        address spender = _repaymentSpender(config);
        debt.forceApprove(spender, amount);
        _repayDebt(config, amount);
        debt.forceApprove(spender, 0);

        collateralSpent = _settle(terms, callbackData);
        uint256 minimum = Math.mulDiv(collateralSpent, priceNumerator, priceDenominator, Math.Rounding.Up);
        require(terms.buyAmount >= minimum, PriceBelowOracleFloor(terms.buyAmount, minimum));

        // Only surplus from this execution belongs to the borrower. Preserve the earlier balance.
        uint256 available = debt.balanceOf(address(this)) - originalFunds;
        require(available >= repayment, UnexpectedTokenMovement());
        if (available > repayment) debt.safeTransfer(borrower, available - repayment);
        debt.forceApprove(address(flashLender), repayment);
        return true;
    }

    function _settle(OrderTerms memory terms, bytes memory callbackData) private returns (uint256 debit) {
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
        require(settlement.filledAmount(terms.uid) == terms.buyAmount, InvalidLoan());
        require(
            config.debtToken.balanceOf(address(this)) >= debtBeforeSwap + terms.buyAmount, UnexpectedTokenMovement()
        );

        uint256 unused = collateral.allowance(address(this), vaultRelayer);
        if (unused == 0) return withdrawn;
        collateral.forceApprove(vaultRelayer, 0);
        uint256 beforeRestore = _collateralBalance(config);
        uint256 walletRefund = _restoreCollateral(config, unused);
        uint256 positionCredit = _collateralBalance(config) - beforeRestore;
        // A direct refund and a resupply are exclusive. Count at most the WETH returned, even if shares round up.
        require(walletRefund == 0 || (walletRefund == unused && positionCredit == 0), UnexpectedTokenMovement());
        uint256 restored = walletRefund + Math.min(positionCredit, unused);
        return withdrawn > restored ? withdrawn - restored : 0;
    }

    function _oraclePriceFloor() private view returns (uint256 numerator, uint256 denominator) {
        (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals) =
            _marketPrices(config);
        uint256 bps = ConditionalOrdersUtilsLib.MAX_BPS;
        // Express the floor as debt base units per collateral base unit.
        numerator = collateralPrice * (bps - config.maxOraclePriceDiscountBps) * 10 ** uint256(debtDecimals);
        denominator = debtPrice * 10 ** uint256(collateralDecimals) * bps;
    }

    // Rule checks and registration

    function _withinTrigger(uint256 hf, uint64 triggerHF) private pure returns (bool) {
        return hf > MIN_HEALTH_FACTOR && hf <= triggerHF;
    }

    function _canQuote(Position memory position, PositionProtectionConfig storage settings)
        internal
        view
        returns (bool)
    {
        return
            position.debt != 0 && position.allowance != 0 && _withinTrigger(position.healthFactor, settings.triggerHF);
    }

    function _flashLoanAvailable(DataTypes.ReserveConfigurationMap memory reserve) internal pure returns (bool) {
        return reserve.getActive() && !reserve.getPaused() && reserve.getFlashLoanEnabled();
    }

    function _requireEligible(uint256 sellLimit) private view {
        require(sellLimit != 0 && sellLimit <= collateralCap, InvalidRule());
        Position memory position = _position(config, true);
        uint256 hf = position.healthFactor;
        require(position.debt != 0, UnsupportedPosition());
        require(sellLimit <= position.allowance, InsufficientCollateralAllowance());
        require(_withinTrigger(hf, config.triggerHF), IneligibleHealthFactor(hf));
        require(sellLimit <= position.collateralBalance, UnsupportedPosition());
    }

    function _isActive() private view returns (bool) {
        return config.market != address(0) && (ruleExpiry == 0 || block.timestamp < ruleExpiry);
    }

    function _orderParams() private view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), "");
    }

    function _clearProtection() private {
        delete config;
        delete collateralCap;
        delete ruleExpiry;
        composableCoW.remove(composableCoW.hash(_orderParams()));
    }

    /// @notice Restores unused collateral and returns the amount delivered directly to the borrower's wallet.
    function _restoreCollateral(PositionProtectionConfig storage settings, uint256 amount)
        internal
        virtual
        returns (uint256 walletRefund);

    /// @notice Reads the underlying collateral credited to the borrower by the selected reserve.
    function _collateralBalance(PositionProtectionConfig storage settings) internal view virtual returns (uint256);

    /// @notice Withdraws the maximum sale amount and returns the actual debit to the borrower's collateral.
    function _withdrawCollateral(PositionProtectionConfig storage settings, uint256 repayment)
        internal
        virtual
        returns (uint256 spent);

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

    /// @notice Repays debt for the borrower using loan funds approved to the repayment spender.
    function _repayDebt(PositionProtectionConfig storage settings, uint256 repayment) internal virtual;

    /// @notice Returns the contract that pulls the debt token during repayment.
    function _repaymentSpender(PositionProtectionConfig storage settings) internal view virtual returns (address);

    /// @notice Reads the borrower's outstanding debt in the selected reserve.
    function _debtBalance(PositionProtectionConfig storage settings) internal view virtual returns (uint256);

    /// @notice Reads the account health factor from the selected market.
    function _healthFactor(PositionProtectionConfig storage settings) internal view virtual returns (uint256 hf);
}

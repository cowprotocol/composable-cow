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
import {AaveProtectionSettlement} from "./AaveProtectionSettlement.sol";
import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";

/// @notice Shares Aave protection rule and settlement logic across markets.
abstract contract BaseAavePositionProtector is ERC1271Forwarder, IAavePositionProtector {
    using SafeERC20 for IERC20;
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;

    /// @notice The borrower's position protection settings and the version used in their order ID.
    struct Rule {
        uint96 version; // Keep the version after clearing the settings so old orders stay invalid.
        PositionProtectionConfig config;
    }

    /// @notice The stage of the flash loan. Only Settling lets CoW verify a fill.
    enum LoanPhase {
        Idle,
        Borrowing, // Waiting for Aave to send the loan.
        Settling, // The router is settling the order.
        Repaying // The swap is done and Aave can collect repayment.
    }

    /// @notice The position protection rule and amounts for the current flash loan.
    struct Loan {
        bytes32 ruleId;
        uint256 amount; // Loan principal until settlement returns, then the collateral spent.
        LoanPhase phase;
    }

    /// @notice The balances and Aave settings used to check and quote a position.
    struct Position {
        uint256 debt;
        uint16 liquidationThresholdBps;
        uint256 allowance;
        uint256 healthFactor;
        uint256 collateralBalance;
        uint256 collateralDebitBuffer;
    }

    bytes32 private transient activeOrderDigest;

    uint256 private constant MIN_HEALTH_FACTOR = 1e18;

    // ERC-7201 root for the three consecutive transient slots, in Loan field order.
    // cast index-erc7201 composable-cow.aave-protection.loan
    uint256 private constant LOAN_RULE_SLOT = 0xf50644ecfb868e820df21e00da54e3e7ea7d9c344c5f4fa9b1fcc545ac2b0200;

    /// @notice Aave V3 Pool that lends collateral and collects the flash-loan repayment.
    IPool internal immutable pool;
    /// @notice Flash-loan router allowed to start a fill.
    IFlashLoanRouter private immutable router;
    /// @notice Conditional order handler used to register and check protection orders.
    IConditionalOrder private immutable handler;
    /// @notice CoW settlement contract that can verify the order during a fill.
    address private immutable settlement;
    /// @notice Contract allowed to pull the sell token during CoW settlement.
    address private immutable vaultRelayer;
    /// @notice Contract approved to pull the debt token for repayment. This is the V3 Pool or V4 Giver.
    address private immutable repaymentSpender;

    mapping(address borrower => Rule) private rules;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        IPool pool_,
        IFlashLoanRouter router_,
        address repaymentSpender_
    ) ERC1271Forwarder(registry) {
        require(address(handler_).code.length != 0, InvalidDeployment());
        require(address(registry).code.length != 0, InvalidDeployment());
        require(address(pool_).code.length != 0, InvalidDeployment());
        require(address(router_).code.length != 0, InvalidDeployment());
        require(repaymentSpender_.code.length != 0, InvalidDeployment());

        GPv2Settlement settlement_ = GPv2Settlement(payable(address(router_.settlementContract())));
        require(address(settlement_).code.length != 0, InvalidDeployment());
        address vaultRelayer_ = address(settlement_.vaultRelayer());
        require(vaultRelayer_.code.length != 0, InvalidDeployment());
        require(registry.domainSeparator() == settlement_.domainSeparator(), InvalidDeployment());

        handler = handler_;
        pool = pool_;
        router = router_;
        settlement = address(settlement_);
        vaultRelayer = vaultRelayer_;
        repaymentSpender = repaymentSpender_;
    }

    /// @inheritdoc IAavePositionProtector
    function registerProtection(PositionProtectionConfig calldata config) external override returns (bytes32 id) {
        require(_readLoan().phase == LoanPhase.Idle, InvalidRule());
        require(config.triggerHF > MIN_HEALTH_FACTOR && config.targetHF > config.triggerHF, InvalidRule());
        require(config.cap != 0, InvalidRule());
        require(!_isExpired(config.expiry), InvalidRule());
        require(config.maxPriceDiscountBps < ConditionalOrdersUtilsLib.MAX_BPS, InvalidRule());

        Rule storage rule = rules[msg.sender];
        if (rule.config.cap != 0) {
            require(_isExpired(rule.config.expiry), InvalidRule());
            // An expired registration still exists in ComposableCoW until removed.
            bytes32 expiredId = bytes32(abi.encodePacked(msg.sender, rule.version));
            composableCoW.remove(composableCoW.hash(_orderParams(expiredId)));
        }

        // The address locates the borrower. The version distinguishes replacement rules.
        id = bytes32(abi.encodePacked(msg.sender, ++rule.version));
        rule.config = config;
        _requirePositionAndAllowance(msg.sender, rule.config);
        composableCoW.create(_orderParams(id), true);
    }

    /// @inheritdoc IAavePositionProtector
    function cancel(bytes32 ruleId) external override {
        require(address(bytes20(ruleId)) == msg.sender, BorrowerOnly());
        require(_readLoan().phase == LoanPhase.Idle, InvalidRule());
        require(_isCurrentRule(rules[msg.sender], ruleId), InvalidRule());
        _clearRule(ruleId);
    }

    /// @inheritdoc IAavePositionProtector
    function quoteInputs(bytes32 ruleId) external view override returns (PositionQuoteData memory inputs) {
        address borrower = address(bytes20(ruleId));
        Rule storage rule = rules[borrower];
        if (!_isCurrentRule(rule, ruleId)) return inputs;

        PositionProtectionConfig storage config = rule.config;
        inputs.borrower = borrower;
        inputs.config = config;
        if (_isExpired(config.expiry)) return inputs;

        Position memory position = _position(borrower, config, true);
        inputs.debtAmount = position.debt;
        inputs.liquidationThresholdBps = position.liquidationThresholdBps;
        inputs.healthFactor = position.healthFactor;
        inputs.allowance = position.allowance;

        // Leave the lender unset until the position and market pass the quote checks.
        if (position.collateralBalance == 0) return inputs;

        inputs.flashLender = address(pool);
        inputs.collateralBalance = position.collateralBalance;
        inputs.collateralDebitBuffer = position.collateralDebitBuffer;
        (inputs.collateralPrice, inputs.debtPrice, inputs.collateralDecimals, inputs.debtDecimals) =
            _marketPrices(config.collateralToken, config.debtToken);
        inputs.premiumBps = pool.FLASHLOAN_PREMIUM_TOTAL();
    }

    /// @notice Allows settlement to verify only the order authorized for the active loan.
    function isValidSignature(bytes32 digest, bytes memory signature) public view override returns (bytes4) {
        if (msg.sender == settlement) {
            require(_readLoan().phase == LoanPhase.Settling && activeOrderDigest == digest, InvalidLoan());
        }
        return super.isValidSignature(digest, signature);
    }

    /// @inheritdoc IAavePositionProtector
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external
        override
    {
        require(msg.sender == address(router), InvalidLoan());
        require(lender == address(pool), InvalidLoan());
        require(_readLoan().phase == LoanPhase.Idle, InvalidLoan());

        (bytes32 ruleId, GPv2Order.Data memory order) = _checkOrderSignature(callbackData);
        (address borrower, PositionProtectionConfig storage config) = _config(ruleId);
        IERC20 collateral = config.collateralToken;
        require(token == address(collateral) && order.sellAmount == amount, InvalidLoan());
        require(
            address(order.sellToken) == token && address(order.buyToken) == address(config.debtToken), InvalidRule()
        );
        require(
            order.validTo > block.timestamp && (config.expiry == 0 || order.validTo <= config.expiry), InvalidRule()
        );

        uint256 debtBefore = _requireEligible(borrower, config, amount);
        uint256 collateralBefore = collateral.balanceOf(address(this));

        // Aave calls executeOperation and collects the repayment before this call returns.
        _writeLoan(Loan(ruleId, amount, LoanPhase.Borrowing));
        // V3 Core funds both versions. Unlike full flashLoan, flashLoanSimple applies the configured premium.
        pool.flashLoanSimple(address(this), token, amount, callbackData, 0);

        Loan memory completed = _readLoan();
        require(completed.phase == LoanPhase.Repaying, UnexpectedTokenMovement());
        require(collateral.balanceOf(address(this)) == collateralBefore, UnexpectedTokenMovement());
        require(collateral.allowance(address(this), address(pool)) == 0, UnexpectedTokenMovement());
        require(collateral.allowance(address(this), vaultRelayer) == 0, UnexpectedTokenMovement());
        require(config.debtToken.allowance(address(this), repaymentSpender) == 0, UnexpectedTokenMovement());

        // Check the borrower's position after Aave has collected the loan repayment.
        require(_debtBalance(borrower, config) < debtBefore, DebtNotReduced());
        uint256 finalHF = _healthFactor(borrower);
        require(finalHF >= config.targetHF, TargetHealthFactorMissed(finalHF));

        _clearRule(ruleId);
        emit ProtectionUsed(ruleId, completed.amount, finalHF);

        // The router can settle another borrower's order in the same transaction.
        _writeLoan(Loan(bytes32(0), 0, LoanPhase.Idle));
        activeOrderDigest = bytes32(0);
    }

    function _checkOrderSignature(bytes calldata callbackData)
        private
        returns (bytes32 ruleId, GPv2Order.Data memory order)
    {
        bytes memory signature;
        (ruleId, order, signature) = AaveProtectionSettlement.orderFromCallback(callbackData, handler);
        bytes32 digest = GPv2Order.hash(order, composableCoW.domainSeparator());
        require(super.isValidSignature(digest, signature) == this.isValidSignature.selector, InvalidLoan());
        activeOrderDigest = digest;
    }

    /// @inheritdoc IAavePositionProtector
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool accepted)
    {
        require(msg.sender == address(pool) && initiator == address(this), InvalidLoan());
        Loan memory loan = _readLoan();
        require(loan.phase == LoanPhase.Borrowing && loan.amount == amount, InvalidLoan());

        address borrower = address(bytes20(loan.ruleId));
        PositionProtectionConfig storage config = rules[borrower].config;
        require(asset == address(config.collateralToken), InvalidLoan());
        require(premium <= config.cap - amount, CollateralCapExceeded());

        // Take the oracle snapshot before CoW runs any solver interactions.
        (uint256 priceNumerator, uint256 priceDenominator) = _oraclePriceFloor(config);
        uint256 proceeds = _settleAndRepay(borrower, config, loan, data);

        // Repaying debt first lets Aave check the collateral withdrawal against the reduced debt.
        uint256 repayment = amount + premium;
        uint256 collateralSpent = _withdrawCollateral(borrower, config, repayment);

        // Use the actual collateral debit, including the premium and reserve rounding.
        uint256 minimumProceeds = Math.mulDiv(collateralSpent, priceNumerator, priceDenominator, Math.Rounding.Up);
        require(proceeds >= minimumProceeds, PriceBelowOracleFloor(proceeds, minimumProceeds));

        // CoW has finished checking the principal. Reuse its slot for the debit in ProtectionUsed.
        loan.amount = collateralSpent;
        _writeLoan(loan);
        config.collateralToken.forceApprove(address(pool), repayment);
        return true;
    }

    // Settlement accounting

    function _settleAndRepay(
        address borrower,
        PositionProtectionConfig storage config,
        Loan memory loan,
        bytes calldata data
    ) private returns (uint256 proceeds) {
        IERC20 debt = config.debtToken;
        uint256 debtBalanceBefore = debt.balanceOf(address(this));

        {
            IERC20 collateral = config.collateralToken;
            uint256 collateralWithLoan = collateral.balanceOf(address(this));

            // CoW may verify this order and pull exactly the principal during settlement.
            loan.phase = LoanPhase.Settling;
            _writeLoan(loan);
            collateral.forceApprove(vaultRelayer, loan.amount);
            router.borrowerCallBack(data);
            // Close the signature check window as soon as settlement returns.
            loan.phase = LoanPhase.Repaying;
            _writeLoan(loan);

            require(collateral.balanceOf(address(this)) == collateralWithLoan - loan.amount, UnexpectedTokenMovement());
        }

        uint256 debtBalanceAfter = debt.balanceOf(address(this));
        require(debtBalanceAfter > debtBalanceBefore, DebtNotReduced());

        // Only this fill's proceeds are available to repay this borrower.
        proceeds = debtBalanceAfter - debtBalanceBefore;
        uint256 repayment = Math.min(proceeds, _debtBalance(borrower, config));
        require(repayment != 0, DebtNotReduced());

        debt.forceApprove(repaymentSpender, repayment);
        _repayDebt(borrower, config, repayment);
        if (debt.allowance(address(this), repaymentSpender) != 0) debt.forceApprove(repaymentSpender, 0);

        // Return only this fill's excess so unrelated funds stay in the executor.
        uint256 surplus = debt.balanceOf(address(this)) - debtBalanceBefore;
        if (surplus != 0) debt.safeTransfer(borrower, surplus);
    }

    function _oraclePriceFloor(PositionProtectionConfig storage config)
        private
        view
        returns (uint256 numerator, uint256 denominator)
    {
        (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals) =
            _marketPrices(config.collateralToken, config.debtToken);
        uint256 bps = ConditionalOrdersUtilsLib.MAX_BPS;
        // Express the floor as debt base units per collateral base unit.
        numerator = collateralPrice * (bps - config.maxPriceDiscountBps) * 10 ** uint256(debtDecimals);
        denominator = debtPrice * 10 ** uint256(collateralDecimals) * bps;
    }

    // Rule checks and registration

    function _canQuote(Position memory position, PositionProtectionConfig storage config) internal view returns (bool) {
        return position.debt != 0 && position.allowance >= config.cap && position.healthFactor > MIN_HEALTH_FACTOR
            && position.healthFactor <= config.triggerHF;
    }

    function _flashLoanAvailable(DataTypes.ReserveConfigurationMap memory reserve) internal pure returns (bool) {
        return reserve.getActive() && !reserve.getPaused() && reserve.getFlashLoanEnabled();
    }

    function _requireEligible(address borrower, PositionProtectionConfig storage config, uint256 amount)
        private
        view
        returns (uint256 debt)
    {
        require(!_isExpired(config.expiry) && amount != 0, InvalidRule());
        require(amount <= config.cap, CollateralCapExceeded());
        Position memory position = _requirePositionAndAllowance(borrower, config);
        debt = position.debt;
        uint256 hf = position.healthFactor;
        require(hf > MIN_HEALTH_FACTOR && hf <= config.triggerHF, IneligibleHealthFactor(hf));
    }

    function _requirePositionAndAllowance(address borrower, PositionProtectionConfig storage config)
        private
        view
        returns (Position memory position)
    {
        position = _position(borrower, config, false);
        require(position.debt != 0, UnsupportedPosition());
        require(position.allowance >= config.cap, InsufficientCollateralAllowance());
    }

    function _config(bytes32 id) private view returns (address borrower, PositionProtectionConfig storage config) {
        borrower = address(bytes20(id));
        Rule storage rule = rules[borrower];
        require(_isCurrentRule(rule, id), InvalidRule());
        return (borrower, rule.config);
    }

    function _isCurrentRule(Rule storage rule, bytes32 id) private view returns (bool) {
        return rule.config.cap != 0 && rule.version == uint96(uint256(id));
    }

    function _isExpired(uint32 expiry) private view returns (bool) {
        return expiry != 0 && expiry <= block.timestamp;
    }

    function _orderParams(bytes32 id) private view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), abi.encode(id));
    }

    function _clearRule(bytes32 id) private {
        delete rules[address(bytes20(id))].config;
        composableCoW.remove(composableCoW.hash(_orderParams(id)));
    }

    function _readLoan() private view returns (Loan memory loan) {
        assembly ("memory-safe") {
            mstore(loan, tload(LOAN_RULE_SLOT))
            mstore(add(loan, 0x20), tload(add(LOAN_RULE_SLOT, 1)))
            mstore(add(loan, 0x40), tload(add(LOAN_RULE_SLOT, 2)))
        }
    }

    function _writeLoan(Loan memory loan) private {
        assembly ("memory-safe") {
            tstore(LOAN_RULE_SLOT, mload(loan))
            tstore(add(LOAN_RULE_SLOT, 1), mload(add(loan, 0x20)))
            tstore(add(LOAN_RULE_SLOT, 2), mload(add(loan, 0x40)))
        }
    }

    function _withdrawCollateral(address borrower, PositionProtectionConfig storage config, uint256 repayment)
        internal
        virtual
        returns (uint256 spent);

    function _marketPrices(IERC20 collateral, IERC20 debt)
        internal
        view
        virtual
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals);

    function _position(address borrower, PositionProtectionConfig storage config, bool forQuote)
        internal
        view
        virtual
        returns (Position memory position);

    function _repayDebt(address borrower, PositionProtectionConfig storage config, uint256 repayment) internal virtual;

    function _debtBalance(address borrower, PositionProtectionConfig storage config)
        internal
        view
        virtual
        returns (uint256);

    function _healthFactor(address borrower) internal view virtual returns (uint256 hf);
}

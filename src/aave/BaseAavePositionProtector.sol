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
import {IAaveProtectionTrigger} from "../types/AavePositionProtection.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {ConditionalOrdersUtilsLib} from "../types/ConditionalOrdersUtilsLib.sol";
import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
import {GPv2Signing} from "cowprotocol/contracts/mixins/GPv2Signing.sol";
import {ICowSettlement} from "../../lib/flash-loan-router/src/interface/ICowSettlement.sol";
import {Loan as RouterLoan} from "../../lib/flash-loan-router/src/library/Loan.sol";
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

    /// @notice The position protection rule and amounts for the current flash loan.
    struct Loan {
        address borrower;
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

    uint256 private constant ROUTER_HEADER_SIZE = 32;
    uint256 private constant SIGNER_SIZE = 20;

    bytes32 private transient activeOrderDigest;
    bytes32 private immutable orderDomainSeparator;

    uint256 private constant MIN_HEALTH_FACTOR = 1e18;

    // ERC-7201 root for the three consecutive transient slots, in Loan field order.
    // cast index-erc7201 composable-cow.aave-protection.loan
    uint256 private constant LOAN_SLOT = 0xf50644ecfb868e820df21e00da54e3e7ea7d9c344c5f4fa9b1fcc545ac2b0200;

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

    mapping(address borrower => PositionProtectionConfig) private configs;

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
        orderDomainSeparator = registry.domainSeparator();
        require(orderDomainSeparator == settlement_.domainSeparator(), InvalidDeployment());

        handler = handler_;
        pool = pool_;
        router = router_;
        settlement = address(settlement_);
        vaultRelayer = vaultRelayer_;
        repaymentSpender = repaymentSpender_;
    }

    /// @inheritdoc IAavePositionProtector
    function registerProtection(PositionProtectionConfig calldata config) external override {
        require(
            _readLoan().phase == LoanPhase.Idle && config.triggerHF > MIN_HEALTH_FACTOR
                && config.targetHF > config.triggerHF && config.cap != 0 && !_isExpired(config.expiry)
                && config.maxPriceDiscountBps < ConditionalOrdersUtilsLib.MAX_BPS,
            InvalidRule()
        );

        PositionProtectionConfig storage current = configs[msg.sender];
        require(current.cap == 0 || _isExpired(current.expiry), InvalidRule());
        configs[msg.sender] = config;
        _requirePositionAndAllowance(msg.sender, current);
        composableCoW.create(_orderParams(msg.sender), true);
    }

    /// @inheritdoc IAavePositionProtector
    function cancel() external override {
        require(_readLoan().phase == LoanPhase.Idle && configs[msg.sender].cap != 0, InvalidRule());
        _clearRule(msg.sender);
    }

    /// @inheritdoc IAavePositionProtector
    function quoteInputs(address borrower) external view override returns (PositionQuoteData memory inputs) {
        PositionProtectionConfig storage config = configs[borrower];
        if (config.cap == 0) return inputs;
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

    /// @inheritdoc IAaveProtectionTrigger
    function isOrderEligible(bytes calldata staticInput, GPv2Order.Data calldata order)
        external
        view
        override
        returns (bool)
    {
        address borrower = abi.decode(staticInput, (address));
        Loan memory loan = _readLoan();
        if (loan.phase == LoanPhase.Settling) {
            return loan.borrower == borrower && activeOrderDigest == GPv2Order.hash(order, orderDomainSeparator);
        }
        PositionProtectionConfig storage config = configs[borrower];
        if (config.cap == 0 || _isExpired(config.expiry)) return false;
        uint256 hf = _healthFactor(borrower);
        return _withinTrigger(hf, config.triggerHF);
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
        require(
            msg.sender == address(router) && lender == address(pool) && _readLoan().phase == LoanPhase.Idle,
            InvalidLoan()
        );

        (address borrower, GPv2Order.Data memory order) = _checkOrderSignature(callbackData);
        PositionProtectionConfig storage config = configs[borrower];
        require(config.cap != 0, InvalidRule());
        IERC20 collateral = config.collateralToken;
        require(token == address(collateral) && order.sellAmount == amount, InvalidLoan());
        require(
            address(order.sellToken) == token && address(order.buyToken) == address(config.debtToken), InvalidRule()
        );
        require(
            order.validTo > block.timestamp && (config.expiry == 0 || order.validTo <= config.expiry),
            InvalidOrderExpiry()
        );

        uint256 debtBefore = _requireEligible(borrower, config, amount);
        uint256 collateralBefore = collateral.balanceOf(address(this));

        // Aave calls executeOperation and collects the repayment before this call returns.
        _writeLoan(Loan(borrower, amount, LoanPhase.Borrowing));
        // V3 Core funds both versions. Unlike full flashLoan, flashLoanSimple applies the configured premium.
        pool.flashLoanSimple(address(this), token, amount, callbackData, 0);

        Loan memory completed = _readLoan();
        require(
            completed.phase == LoanPhase.Repaying && collateral.balanceOf(address(this)) == collateralBefore
                && collateral.allowance(address(this), address(pool)) == 0
                && collateral.allowance(address(this), vaultRelayer) == 0
                && config.debtToken.allowance(address(this), repaymentSpender) == 0,
            UnexpectedTokenMovement()
        );

        // Check the borrower's position after Aave has collected the loan repayment.
        require(_debtBalance(borrower, config) < debtBefore, DebtNotReduced());
        uint256 finalHF = _healthFactor(borrower);
        require(finalHF >= config.targetHF, TargetHealthFactorMissed(finalHF));

        _clearRule(borrower);
        emit ProtectionUsed(borrower, completed.amount, finalHF);

        // The router can settle another borrower's order in the same transaction.
        _writeLoan(Loan(address(0), 0, LoanPhase.Idle));
        activeOrderDigest = bytes32(0);
    }

    function _checkOrderSignature(bytes calldata callbackData)
        private
        returns (address borrower, GPv2Order.Data memory order)
    {
        bytes memory signature;
        (borrower, order, signature) = _orderFromCallback(callbackData);
        bytes32 digest = GPv2Order.hash(order, orderDomainSeparator);
        require(super.isValidSignature(digest, signature) == this.isValidSignature.selector, InvalidLoan());
        activeOrderDigest = digest;
    }

    /// @notice Reads the protection rule and signed order from the single trade owned by this protector.
    function _orderFromCallback(bytes calldata callbackData)
        private
        view
        returns (address borrower, GPv2Order.Data memory order, bytes memory signature)
    {
        // Skip the loan count at the start and the remaining loan records at the end.
        uint256 remainingLoans = uint256(bytes32(callbackData[:ROUTER_HEADER_SIZE]));
        uint256 settlementEnd = callbackData.length - remainingLoans * RouterLoan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlementCall = callbackData[ROUTER_HEADER_SIZE:settlementEnd];
        require(bytes4(settlementCall[:4]) == ICowSettlement.settle.selector, InvalidLoan());

        // Decode the trade list. CoW decodes the rest of the call when it settles.
        (,, GPv2Trade.Data[] memory trades) = abi.decode(settlementCall[4:], (uint256, uint256, GPv2Trade.Data[]));
        for (uint256 i; i < trades.length; ++i) {
            GPv2Trade.Data memory trade = trades[i];
            bytes memory encoded = trade.signature;
            if (trade.receiver != address(this) || encoded.length <= SIGNER_SIZE) continue;
            (,,,, GPv2Signing.Scheme scheme) = GPv2Trade.extractFlags(trade.flags);
            if (scheme != GPv2Signing.Scheme.Eip1271 || address(bytes20(encoded)) != address(this)) continue;

            // A loan must belong to a single trade from this contract.
            require(borrower == address(0), InvalidLoan());

            // CoW puts the signer's address before the signature bytes.
            signature = new bytes(encoded.length - SIGNER_SIZE);
            assembly ("memory-safe") {
                mcopy(add(signature, 32), add(add(encoded, 32), SIGNER_SIZE), mload(signature))
            }
            ComposableCoW.PayloadStruct memory auth;
            (order, auth) = abi.decode(signature, (GPv2Order.Data, ComposableCoW.PayloadStruct));
            borrower = abi.decode(auth.params.staticInput, (address));
            require(auth.params.handler == handler && borrower != address(0), InvalidLoan());
        }
        require(borrower != address(0), InvalidLoan());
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

        address borrower = loan.borrower;
        PositionProtectionConfig storage config = configs[borrower];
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

    function _withinTrigger(uint256 hf, uint64 triggerHF) private pure returns (bool) {
        return hf > MIN_HEALTH_FACTOR && hf <= triggerHF;
    }

    function _canQuote(Position memory position, PositionProtectionConfig storage config)
        internal
        view
        returns (bool)
    {
        return position.debt != 0 && position.allowance >= config.cap
            && _withinTrigger(position.healthFactor, config.triggerHF);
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
        require(_withinTrigger(hf, config.triggerHF), IneligibleHealthFactor(hf));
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

    function _isExpired(uint32 expiry) private view returns (bool) {
        return expiry != 0 && expiry <= block.timestamp;
    }

    function _orderParams(address borrower) private view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), abi.encode(borrower));
    }

    function _clearRule(address borrower) private {
        delete configs[borrower];
        composableCoW.remove(composableCoW.hash(_orderParams(borrower)));
    }

    function _readLoan() private view returns (Loan memory loan) {
        assembly ("memory-safe") {
            mstore(loan, tload(LOAN_SLOT))
            mstore(add(loan, 0x20), tload(add(LOAN_SLOT, 1)))
            mstore(add(loan, 0x40), tload(add(LOAN_SLOT, 2)))
        }
    }

    function _writeLoan(Loan memory loan) private {
        assembly ("memory-safe") {
            tstore(LOAN_SLOT, mload(loan))
            tstore(add(LOAN_SLOT, 1), mload(add(loan, 0x20)))
            tstore(add(LOAN_SLOT, 2), mload(add(loan, 0x40)))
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

    function _repayDebt(address borrower, PositionProtectionConfig storage config, uint256 repayment)
        internal
        virtual;

    function _debtBalance(address borrower, PositionProtectionConfig storage config)
        internal
        view
        virtual
        returns (uint256);

    function _healthFactor(address borrower) internal view virtual returns (uint256 hf);
}

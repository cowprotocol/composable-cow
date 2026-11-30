// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Registers position protection and uses a CoW trade to repay the borrower's debt.
interface IAavePositionProtector {
    /// @notice The assets and limits the borrower approves when setting up protection.
    struct PositionProtectionConfig {
        IERC20 collateralToken;
        uint64 triggerHF; // Start protection at or below this health factor, scaled by 1e18.
        IERC20 debtToken;
        uint64 targetHF; // Minimum health factor after repayment, scaled by 1e18.
        uint192 cap; // Maximum collateral spent, including the loan fee, in token base units.
        uint32 expiry; // Zero keeps protection active until cancellation or a successful fill.
        uint16 maxPriceDiscountBps;
    }

    /// @notice The position, token prices, and loan terms Watch Tower needs to size a trade.
    struct PositionQuoteData {
        address borrower;
        uint16 liquidationThresholdBps; // The threshold Aave will use after withdrawal.
        uint8 collateralDecimals;
        uint8 debtDecimals;
        address flashLender;
        PositionProtectionConfig config;
        uint128 premiumBps;
        uint256 healthFactor;
        uint256 allowance;
        uint256 collateralBalance;
        uint256 debtAmount;
        uint256 collateralPrice;
        uint256 debtPrice;
        uint256 collateralDebitBuffer; // Extra collateral Aave may debit due to share rounding.
    }

    /// @notice The registry and router must use the same settlement domain, with a configured vault relayer.
    error InvalidDeployment();
    /// @notice Only the rule's borrower can cancel it.
    error BorrowerOnly();
    /// @notice The rule, its terms, or the requested order lifetime is invalid.
    error InvalidRule();
    /// @notice The account must use the rule's supported collateral and debt reserves.
    error UnsupportedPosition();
    /// @notice The account is outside the interval between liquidation and the configured trigger.
    error IneligibleHealthFactor(uint256 healthFactor);
    /// @notice The borrower's collateral allowance must cover the configured cap.
    error InsufficientCollateralAllowance();
    /// @notice The router request, Aave callback, or settlement trade does not match the active loan.
    error InvalidLoan();
    /// @notice The principal, principal plus premium, or measured collateral debit exceeds the cap.
    error CollateralCapExceeded();
    /// @notice The Aave oracle returned a zero price for one of the two reserves.
    error InvalidOraclePrice();
    /// @notice The proceeds are below the rule's discounted oracle value for the measured collateral debit.
    error PriceBelowOracleFloor(uint256 proceeds, uint256 minimum);
    /// @notice The borrower's final health factor is below the target.
    error TargetHealthFactorMissed(uint256 healthFactor);
    /// @notice The borrower did not repay any of the intended variable debt.
    error DebtNotReduced();
    /// @notice The settlement or repayment moved an unexpected balance or left an allowance.
    error UnexpectedTokenMovement();
    /// @notice A CoW fill reduced the borrower's debt and satisfied the rule.
    /// @param ruleId ID of the position protection rule that the fill used.
    /// @param collateralSpent Measured position debit, in collateral base units.
    /// @param finalHF Health factor after Aave collected the loan repayment, scaled by 1e18.

    event ProtectionUsed(bytes32 indexed ruleId, uint256 collateralSpent, uint256 finalHF);

    /// @notice Registers a single position protection rule for a borrower and its ComposableCoW order.
    /// @param config The assets and limits the borrower grants for protection.
    /// @return id The position protection rule ID, which includes the borrower and rule version.
    function registerProtection(PositionProtectionConfig calldata config) external returns (bytes32 id);

    /// @notice Cancels the borrower's position protection rule and removes its ComposableCoW order.
    /// @param ruleId ID of the position protection rule to cancel.
    function cancel(bytes32 ruleId) external;

    /// @notice Returns the balances, prices, and limits needed to size a repayment trade.
    /// @param ruleId ID of the position protection rule to quote.
    /// @return inputs The position, market, and loan data at the block being read.
    function quoteInputs(bytes32 ruleId) external view returns (PositionQuoteData memory inputs);

    /// @notice Settles the CoW order after Aave sends the flash loan and sets aside the loan repayment.
    /// @param asset Collateral token Aave lent.
    /// @param amount Amount Aave lent before fees.
    /// @param premium Fee Aave charged for this loan.
    /// @param initiator Account that requested the loan from Aave.
    /// @param data CoW settlement data to pass back to the flash-loan router.
    /// @return accepted True when Aave can collect the loan and its fee.
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        returns (bool accepted);

    /// @notice Starts the Aave flash loan for the trade the router is settling.
    /// @param lender Aave pool that lends the collateral.
    /// @param token Collateral token to borrow.
    /// @param amount Amount to borrow and sell in the CoW order.
    /// @param callbackData CoW settlement data forwarded by the flash-loan router.
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external;

    /// @notice Checks the sale amount and order expiry against a position protection rule.
    /// @param ruleId ID of the position protection rule carried by the order.
    /// @param sellAmount Amount of collateral to sell.
    /// @param validTo Last time the order may fill.
    /// @param sender Caller forwarded by ComposableCoW, used to tell a preview from settlement.
    /// @return sellToken Collateral token the order sells.
    /// @return buyToken Debt token the order buys.
    function validateOrder(bytes32 ruleId, uint256 sellAmount, uint32 validTo, address sender)
        external
        view
        returns (address sellToken, address buyToken);
}

// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPositionProtectionOrderValidator} from "./IPositionProtectionOrderValidator.sol";

/// @notice Protects one borrower's position by repaying debt with a collateral sale.
interface IAavePositionProtector is IPositionProtectionOrderValidator {
    /// @notice The borrower's selected market and the policy for selling collateral.
    struct PositionProtectionConfig {
        address market; // The V3 Pool or V4 Spoke holding the position.
        IERC20 collateralToken;
        uint64 triggerHF; // Start protection at or below this health factor, scaled by 1e18.
        IERC20 debtToken;
        uint64 targetHF; // Minimum health factor after repayment, scaled by 1e18.
        uint16 maxOraclePriceDiscountBps; // Largest discount from the oracle price allowed on actual spend.
    }

    /// @notice The position, token prices, and loan terms Watch Tower needs to size a trade.
    struct PositionQuoteData {
        bool active; // This setup can still be used.
        bool canQuote; // The position, permissions and market allow a quote at this block.
        uint16 collateralFactorBps; // The factor Aave will apply to the collateral after withdrawal.
        uint8 collateralDecimals;
        uint8 debtDecimals;
        address flashLender;
        PositionProtectionConfig config;
        uint128 flashLoanFeeBps;
        uint256 allowance; // Lesser of the stored collateral cap and current withdrawal permission.
        uint256 collateralBalance;
        uint256 debtAmount;
        uint256 collateralOraclePrice;
        uint256 debtOraclePrice;
        uint256 collateralDebitBuffer; // Extra collateral Aave may debit due to share rounding.
        uint32 expiry; // Zero means the rule has no expiry.
    }

    /// @notice The registry and router must use the same settlement domain, with a configured vault relayer.
    error InvalidDeployment();
    /// @notice Only the borrower can enable or cancel protection.
    error BorrowerOnly();
    /// @notice The rule, its terms, or the requested order lifetime is invalid.
    error InvalidRule();
    /// @notice The account must use the rule's supported collateral and debt reserves.
    error UnsupportedPosition();
    /// @notice The account is outside the interval between liquidation and the configured trigger.
    error IneligibleHealthFactor(uint256 healthFactor);
    /// @notice The borrower's live collateral allowance cannot cover the sale or collateral debit.
    error InsufficientCollateralAllowance();
    /// @notice The measured collateral debit exceeded the borrower's rule cap.
    error CollateralCapExceeded();
    /// @notice The router request, Aave callback, or settlement trade does not match the active loan.
    error InvalidLoan();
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
    /// @param setupId The setup consumed by this fill.
    /// @param collateralSpent Measured collateral debit after resupply or a wallet refund, in collateral base units.
    /// @param finalHF Health factor after Aave collected the loan repayment, scaled by 1e18.

    event ProtectionUsed(bytes32 indexed setupId, uint256 collateralSpent, uint256 finalHF);

    /// @notice Cancels the borrower's position protection rule and removes its ComposableCoW order.
    function cancel() external;

    /// @notice Returns the balances, prices, and limits needed to size a repayment trade.
    /// @param setupId The setup registered with ComposableCoW.
    /// @return inputs The position, market, and loan data at the block being read.
    function quoteInputs(bytes32 setupId) external view returns (PositionQuoteData memory inputs);

    /// @notice Settles the CoW order after Aave sends the flash loan and sets aside the loan repayment.
    /// @param asset Debt token Aave lent.
    /// @param amount Amount Aave lent before fees.
    /// @param premium Fee Aave charged for this loan.
    /// @param initiator Account that requested the loan from Aave.
    /// @param data Authenticated loan context including the original router callback.
    /// @return accepted True when Aave can collect the loan and its fee.
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        returns (bool accepted);

    /// @notice Starts the Aave flash loan for the trade the router is settling.
    /// @param lender Aave pool that lends the debt token.
    /// @param token Debt token to borrow.
    /// @param amount Principal to repay on behalf of the borrower.
    /// @param callbackData CoW settlement data forwarded by the flash-loan router.
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external;
}

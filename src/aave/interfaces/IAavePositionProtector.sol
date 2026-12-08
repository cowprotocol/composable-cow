// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Protects one borrower's position by repaying debt with a collateral sale.
interface IAavePositionProtector {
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

    /// @notice The three facts settlement needs from the order verified before the loan.
    struct ValidatedOrder {
        /// @notice Maximum collateral the order may sell, in collateral base units.
        uint256 sellLimit;
        /// @notice Debt tokens the order must buy, in debt token base units.
        uint256 buyAmount;
        /// @notice Digest, protector address and order expiry packed as the CoW UID. The digest authorizes the signature and the UID identifies the fill.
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

    /// @notice The borrower's selected market and the policy for selling collateral.
    struct PositionProtectionConfig {
        /// @notice The V3 Pool or V4 Spoke holding the position.
        address market;
        /// @notice Unix expiry timestamp, or zero until the borrower cancels.
        uint32 expiry;
        /// @notice Reserve asset the borrower authorizes the Protector to sell.
        IERC20 collateralToken;
        /// @notice Start protection at or below this health factor, scaled by 1e18.
        uint64 triggerHF;
        /// @notice Reserve asset whose debt the Protector may repay.
        IERC20 debtToken;
        /// @notice Minimum health factor after repayment, scaled by 1e18.
        uint64 targetHF;
        /// @notice Largest discount from the oracle price allowed on actual spend.
        uint16 maxOraclePriceDiscountBps;
    }

    /// @notice The position, token prices, and loan terms Watch Tower needs to size a trade.
    struct PositionQuoteData {
        /// @notice The rule is registered and its expiry has not passed.
        bool active;
        /// @notice The borrower's health factor is at or below the trigger, even if a fill is unavailable.
        bool isTriggered;
        /// @notice The position, permissions and market allow a quote at this block.
        bool canQuote;
        /// @notice Number of decimals used by the collateral token.
        uint8 collateralDecimals;
        /// @notice Number of decimals used by the debt token.
        uint8 debtDecimals;
        /// @notice Pool that lends the chosen debt token for settlement.
        address flashLender;
        /// @notice Market, token pair, and protection limits selected by the borrower.
        PositionProtectionConfig config;
        /// @notice Live Aave position and withdrawal permission used to assess this rule.
        Position position;
        /// @notice Flash loan premium in basis points at the quoted block.
        uint128 flashLoanFeeBps;
        /// @notice Oracle price of one whole collateral token in market reference units.
        uint256 collateralOraclePrice;
        /// @notice Oracle price of one whole debt token in the same market reference units.
        uint256 debtOraclePrice;
        /// @notice Value of other collateral at refreshed collateral factors, in 1e8 oracle units (V4).
        uint256 otherAdjustedCollateral;
        /// @notice Value of debt outside the selected reserve, in 1e8 oracle units (V4).
        uint256 otherDebt;
        /// @notice Selected debt token base units reserved for repayment rounding (V4).
        uint256 debtRoundingBuffer;
        /// @notice Hub cash limits how much collateral can be withdrawn, even when the borrower has supplied more (V4, token base units).
        uint256 collateralLiquidity;
    }

    /// @notice A CoW fill reduced the borrower's debt and satisfied the rule.
    /// @param collateralSpent Measured collateral debit after resupply or a wallet refund, in collateral base units.
    /// @param finalHF Health factor after Aave collected the loan repayment, scaled by 1e18.
    event ProtectionUsed(uint256 collateralSpent, uint256 finalHF);

    /// @notice A required deployment address is zero.
    error InvalidDeployment();
    /// @notice Only the borrower can enable or cancel protection.
    error BorrowerOnly();
    /// @notice The rule or its terms are invalid.
    error InvalidRule();
    /// @notice The order must expire in the future and within the rule's lifetime.
    error InvalidOrderExpiry();
    /// @notice The account must use the rule's supported collateral and debt reserves.
    error UnsupportedPosition();
    /// @notice The account is outside the interval between liquidation and the configured trigger.
    error IneligibleHealthFactor(uint256 healthFactor);
    /// @notice The borrower's live collateral allowance cannot cover the sale or collateral debit.
    error InsufficientCollateralAllowance();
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

    /// @notice Registers or updates a standing rule, including before the borrower opens a position or grants permission.
    /// @param settings Market, selected reserves and health factor thresholds.
    function registerProtection(PositionProtectionConfig calldata settings) external;

    /// @notice Reads the selected pair and the trigger from the same position snapshot.
    /// @return inputs Quote data from the active rule and Aave position.
    function quoteInputs() external view returns (PositionQuoteData memory inputs);

    /// @notice Cancels the borrower's position protection rule and removes its ComposableCoW order.
    /// @dev Re-enabling can authorize an unfilled, unexpired order that meets the new settings.
    function cancel() external;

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

    /// @notice Returns whether the Protector permits the handler to build the order.
    function isOrderEligible() external view returns (bool);
}

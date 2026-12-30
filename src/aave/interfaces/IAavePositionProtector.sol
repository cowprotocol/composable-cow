// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Sells collateral to repay one borrower's Aave debt.
/// @author CoW Foundation
interface IAavePositionProtector {
    /// @notice CoW checks the loan's trade only during Settling.
    enum LoanPhase {
        /// @notice No loan is open.
        Idle,
        /// @notice Aave can call back once with the expected loan data.
        InLoan,
        /// @notice Settlement checks the signature during the router call.
        Settling
    }

    /// @notice Aave balances and config for a sale.
    struct Position {
        /// @notice Debt still owed, in debt token base units.
        uint256 debt;
        /// @notice Collateral factor in basis points after the withdrawal.
        uint16 collateralFactorBps;
        /// @notice Approved withdrawal amount in collateral base units.
        uint256 allowance;
        /// @notice Account health factor, with 1 written as 1e18.
        uint256 healthFactor;
        /// @notice Collateral the position can sell now, in base units. Zero means no quote is available.
        uint256 collateralBalance;
        /// @notice Extra collateral for rounding, in base units.
        uint256 collateralDebitBuffer;
    }

    /// @notice Collateral and debt approved together for a V4 repayment.
    struct ReservePairV4 {
        uint256 collateralReserveId;
        uint256 debtReserveId;
    }

    /// @notice Underlying tokens the borrower approved together.
    struct TokenPair {
        IERC20 collateralToken;
        IERC20 debtToken;
    }

    /// @notice Market and sale limits the borrower chose.
    struct PositionProtectionConfig {
        /// @notice V3 Pool or V4 Spoke holding the borrower's position.
        address market;
        /// @notice Unix expiry time, or zero for no expiry.
        uint32 expiry;
        /// @notice Trigger at or below this health factor, with 1 written as 1e18.
        uint64 deleverageTriggerHF;
        /// @notice V4 can increase leverage at or above this health factor. Zero disables it.
        uint64 leverageTriggerHF;
        /// @notice Health factor the order must reach by its final fill, with 1 written as 1e18.
        uint64 targetHF;
        /// @notice Maximum discount when selling collateral or premium when buying it, in basis points.
        uint16 maxOraclePriceDiscountBps;
    }

    /// @notice Inputs the Watchtower uses to size a trade.
    struct PositionQuoteData {
        /// @notice Health factor at or below the trigger, even if a sale is unavailable.
        bool needsProtection;
        /// @notice Current config.
        PositionProtectionConfig config;
        /// @notice Tokens selected for this quote.
        TokenPair pair;
        /// @notice Aave balances, health factor and amount approved for withdrawal.
        Position position;
        /// @notice Oracle value of one whole collateral token in the market's reference units.
        uint256 collateralOraclePrice;
        /// @notice Collateral token decimal places.
        uint8 collateralDecimals;
        /// @notice Oracle value of one whole debt token in those same units.
        uint256 debtOraclePrice;
        /// @notice Debt token decimal places.
        uint8 debtDecimals;
        /// @notice Aave pool lending the debt token for this trade.
        address flashLender;
        /// @notice Flash loan fee at the quoted block, in basis points.
        uint128 flashLoanFeeBps;
    }

    /// @notice A fill reduced the borrower's debt and improved their health factor.
    /// @param collateralSpent Collateral taken minus what went back to the position or wallet, in base units.
    /// @param finalHF Health factor after Aave collects repayment, with 1 written as 1e18.
    event ProtectionUsed(uint256 collateralSpent, uint256 finalHF);

    /// @notice A required address was zero.
    error InvalidDeployment();
    /// @notice Only the borrower can register, change or cancel a config.
    error BorrowerOnly();
    /// @notice The config is missing, expired, locked or invalid.
    error InvalidConfig();
    /// @notice The order has expired or would stay open past the config's expiry.
    error InvalidOrderExpiry();
    /// @notice Unsupported token pair or too little collateral for the sale.
    error UnsupportedPosition();
    /// @notice The health factor missed the trigger or moved in the wrong direction.
    error IneligibleHealthFactor(uint256 healthFactor);
    /// @notice The borrower approved too little collateral for the sale or withdrawal.
    error InsufficientCollateralAllowance();
    /// @notice Request, callback or trade does not match the loan.
    error InvalidLoan();
    /// @notice The order buys too little debt token for the collateral spent at the allowed discount.
    error PriceBelowOracleFloor(uint256 proceeds, uint256 minimum);
    /// @notice The final fill left the health factor below target.
    error TargetHealthFactorMissed(uint256 healthFactor);
    /// @notice The oracle gave a price of zero.
    error InvalidOraclePrice();
    /// @notice The fill failed to reduce the selected variable debt.
    error DebtNotReduced();
    /// @notice Unexpected balance or allowance during settlement or repayment.
    error UnexpectedTokenMovement();

    /// @notice Returns the borrower's saved config, even after expiry.
    /// @return market V3 Pool or V4 Spoke, or zero if no config is registered.
    /// @return expiry Unix time when the config ends, or zero for no expiry.
    /// @return deleverageTriggerHF Health factor at or below which debt can be repaid, scaled by 1e18.
    /// @return leverageTriggerHF Health factor at or above which V4 can buy collateral, or zero.
    /// @return targetHF Minimum health factor at the final fill, scaled by 1e18.
    /// @return maxOraclePriceDiscountBps Largest allowed discount from the oracle price, in basis points.
    function config()
        external
        view
        returns (
            address market,
            uint32 expiry,
            uint64 deleverageTriggerHF,
            uint64 leverageTriggerHF,
            uint64 targetHF,
            uint16 maxOraclePriceDiscountBps
        );

    /// @notice Checks all approved pairs in registration order.
    /// @return inputs Config and position, plus prices and loan terms when a sale is possible.
    function quoteInputs() external view returns (PositionQuoteData[] memory inputs);

    /// @notice Clears the config and its CoW order, even after expiry or cancellation.
    /// @dev A later config can make an unexpired order eligible again, including its unfilled remainder.
    function cancel() external;

    /// @notice Uses Aave's loan to pay down debt, settle the trade and approve repayment.
    /// @param asset Debt token from Aave.
    /// @param principal Amount borrowed before fees.
    /// @param premium Fee for this loan.
    /// @param initiator Protector that requested the loan.
    /// @param data Original loan data, including the router's settlement call.
    /// @return accepted True when Aave can collect principal and fee.
    function executeOperation(address asset, uint256 principal, uint256 premium, address initiator, bytes calldata data)
        external
        returns (bool accepted);

    /// @notice Opens the Aave loan for the trade the router wants to settle.
    /// @param lender Aave pool lending the debt token.
    /// @param token Debt token requested.
    /// @param amount Requested flashloan amount before fees. For partial fills, we cap it based on the buy amount.
    /// @param callbackData Settlement call and remaining loans from the router.
    function flashLoanAndCallBack(address lender, address token, uint256 amount, bytes calldata callbackData)
        external;

    /// @notice Checks whether the borrower has a current config.
    /// @return True if the config is registered and has not expired.
    function isProtectionActive() external view returns (bool);

    /// @notice Reports whether the handler can build an order for this borrower.
    function isProtectionNeeded(address sellToken, address buyToken, uint32 validTo) external view returns (bool);
}

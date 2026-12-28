// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity >=0.8.0 <0.9.0;

/// @notice CoW flash-loan request and packed callback encoding.
library Loan {
    /// @notice One 32-byte amount and three packed 20-byte addresses.
    uint256 internal constant ENCODED_LOAN_BYTE_SIZE = 32 + 3 * 20;

    struct Data {
        /// @notice Principal requested in token base units.
        uint256 amount;
        /// @notice Contract called by the router to arrange the loan.
        address borrower;
        /// @notice Contract providing the funds.
        address lender;
        /// @notice Asset borrowed.
        address token;
    }
}

/// @notice CoW flash-loan router entry points used for a protected settlement.
interface IFlashLoanRouter {
    /// @notice Requests each loan before executing the supplied settlement call.
    function flashLoanAndSettle(Loan.Data[] calldata loans, bytes calldata settlement) external;

    /// @notice Continues the settlement with the exact payload received by the borrower.
    function borrowerCallBack(bytes calldata loansWithSettlement) external;
}

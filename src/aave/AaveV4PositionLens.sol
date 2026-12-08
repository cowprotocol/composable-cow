// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";
import {ReserveFlagsMap} from "aave-v4/src/spoke/libraries/ReserveFlagsMap.sol";
import {ISpoke, ReserveFlags} from "aave-v4/src/spoke/interfaces/ISpoke.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {SpokeUtils} from "aave-v4/src/spoke/libraries/SpokeUtils.sol";
import {IPriceOracle} from "aave-v4/src/spoke/interfaces/IPriceOracle.sol";

/// @notice Reads Aave V4 reserve and portfolio data for the V4 Protector.
library AaveV4PositionLens {
    /// @notice Portfolio values used to size a trade for the selected pair.
    struct PortfolioValues {
        /// @notice Oracle value of other enabled collateral after applying its refreshed factors, scaled by 1e8.
        uint256 otherAdjustedCollateral;
        /// @notice Oracle value of debt outside the selected reserve, scaled by 1e8.
        uint256 otherDebt;
        /// @notice Selected debt token base units allowed for share rounding during repayment.
        uint256 debtRoundingBuffer;
        /// @notice Underlying collateral available for withdrawal from the Hub, in token base units.
        uint256 collateralLiquidity;
        /// @notice Whether the other reserves permit a withdrawal at the proposed debit.
        bool canWithdraw;
    }

    /// @notice Checks whether the selected V4 collateral can be withdrawn and the selected debt repaid.
    /// @return eligible Both reserves permit the operation and the borrower uses them.
    /// @return collateralFactorBps Collateral factor applied when withdrawal refreshes the position.
    function selectedReserves(ISpoke spoke, address borrower, uint256 collateralId, uint256 debtId)
        external
        view
        returns (bool eligible, uint16 collateralFactorBps)
    {
        (bool collateralEnabled,) = spoke.getUserReserveStatus(collateralId, borrower);
        (, bool borrowing) = spoke.getUserReserveStatus(debtId, borrower);
        if (!collateralEnabled || !borrowing) return (false, 0);

        ISpoke.UserPosition memory supply = spoke.getUserPosition(collateralId, borrower);
        if (supply.suppliedShares == 0) return (false, 0);
        ISpoke.Reserve memory collateral = spoke.getReserve(collateralId);
        collateralFactorBps = spoke.getDynamicReserveConfig(collateralId, collateral.dynamicConfigKey).collateralFactor;
        // Current eligibility uses the saved factor. Sizing after withdrawal uses the refreshed factor.
        uint16 savedFactor = supply.dynamicConfigKey == collateral.dynamicConfigKey
            ? collateralFactorBps
            : spoke.getDynamicReserveConfig(collateralId, supply.dynamicConfigKey).collateralFactor;
        eligible = savedFactor != 0
            && _canOperateReserve(spoke, collateral, ReserveFlagsMap.PAUSED_MASK | ReserveFlagsMap.FROZEN_MASK)
            && _canOperateReserve(spoke, spoke.getReserve(debtId), ReserveFlagsMap.PAUSED_MASK);
    }

    /// @notice Values the other assets at their refreshed factors and checks withdrawal constraints.
    /// @param spoke Market holding this position.
    /// @param borrower Account whose collateral and debt are valued.
    /// @param collateralReserveId Collateral reserve priced separately by the quote.
    /// @param debtReserveId Debt reserve priced separately by the quote.
    /// @param maxDebit Maximum proposed withdrawal in collateral base units.
    /// @return values Remaining portfolio value, liquidity and withdrawal constraints.
    function otherPositionValues(
        ISpoke spoke,
        address borrower,
        uint256 collateralReserveId,
        uint256 debtReserveId,
        uint256 maxDebit
    ) external view returns (PortfolioValues memory values) {
        ISpoke.Reserve memory selected = spoke.getReserve(debtReserveId);
        // Partial repayment rounds premium up and restored drawn shares down.
        values.debtRoundingBuffer = selected.hub.previewRestoreByShares(selected.assetId, 1) + 1;
        selected = spoke.getReserve(collateralReserveId);
        values.collateralLiquidity = selected.hub.getAssetLiquidity(selected.assetId);
        bool hasInactiveDebt;
        uint256 count = spoke.getReserveCount();
        for (uint256 id; id < count; ++id) {
            (bool collateral, bool borrowing) = spoke.getUserReserveStatus(id, borrower);
            collateral = collateral && id != collateralReserveId;
            borrowing = borrowing && id != debtReserveId;
            if (!collateral && !borrowing) continue;
            ISpoke.Reserve memory reserve = spoke.getReserve(id);
            if (borrowing && !IHub(address(reserve.hub)).getSpokeConfig(reserve.assetId, address(spoke)).active) {
                hasInactiveDebt = true;
            }
            (uint256 adjusted, uint256 debt) = _reserveValues(spoke, borrower, id, reserve, collateral, borrowing);
            values.otherAdjustedCollateral += adjusted;
            values.otherDebt += debt;
        }
        values.canWithdraw =
            !hasInactiveDebt || _zeroPremiumAfterWithdrawal(spoke, borrower, collateralReserveId, maxDebit);
    }

    function _canOperateReserve(ISpoke spoke, ISpoke.Reserve memory reserve, uint8 blockedFlags)
        private
        view
        returns (bool)
    {
        if (ReserveFlags.unwrap(reserve.flags) & blockedFlags != 0) return false;
        IHub.SpokeConfig memory config = IHub(address(reserve.hub)).getSpokeConfig(reserve.assetId, address(spoke));
        // A zero add cap still permits withdrawal. Unused collateral can be returned to the borrower.
        return config.active && !config.halted;
    }

    /// @dev Withdrawal skips all debt Hub premium refreshes only if both old and new premiums are zero.
    /// Aave uses the lowest-risk collateral first. Bound its remaining value at the largest permitted debit,
    /// before crediting any repayment, since the quote has not selected a loan size yet.
    function _zeroPremiumAfterWithdrawal(ISpoke spoke, address borrower, uint256 collateralId, uint256 maxDebit)
        private
        view
        returns (bool)
    {
        if (spoke.getUserLastRiskPremium(borrower) != 0) return false;
        uint256 zeroRiskValue;
        bool hasRisk;
        uint256 count = spoke.getReserveCount();
        for (uint256 id; id < count; ++id) {
            (bool enabled,) = spoke.getUserReserveStatus(id, borrower);
            if (!enabled) continue;
            ISpoke.Reserve memory r = spoke.getReserve(id);
            if (spoke.getDynamicReserveConfig(id, r.dynamicConfigKey).collateralFactor == 0) continue;
            uint256 supplied = spoke.getUserSuppliedAssets(id, borrower);
            if (supplied == 0) continue;
            if (r.collateralRisk != 0) {
                hasRisk = true;
                continue;
            }
            if (id == collateralId) supplied = supplied > maxDebit ? supplied - maxDebit : 0;
            zeroRiskValue += SpokeUtils.toValue(supplied, r.decimals, IPriceOracle(spoke.ORACLE()).getReservePrice(id));
        }
        if (!hasRisk) return true;
        uint256 debtValueRay = spoke.getUserAccountData(borrower).totalDebtValueRay;
        return zeroRiskValue >= debtValueRay / 1e27 + (debtValueRay % 1e27 == 0 ? 0 : 1);
    }

    function _reserveValues(
        ISpoke spoke,
        address borrower,
        uint256 id,
        ISpoke.Reserve memory reserve,
        bool collateral,
        bool borrowing
    ) private view returns (uint256 adjusted, uint256 debt) {
        uint256 price = IPriceOracle(spoke.ORACLE()).getReservePrice(id);
        if (price == 0) revert IAavePositionProtector.InvalidOraclePrice();
        uint256 unit = 10 ** uint256(reserve.decimals);
        if (collateral) {
            uint256 cf = spoke.getDynamicReserveConfig(id, reserve.dynamicConfigKey).collateralFactor;
            uint256 supplied = spoke.getUserSuppliedAssets(id, borrower);
            adjusted = supplied * price * cf / (unit * 10_000);
        }
        if (borrowing) {
            uint256 value = spoke.getUserTotalDebt(id, borrower) * price;
            debt = value / unit + (value % unit == 0 ? 0 : 1);
        }
    }
}

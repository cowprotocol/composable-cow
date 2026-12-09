// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReserveConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";
import {DataTypes} from "aave-v3-origin/contracts/protocol/libraries/types/DataTypes.sol";
import {GPv2Settlement} from "cowprotocol/contracts/GPv2Settlement.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {IGiverPositionManager} from "aave-v4/src/position-manager/interfaces/IGiverPositionManager.sol";
import {IPositionManagerBase} from "aave-v4/src/position-manager/interfaces/IPositionManagerBase.sol";
import {ITakerPositionManager} from "aave-v4/src/position-manager/interfaces/ITakerPositionManager.sol";
import {IPriceOracle} from "aave-v4/src/spoke/interfaces/IPriceOracle.sol";
import {ReserveFlagsMap} from "aave-v4/src/spoke/libraries/ReserveFlagsMap.sol";
import {ISpoke, ReserveFlags} from "aave-v4/src/spoke/interfaces/ISpoke.sol";

import {IFlashLoanRouter} from "../../lib/flash-loan-router/src/interface/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {BaseAavePositionProtector} from "./BaseAavePositionProtector.sol";

/// @notice Protects one collateral and debt pair on a Spoke selected by the borrower.
contract AaveV4PositionProtector is BaseAavePositionProtector {
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;
    using SafeERC20 for IERC20;

    /// @notice Position manager that repays the borrower's debt.
    IGiverPositionManager internal immutable GIVER;

    /// @notice Position manager that withdraws approved collateral from the borrower.
    ITakerPositionManager internal immutable TAKER;

    /// @notice Reserve on the registered Spoke whose collateral the borrower allows this Protector to sell.
    uint256 public collateralReserveId;

    /// @notice Reserve on the registered Spoke whose debt this Protector repays for the borrower.
    uint256 public debtReserveId;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        GPv2Settlement settlement_,
        IPool flashLender_,
        IFlashLoanRouter router_,
        address borrower_,
        IGiverPositionManager giver_,
        ITakerPositionManager taker_
    ) BaseAavePositionProtector(handler_, registry, settlement_, flashLender_, router_, borrower_) {
        require(address(giver_).code.length != 0, InvalidDeployment());
        require(address(taker_).code.length != 0, InvalidDeployment());
        GIVER = giver_;
        TAKER = taker_;
    }

    /// @notice Registers a rule for the selected Spoke reserves.
    /// @param spoke Market that holds the borrower's position.
    /// @param collateralId Reserve whose collateral may be sold.
    /// @param debtId Reserve whose debt may be repaid.
    /// @param triggerHF Whole-position health factor at or below which the rule may act, scaled by 1e18.
    /// @param targetHF Minimum whole-position health factor after settlement, scaled by 1e18.
    /// @param maxOraclePriceDiscountBps Maximum discount to the oracle price, in basis points.
    /// @param expiry Unix expiry timestamp, or zero for no expiry.
    function registerProtection(
        ISpoke spoke,
        uint256 collateralId,
        uint256 debtId,
        uint64 triggerHF,
        uint64 targetHF,
        uint16 maxOraclePriceDiscountBps,
        uint32 expiry
    ) public {
        // Each manager must support the Spoke and have the borrower's permission to act on it.
        require(_managerEnabled(spoke, address(GIVER)) && _managerEnabled(spoke, address(TAKER)), UnsupportedPosition());

        collateralReserveId = collateralId;
        debtReserveId = debtId;

        super.registerProtection(
            PositionProtectionConfig(
                address(spoke),
                expiry,
                IERC20(spoke.getReserve(collateralId).underlying),
                triggerHF,
                IERC20(spoke.getReserve(debtId).underlying),
                targetHF,
                maxOraclePriceDiscountBps
            )
        );
    }

    /// @inheritdoc BaseAavePositionProtector
    /// @dev This overload updates the policy for the selected reserves. Use the reserve-ID overload to change the pair.
    function registerProtection(PositionProtectionConfig memory settings) public override {
        // This entry point has no reserve IDs, so it can only update the already selected pair.
        require(
            settings.market == config.market && settings.collateralToken == config.collateralToken
                && settings.debtToken == config.debtToken,
            UnsupportedPosition()
        );
        registerProtection(
            ISpoke(settings.market),
            collateralReserveId,
            debtReserveId,
            settings.triggerHF,
            settings.targetHF,
            settings.maxOraclePriceDiscountBps,
            settings.expiry
        );
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayDebt(PositionProtectionConfig storage config, uint256 repayment) internal override {
        IERC20 debt = config.debtToken;

        // Let Giver pull at most the amount being repaid.
        debt.forceApprove(address(GIVER), repayment);

        // Apply the payment to the borrower's selected debt reserve.
        GIVER.repayOnBehalfOf(config.market, debtReserveId, repayment, BORROWER);

        // Giver caps the payment at the outstanding debt. Revoke any unspent approval.
        if (debt.allowance(address(this), address(GIVER)) != 0) {
            debt.forceApprove(address(GIVER), 0);
        }
    }

    /// @inheritdoc BaseAavePositionProtector
    function _withdrawCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 spent)
    {
        ISpoke spoke = ISpoke(config.market);
        uint256 allowance = _withdrawAllowance(spoke);
        uint256 beforeAssets = _collateralBalance(spoke);

        (, uint256 received) = TAKER.withdrawOnBehalfOf(address(spoke), collateralReserveId, amount, BORROWER);

        // Reject a partial withdrawal because the order needs the full amount.
        if (received != amount) revert UnexpectedTokenMovement();

        // Share rounding can debit more than the payout, so check the actual debit.
        spent = beforeAssets - _collateralBalance(spoke);
        if (spent > allowance) revert InsufficientCollateralAllowance();
    }

    /// @inheritdoc BaseAavePositionProtector
    function _refundUnusedCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 refunded)
    {
        ISpoke spoke = ISpoke(config.market);
        IERC20 collateral = config.collateralToken;
        uint256 suppliedBefore = _collateralBalance(spoke);

        // Limit Giver to the tokens left over from this fill.
        collateral.forceApprove(address(GIVER), amount);

        // Return the unsold collateral to the same reserve it came from.
        try GIVER.supplyOnBehalfOf(address(spoke), collateralReserveId, amount, BORROWER) returns (
            uint256, uint256 assets
        ) {
            // The deposit must account for every unsold token.
            require(assets == amount, UnexpectedTokenMovement());

            // Remove any allowance left after the deposit.
            collateral.forceApprove(address(GIVER), 0);

            // Credit only the value added to the borrower's position, capped at the amount returned.
            return Math.min(_collateralBalance(spoke) - suppliedBefore, amount);
        } catch (bytes memory reason) {
            // Only a full deposit cap or an amount too small to buy one share permits a wallet refund.
            require(
                bytes4(reason) == IHub.AddCapExceeded.selector || bytes4(reason) == IHub.InvalidShares.selector,
                ResupplyFailed(reason)
            );
        }

        // Revoke the failed deposit approval and send the unsold tokens to the borrower.
        collateral.forceApprove(address(GIVER), 0);
        uint256 beforeRefund = collateral.balanceOf(BORROWER);
        collateral.safeTransfer(BORROWER, amount);

        // The wallet must receive the full refund and the failed deposit must leave the position untouched.
        require(
            collateral.balanceOf(BORROWER) - beforeRefund == amount && _collateralBalance(spoke) == suppliedBefore,
            UnexpectedTokenMovement()
        );
        return amount;
    }

    /// @inheritdoc BaseAavePositionProtector
    /// @dev Reports whole-account health even when the selected pair cannot be sold.
    function _position(PositionProtectionConfig storage config) internal view override returns (Position memory p) {
        ISpoke spoke = ISpoke(config.market);
        p.healthFactor = _healthFactor(address(spoke));

        // Check the selected pair before reading amounts for a sale.
        ISpoke.Reserve memory collateral = spoke.getReserve(collateralReserveId);
        bool eligible;
        (eligible, p.collateralFactorBps) = _selectedReserves(spoke, collateral);

        // Leave the sale balance at zero when either reserve or either manager cannot be used.
        if (!eligible || !_managerEnabled(spoke, address(GIVER)) || !_managerEnabled(spoke, address(TAKER))) return p;

        // Aave V4 repayment starts with a flash loan from the V3 lender.
        DataTypes.ReserveConfigurationMap memory reserve = FLASH_LENDER.getConfiguration(address(config.debtToken));
        if (!reserve.getActive() || reserve.getPaused() || !reserve.getFlashLoanEnabled()) return p;

        p.debt = _debtBalance(config);
        p.allowance = _withdrawAllowance(spoke);

        // Only expose a sale balance when the loan would be triggered and the borrower permits a withdrawal.
        if (p.debt == 0 || p.allowance == 0 || !_isInTriggerRange(p.healthFactor, config.triggerHF)) return p;

        p.collateralBalance = _collateralBalance(spoke);
        // Leave room for one share of rounding when sizing the sale.
        p.collateralDebitBuffer = collateral.hub.previewAddByShares(collateral.assetId, 1);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _healthFactor(address market) internal view override returns (uint256) {
        return ISpoke(market).getUserAccountData(BORROWER).healthFactor;
    }

    /// @inheritdoc BaseAavePositionProtector
    function _debtBalance(PositionProtectionConfig storage config) internal view override returns (uint256) {
        return ISpoke(config.market).getUserTotalDebt(debtReserveId, BORROWER);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _marketPrices(PositionProtectionConfig storage config)
        internal
        view
        override
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals)
    {
        ISpoke spoke = ISpoke(config.market);
        IPriceOracle oracle = IPriceOracle(spoke.ORACLE());

        // Read both whole-token prices from the same Spoke oracle.
        collateralPrice = oracle.getReservePrice(collateralReserveId);
        debtPrice = oracle.getReservePrice(debtReserveId);

        // The minimum exchange rate requires a positive price for both tokens.
        if (collateralPrice == 0 || debtPrice == 0) revert InvalidOraclePrice();

        // The oracle prices one whole token. Settlement amounts use the base units of each reserve.
        collateralDecimals = spoke.getReserve(collateralReserveId).decimals;
        debtDecimals = spoke.getReserve(debtReserveId).decimals;
    }

    /// @notice Reads the underlying value of the borrower's selected supply shares.
    /// @param spoke Market holding the selected collateral reserve.
    /// @return Supplied collateral in underlying token base units.
    function _collateralBalance(ISpoke spoke) internal view returns (uint256) {
        return spoke.getUserSuppliedAssets(collateralReserveId, BORROWER);
    }

    /// @notice Checks whether the selected V4 collateral can be withdrawn and the selected debt repaid.
    /// @param spoke Market where the borrower registered the pair.
    /// @param collateral Current configuration of the selected collateral reserve.
    /// @return eligible Whether this position and its reserves allow repayment, withdrawal and resupply.
    /// @return collateralFactorBps Collateral factor applied when withdrawal refreshes the position.
    function _selectedReserves(ISpoke spoke, ISpoke.Reserve memory collateral)
        internal
        view
        returns (bool eligible, uint16 collateralFactorBps)
    {
        (bool collateralEnabled,) = spoke.getUserReserveStatus(collateralReserveId, BORROWER);
        (, bool borrowing) = spoke.getUserReserveStatus(debtReserveId, BORROWER);
        // Both sides must belong to the borrower's active position.
        if (!collateralEnabled || !borrowing) return (false, 0);

        ISpoke.UserPosition memory supply = spoke.getUserPosition(collateralReserveId, BORROWER);
        // Enabling a reserve as collateral does not guarantee that it still holds shares.
        if (supply.suppliedShares == 0) return (false, 0);

        collateralFactorBps =
            spoke.getDynamicReserveConfig(collateralReserveId, collateral.dynamicConfigKey).collateralFactor;

        // Current eligibility uses the saved factor. Sizing after withdrawal uses the refreshed factor.
        uint16 savedFactor = supply.dynamicConfigKey == collateral.dynamicConfigKey
            ? collateralFactorBps
            : spoke.getDynamicReserveConfig(collateralReserveId, supply.dynamicConfigKey).collateralFactor;
        if (savedFactor == 0) return (false, collateralFactorBps);

        // Repayment allows frozen debt. Refunding unsold collateral requires an unfrozen collateral reserve.
        ISpoke.Reserve memory debt = spoke.getReserve(debtReserveId);
        uint8 blockedCollateralFlags = ReserveFlagsMap.PAUSED_MASK | ReserveFlagsMap.FROZEN_MASK;
        eligible = (ReserveFlags.unwrap(collateral.flags) & blockedCollateralFlags) == 0
            && (ReserveFlags.unwrap(debt.flags) & ReserveFlagsMap.PAUSED_MASK) == 0
            && _hubAllowsTransfers(spoke, collateral) && _hubAllowsTransfers(spoke, debt);
    }

    /// @notice Checks whether the Hub allows transfers for this reserve on the Spoke.
    /// @param spoke Market holding the reserve.
    /// @param reserve Reserve whose Hub permissions to check.
    /// @return True if the Spoke is active and transfers are allowed.
    function _hubAllowsTransfers(ISpoke spoke, ISpoke.Reserve memory reserve) internal view returns (bool) {
        IHub.SpokeConfig memory hubConfig = IHub(address(reserve.hub)).getSpokeConfig(reserve.assetId, address(spoke));
        return hubConfig.active && !hubConfig.halted;
    }

    /// @notice Checks borrower approval and manager registration for the selected Spoke.
    /// @param spoke Market holding the position.
    /// @param manager Giver or Taker position manager.
    /// @return True when the manager can act for the borrower on this Spoke.
    function _managerEnabled(ISpoke spoke, address manager) internal view returns (bool) {
        return spoke.isPositionManager(BORROWER, manager)
            && IPositionManagerBase(manager).isSpokeRegistered(address(spoke));
    }

    /// @notice Reads the current permission to withdraw the selected collateral.
    /// @param spoke Market holding the collateral reserve.
    /// @return Maximum amount Taker permits this Protector to withdraw, in collateral base units.
    function _withdrawAllowance(ISpoke spoke) internal view returns (uint256) {
        return TAKER.withdrawAllowance(address(spoke), collateralReserveId, BORROWER, address(this));
    }
}

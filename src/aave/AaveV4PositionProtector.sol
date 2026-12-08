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

    /// @notice Giver rejected a refund for a reason other than a full cap or a zero-share deposit.
    error ResupplyFailed(bytes reason);

    /// @notice Position manager that repays the borrower's debt.
    IGiverPositionManager private immutable GIVER;
    /// @notice Position manager that withdraws approved collateral from the borrower.
    ITakerPositionManager private immutable TAKER;

    uint256 public collateralReserveId;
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
    ) external {
        require(
            GIVER.isSpokeRegistered(address(spoke)) && TAKER.isSpokeRegistered(address(spoke)), UnsupportedPosition()
        );
        IERC20 collateral = IERC20(spoke.getReserve(collateralId).underlying);
        IERC20 debt = IERC20(spoke.getReserve(debtId).underlying);
        collateralReserveId = collateralId;
        debtReserveId = debtId;
        super.registerProtection(
            PositionProtectionConfig(
                address(spoke), expiry, collateral, triggerHF, debt, targetHF, maxOraclePriceDiscountBps
            )
        );
    }

    /// @inheritdoc BaseAavePositionProtector
    /// @dev This overload updates the policy for the selected reserves. Use the reserve-ID overload to change the pair.
    function registerProtection(PositionProtectionConfig memory settings) public override {
        require(
            settings.market == config.market && settings.collateralToken == config.collateralToken
                && settings.debtToken == config.debtToken,
            UnsupportedPosition()
        );
        super.registerProtection(settings);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayDebt(PositionProtectionConfig storage config, uint256 repayment) internal override {
        config.debtToken.forceApprove(address(GIVER), repayment);
        GIVER.repayOnBehalfOf(config.market, debtReserveId, repayment, BORROWER);
        if (config.debtToken.allowance(address(this), address(GIVER)) != 0) {
            config.debtToken.forceApprove(address(GIVER), 0);
        }
    }

    /// @inheritdoc BaseAavePositionProtector
    function _withdrawCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 spent)
    {
        uint256 allowance = _withdrawAllowance(config.market);
        uint256 beforeAssets = _collateralBalance(config);
        (, uint256 received) = TAKER.withdrawOnBehalfOf(config.market, collateralReserveId, amount, BORROWER);
        if (received != amount) revert UnexpectedTokenMovement();

        // A share burn can debit slightly more supplied assets than the underlying sent by Taker.
        spent = beforeAssets - _collateralBalance(config);
        if (spent > allowance) revert InsufficientCollateralAllowance();
    }

    /// @inheritdoc BaseAavePositionProtector
    function _refundUnusedCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 refunded)
    {
        IERC20 collateral = config.collateralToken;
        uint256 suppliedBefore = _collateralBalance(config);
        if (_resupply(config.market, collateral, amount)) {
            return Math.min(_collateralBalance(config) - suppliedBefore, amount);
        }

        uint256 beforeRefund = collateral.balanceOf(BORROWER);
        collateral.safeTransfer(BORROWER, amount);
        require(
            collateral.balanceOf(BORROWER) - beforeRefund == amount && _collateralBalance(config) == suppliedBefore,
            UnexpectedTokenMovement()
        );
        return amount;
    }

    /// @dev Only a deposit cap or a zero-share deposit permits a wallet refund.
    function _resupply(address market, IERC20 collateral, uint256 amount) private returns (bool supplied) {
        collateral.forceApprove(address(GIVER), amount);
        try GIVER.supplyOnBehalfOf(market, collateralReserveId, amount, BORROWER) returns (uint256, uint256 assets) {
            require(assets == amount, UnexpectedTokenMovement());
            supplied = true;
        } catch (bytes memory reason) {
            require(
                bytes4(reason) == IHub.AddCapExceeded.selector || bytes4(reason) == IHub.InvalidShares.selector,
                ResupplyFailed(reason)
            );
        }
        collateral.forceApprove(address(GIVER), 0);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _position(PositionProtectionConfig storage config) internal view override returns (Position memory p) {
        ISpoke spoke = ISpoke(config.market);
        p.healthFactor = _healthFactor(config.market);

        bool eligible;
        (eligible, p.collateralFactorBps) = _selectedReserves(spoke);
        // A fill needs two usable reserves and permission to both repay and withdraw.
        if (!eligible || !_managerEnabled(spoke, address(GIVER)) || !_managerEnabled(spoke, address(TAKER))) return p;

        DataTypes.ReserveConfigurationMap memory lenderConfig = FLASH_LENDER.getConfiguration(address(config.debtToken));
        // The lender must be able to lend the debt token.
        if (!lenderConfig.getActive() || lenderConfig.getPaused() || !lenderConfig.getFlashLoanEnabled()) return p;

        p.debt = _debtBalance(config);
        p.allowance = _withdrawAllowance(config.market);

        // Outside the trigger range, or without debt or permission, there is nothing to sell.
        if (p.debt == 0 || p.allowance == 0 || !_isInTriggerRange(p.healthFactor, config.triggerHF)) return p;

        p.collateralBalance = _collateralBalance(config);
        // Bound the withdrawal debit by the value of one share rounded up.
        ISpoke.Reserve memory reserve = spoke.getReserve(collateralReserveId);
        p.collateralDebitBuffer = reserve.hub.previewAddByShares(reserve.assetId, 1);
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

        collateralPrice = oracle.getReservePrice(collateralReserveId);
        debtPrice = oracle.getReservePrice(debtReserveId);
        // A missing price cannot establish a minimum sale price.
        if (collateralPrice == 0 || debtPrice == 0) revert InvalidOraclePrice();

        // Scale whole-token prices to the base units used by settlement.
        collateralDecimals = spoke.getReserve(collateralReserveId).decimals;
        debtDecimals = spoke.getReserve(debtReserveId).decimals;
    }

    /// @notice Reads the underlying value of the borrower's selected supply shares.
    /// @param config Spoke holding the collateral reserve.
    /// @return Supplied collateral in underlying token base units.
    function _collateralBalance(PositionProtectionConfig storage config) internal view returns (uint256) {
        return ISpoke(config.market).getUserSuppliedAssets(collateralReserveId, BORROWER);
    }

    /// @notice Checks whether the selected V4 collateral can be withdrawn and the selected debt repaid.
    /// @return eligible Both reserves permit the operation and the borrower uses them.
    /// @return collateralFactorBps Collateral factor applied when withdrawal refreshes the position.
    function _selectedReserves(ISpoke spoke) private view returns (bool eligible, uint16 collateralFactorBps) {
        (bool collateralEnabled,) = spoke.getUserReserveStatus(collateralReserveId, BORROWER);
        (, bool borrowing) = spoke.getUserReserveStatus(debtReserveId, BORROWER);
        if (!collateralEnabled || !borrowing) return (false, 0);

        ISpoke.UserPosition memory supply = spoke.getUserPosition(collateralReserveId, BORROWER);
        if (supply.suppliedShares == 0) return (false, 0);
        ISpoke.Reserve memory collateral = spoke.getReserve(collateralReserveId);
        collateralFactorBps =
            spoke.getDynamicReserveConfig(collateralReserveId, collateral.dynamicConfigKey).collateralFactor;
        // Current eligibility uses the saved factor. Sizing after withdrawal uses the refreshed factor.
        uint16 savedFactor = supply.dynamicConfigKey == collateral.dynamicConfigKey
            ? collateralFactorBps
            : spoke.getDynamicReserveConfig(collateralReserveId, supply.dynamicConfigKey).collateralFactor;
        eligible = savedFactor != 0
            && _canOperateReserve(spoke, collateral, ReserveFlagsMap.PAUSED_MASK | ReserveFlagsMap.FROZEN_MASK)
            && _canOperateReserve(spoke, spoke.getReserve(debtReserveId), ReserveFlagsMap.PAUSED_MASK);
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

    function _managerEnabled(ISpoke spoke, address manager) private view returns (bool) {
        return spoke.isPositionManager(BORROWER, manager)
            && IPositionManagerBase(manager).isSpokeRegistered(address(spoke));
    }

    function _withdrawAllowance(address spoke) private view returns (uint256) {
        return TAKER.withdrawAllowance(spoke, collateralReserveId, BORROWER, address(this));
    }
}

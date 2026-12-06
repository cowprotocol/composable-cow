// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {IGiverPositionManager} from "aave-v4/src/position-manager/interfaces/IGiverPositionManager.sol";
import {IPositionManagerBase} from "aave-v4/src/position-manager/interfaces/IPositionManagerBase.sol";
import {ITakerPositionManager} from "aave-v4/src/position-manager/interfaces/ITakerPositionManager.sol";
import {IPriceOracle} from "aave-v4/src/spoke/interfaces/IPriceOracle.sol";
import {ISpoke, ReserveFlags} from "aave-v4/src/spoke/interfaces/ISpoke.sol";
import {ReserveFlagsMap} from "aave-v4/src/spoke/libraries/ReserveFlagsMap.sol";

import {IFlashLoanRouter} from "../../lib/flash-loan-router/src/interface/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {AavePositionProtection} from "../types/AavePositionProtection.sol";
import {BaseAavePositionProtector} from "./BaseAavePositionProtector.sol";

/// @notice Protects one collateral and debt pair on a Spoke selected by the borrower.
contract AaveV4PositionProtector is BaseAavePositionProtector {
    using SafeERC20 for IERC20;

    /// @notice Position manager that repays the borrower's debt.
    IGiverPositionManager private immutable giver;
    /// @notice Position manager that withdraws approved collateral from the borrower.
    ITakerPositionManager private immutable taker;

    uint256 private collateralReserveId;
    uint256 private debtReserveId;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        IPool flashLender_,
        IFlashLoanRouter router_,
        address borrower_,
        IGiverPositionManager giver_,
        ITakerPositionManager taker_
    ) BaseAavePositionProtector(handler_, registry, flashLender_, router_, borrower_) {
        require(address(giver_).code.length != 0, InvalidDeployment());
        require(address(taker_).code.length != 0, InvalidDeployment());
        giver = giver_;
        taker = taker_;
    }

    /// @notice Enables protection with a fixed collateral cap and optional expiry (zero means no expiry).
    /// @param spoke Market that holds the borrower's position.
    /// @param collateralId Reserve whose collateral may be sold.
    /// @param debtId Reserve whose debt may be repaid.
    /// @param triggerHF Whole-position health factor at or below which the rule may act, scaled by 1e18.
    /// @param targetHF Minimum whole-position health factor after settlement, scaled by 1e18.
    /// @param maxOraclePriceDiscountBps Maximum discount to the oracle price, in basis points.
    /// @param cap Maximum collateral debit in underlying token base units.
    /// @param expiry Unix expiry timestamp, or zero for no expiry.
    function registerProtection(
        ISpoke spoke,
        uint256 collateralId,
        uint256 debtId,
        uint64 triggerHF,
        uint64 targetHF,
        uint16 maxOraclePriceDiscountBps,
        uint192 cap,
        uint32 expiry
    ) external {
        IERC20 collateral = IERC20(_reserve(spoke, collateralId).underlying);
        IERC20 debt = IERC20(_reserve(spoke, debtId).underlying);
        require(
            address(collateral) != address(0) && address(debt) != address(0) && collateral != debt,
            UnsupportedPosition()
        );

        collateralReserveId = collateralId;
        debtReserveId = debtId;
        require(cap <= _withdrawAllowance(address(spoke)), InsufficientCollateralAllowance());
        _registerProtection(
            PositionProtectionConfig(address(spoke), collateral, triggerHF, debt, targetHF, maxOraclePriceDiscountBps),
            cap,
            expiry
        );
    }

    /// @notice Quote the chosen pair with the remaining portfolio expressed in eight-decimal oracle value.
    /// @dev Every enabled collateral refreshes to its latest config on withdrawal. Round collateral down and debt up.
    /// @return inputs Selected pair, prices and current limits.
    /// @return otherAdjustedCollateral Risk-adjusted value of other collateral, scaled by 1e8.
    /// @return otherDebt Value of the other outstanding debt, scaled by 1e8.
    /// @return triggered Whether the active position is at or below its trigger, even if a trade is unavailable.
    /// @return positionOwner Borrower whose position is measured.
    /// @return debtRoundingBuffer Allowance for debt share rounding in debt token base units.
    /// @return collateralLiquidity Underlying collateral available in the Hub, in token base units.
    function portfolioQuoteInputs()
        external
        view
        returns (
            PositionQuoteData memory inputs,
            uint256 otherAdjustedCollateral,
            uint256 otherDebt,
            bool triggered,
            address positionOwner,
            uint256 debtRoundingBuffer,
            uint256 collateralLiquidity
        )
    {
        (inputs, triggered) = _quoteInputs();
        if (!inputs.canQuote) return (inputs, 0, 0, triggered, borrower, 0, 0);
        ISpoke spoke = ISpoke(inputs.config.market);
        AavePositionProtection.PortfolioValues memory values = AavePositionProtection(address(handler))
            .otherPositionValues(spoke, borrower, collateralReserveId, debtReserveId, inputs.allowance);
        inputs.canQuote = values.canWithdraw;
        return (
            inputs,
            values.otherAdjustedCollateral,
            values.otherDebt,
            triggered,
            borrower,
            values.debtRoundingBuffer,
            values.collateralLiquidity
        );
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayDebt(PositionProtectionConfig storage config, uint256 repayment) internal override {
        config.debtToken.forceApprove(address(giver), repayment);
        giver.repayOnBehalfOf(config.market, debtReserveId, repayment, borrower);
        config.debtToken.forceApprove(address(giver), 0);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _withdrawCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 spent)
    {
        uint256 allowance = _withdrawAllowance(config.market);
        uint256 beforeAssets = _collateralBalance(config);
        (, uint256 received) = taker.withdrawOnBehalfOf(config.market, collateralReserveId, amount, borrower);
        if (received != amount) revert UnexpectedTokenMovement();

        // A share burn can debit slightly more supplied assets than the underlying sent by Taker.
        spent = beforeAssets - _collateralBalance(config);
        if (spent > allowance) revert InsufficientCollateralAllowance();
    }

    /// @inheritdoc BaseAavePositionProtector
    function _restoreCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 restored)
    {
        ISpoke.Reserve memory reserve = _reserve(ISpoke(config.market), collateralReserveId);
        IERC20 collateral = config.collateralToken;
        uint256 suppliedBefore = _collateralBalance(config);
        if (reserve.hub.previewAddByAssets(reserve.assetId, amount) != 0) {
            collateral.forceApprove(address(giver), amount);
            try giver.supplyOnBehalfOf(config.market, collateralReserveId, amount, borrower) returns (
                uint256, uint256 supplied
            ) {
                if (supplied != amount) revert UnexpectedTokenMovement();
                collateral.forceApprove(address(giver), 0);
                uint256 credit = _collateralBalance(config) - suppliedBefore;
                return Math.min(credit, amount);
            } catch (bytes memory reason) {
                // The withdrawal normally frees capacity. A reduced add cap can still prevent a refund to the position.
                if (bytes4(reason) != IHub.AddCapExceeded.selector) {
                    assembly ("memory-safe") {
                        revert(add(reason, 32), mload(reason))
                    }
                }
                collateral.forceApprove(address(giver), 0);
            }
        }
        uint256 beforeRefund = collateral.balanceOf(borrower);
        collateral.safeTransfer(borrower, amount);
        require(
            collateral.balanceOf(borrower) - beforeRefund == amount && _collateralBalance(config) == suppliedBefore,
            UnexpectedTokenMovement()
        );
        return amount;
    }

    /// @inheritdoc BaseAavePositionProtector
    function _position(PositionProtectionConfig storage config, bool forQuote)
        internal
        view
        override
        returns (Position memory p)
    {
        ISpoke spoke = ISpoke(config.market);
        {
            ISpoke.UserAccountData memory account = spoke.getUserAccountData(borrower);
            p.healthFactor = account.healthFactor;

            (bool collateralEnabled,) = spoke.getUserReserveStatus(collateralReserveId, borrower);
            (, bool borrowing) = spoke.getUserReserveStatus(debtReserveId, borrower);
            if (!collateralEnabled || !borrowing) return p;
        }

        ISpoke.UserPosition memory supply = spoke.getUserPosition(collateralReserveId, borrower);
        if (supply.suppliedShares == 0) return p;
        ISpoke.Reserve memory reserve = _reserve(spoke, collateralReserveId);
        uint32 latest = reserve.dynamicConfigKey;
        p.collateralFactorBps = spoke.getDynamicReserveConfig(collateralReserveId, latest).collateralFactor;
        // The current HF uses the position's saved factor. Withdrawal refreshes it to the latest one.
        uint32 saved = supply.dynamicConfigKey;
        if (
            (
                saved == latest
                    ? p.collateralFactorBps
                    : spoke.getDynamicReserveConfig(collateralReserveId, saved).collateralFactor
            ) == 0
        ) {
            return p;
        }

        if (!_managerEnabled(spoke, address(giver)) || !_managerEnabled(spoke, address(taker))) return p;
        if (
            !_canOperateReserve(spoke, reserve, true)
                || !_canOperateReserve(spoke, _reserve(spoke, debtReserveId), false)
        ) return p;
        if (!_isFlashLoanEnabled(flashLender.getConfiguration(address(config.debtToken)))) return p;
        p.debt = _debtBalance(config);
        p.allowance = _withdrawAllowance(config.market);

        // Read the balance and rounding buffer only for quotes that pass these checks.
        if (forQuote && _canQuote(p, config)) {
            p.collateralBalance = _collateralBalance(config);
            // Bound the withdrawal debit by the value of one share rounded up.
            p.collateralDebitBuffer = reserve.hub.previewAddByShares(reserve.assetId, 1);
        }
    }

    /// @inheritdoc BaseAavePositionProtector
    function _healthFactor(PositionProtectionConfig storage config) internal view override returns (uint256) {
        return ISpoke(config.market).getUserAccountData(borrower).healthFactor;
    }

    /// @inheritdoc BaseAavePositionProtector
    function _debtBalance(PositionProtectionConfig storage config) internal view override returns (uint256) {
        return ISpoke(config.market).getUserTotalDebt(debtReserveId, borrower);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _marketPrices(PositionProtectionConfig storage config)
        internal
        view
        override
        returns (uint256, uint256, uint8, uint8)
    {
        ISpoke spoke = ISpoke(config.market);
        IPriceOracle oracle = IPriceOracle(spoke.ORACLE());
        uint256 collateralPrice = oracle.getReservePrice(collateralReserveId);
        uint256 debtPrice = oracle.getReservePrice(debtReserveId);
        if (collateralPrice == 0 || debtPrice == 0) revert InvalidOraclePrice();
        return (
            collateralPrice,
            debtPrice,
            _reserve(spoke, collateralReserveId).decimals,
            _reserve(spoke, debtReserveId).decimals
        );
    }

    function _collateralBalance(PositionProtectionConfig storage config) internal view returns (uint256) {
        return ISpoke(config.market).getUserSuppliedAssets(collateralReserveId, borrower);
    }

    function _managerEnabled(ISpoke spoke, address manager) private view returns (bool) {
        return spoke.isPositionManager(borrower, manager)
            && IPositionManagerBase(manager).isSpokeRegistered(address(spoke));
    }

    function _reserve(ISpoke spoke, uint256 id) private view returns (ISpoke.Reserve memory) {
        return spoke.getReserve(id);
    }

    function _canOperateReserve(ISpoke spoke, ISpoke.Reserve memory reserve, bool collateral)
        private
        view
        returns (bool)
    {
        uint8 flags = ReserveFlags.unwrap(reserve.flags);
        if ((flags & ReserveFlagsMap.PAUSED_MASK) != 0) return false;
        if (collateral && (flags & ReserveFlagsMap.FROZEN_MASK) != 0) return false;
        IHub.SpokeConfig memory config = IHub(address(reserve.hub)).getSpokeConfig(reserve.assetId, address(spoke));
        // A zero add cap still permits withdrawal. Unused collateral can be returned to the borrower.
        return config.active && !config.halted;
    }

    function _withdrawAllowance(address spoke) private view returns (uint256) {
        return taker.withdrawAllowance(spoke, collateralReserveId, borrower, address(this));
    }
}

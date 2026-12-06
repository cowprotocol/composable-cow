// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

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

    /// @notice Protects the position up to its current withdrawal allowance until cancelled or filled.
    function registerProtection(
        ISpoke spoke,
        uint256 collateralId,
        uint256 debtId,
        uint64 triggerHF,
        uint64 targetHF,
        uint16 maxOraclePriceDiscountBps
    ) external returns (bytes32 id) {
        return _enableProtection(
            spoke, collateralId, debtId, triggerHF, targetHF, maxOraclePriceDiscountBps, type(uint256).max, 0
        );
    }

    /// @notice Enables protection with a fixed collateral cap and optional expiry (zero means no expiry).
    function registerProtection(
        ISpoke spoke,
        uint256 collateralId,
        uint256 debtId,
        uint64 triggerHF,
        uint64 targetHF,
        uint16 maxOraclePriceDiscountBps,
        uint192 cap,
        uint32 expiry
    ) external returns (bytes32 id) {
        return _enableProtection(
            spoke, collateralId, debtId, triggerHF, targetHF, maxOraclePriceDiscountBps, cap, expiry
        );
    }

    function _enableProtection(
        ISpoke spoke,
        uint256 collateralId,
        uint256 debtId,
        uint64 triggerHF,
        uint64 targetHF,
        uint16 maxOraclePriceDiscountBps,
        uint256 cap,
        uint32 expiry
    ) private returns (bytes32) {
        IERC20 collateral = IERC20(_reserve(spoke, collateralId).underlying);
        IERC20 debt = IERC20(_reserve(spoke, debtId).underlying);
        require(
            address(collateral) != address(0) && address(debt) != address(0) && collateral != debt,
            UnsupportedPosition()
        );

        collateralReserveId = collateralId;
        debtReserveId = debtId;
        uint256 allowance = _withdrawAllowance(address(spoke));
        if (cap == type(uint256).max) cap = allowance > type(uint192).max ? type(uint192).max : allowance;
        require(cap <= allowance, InsufficientCollateralAllowance());
        return _registerProtection(
            PositionProtectionConfig(address(spoke), collateral, triggerHF, debt, targetHF, maxOraclePriceDiscountBps),
            uint192(cap),
            expiry
        );
    }

    /// @notice Legacy pair-only planners may quote only positions they understand.
    function quoteInputs(bytes32 setupId) public view override returns (PositionQuoteData memory inputs) {
        inputs = super.quoteInputs(setupId);
        if (inputs.canQuote) {
            ISpoke.UserAccountData memory account = ISpoke(inputs.config.market).getUserAccountData(borrower);
            inputs.canQuote = account.activeCollateralCount == 1 && account.borrowCount == 1;
        }
    }

    /// @notice Quote the chosen pair with the remaining portfolio expressed in eight-decimal oracle value.
    /// @dev Every enabled collateral refreshes to its latest config on withdrawal. Round collateral down and debt up.
    function quoteInputsV4(bytes32 setupId)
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
        inputs = super.quoteInputs(setupId);
        if (!inputs.active) return (inputs, 0, 0, false, borrower, 0, 0);
        ISpoke spoke = ISpoke(inputs.config.market);
        if (!inputs.canQuote) {
            return
                (
                    inputs,
                    0,
                    0,
                    spoke.getUserAccountData(borrower).healthFactor <= inputs.config.triggerHF,
                    borrower,
                    0,
                    0
                );
        }
        AavePositionProtection.PortfolioValues memory values = AavePositionProtection(address(handler))
            .otherPositionValues(spoke, borrower, collateralReserveId, debtReserveId, inputs.allowance);
        inputs.canQuote = values.canWithdraw;
        return (
            inputs,
            values.otherAdjustedCollateral,
            values.otherDebt,
            true,
            borrower,
            values.debtRoundingBuffer,
            values.collateralLiquidity
        );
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
            (saved == latest
                        ? p.collateralFactorBps
                        : spoke.getDynamicReserveConfig(collateralReserveId, saved).collateralFactor) == 0
        ) {
            return p;
        }

        if (!_managerEnabled(spoke, address(giver)) || !_managerEnabled(spoke, address(taker))) return p;
        if (
            !_canOperateReserve(spoke, reserve, true)
                || !_canOperateReserve(spoke, _reserve(spoke, debtReserveId), false)
        ) return p;
        if (!_flashLoanAvailable(flashLender.getConfiguration(address(config.debtToken)))) return p;
        p.debt = _debtBalance(config);
        p.allowance = _withdrawAllowance(config.market);

        // Read the balance and rounding buffer only for quotes that pass these checks.
        if (forQuote && _canQuote(p, config)) {
            p.collateralBalance = _collateralBalance(config);
            // Bound the withdrawal debit by the value of one share rounded up.
            p.collateralDebitBuffer = reserve.hub.previewAddByShares(reserve.assetId, 1);
        }
    }

    function _managerEnabled(ISpoke spoke, address manager) private view returns (bool) {
        return
            spoke.isPositionManager(borrower, manager)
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

    /// @inheritdoc BaseAavePositionProtector
    function _healthFactor(PositionProtectionConfig storage config) internal view override returns (uint256) {
        return ISpoke(config.market).getUserAccountData(borrower).healthFactor;
    }

    /// @inheritdoc BaseAavePositionProtector
    function _debtBalance(PositionProtectionConfig storage config) internal view override returns (uint256) {
        return ISpoke(config.market).getUserTotalDebt(debtReserveId, borrower);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repaymentSpender(PositionProtectionConfig storage) internal view override returns (address) {
        return address(giver);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayDebt(PositionProtectionConfig storage config, uint256 repayment) internal override {
        giver.repayOnBehalfOf(config.market, debtReserveId, repayment, borrower);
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
    function _collateralBalance(PositionProtectionConfig storage config) internal view override returns (uint256) {
        return ISpoke(config.market).getUserSuppliedAssets(collateralReserveId, borrower);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _restoreCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 walletRefund)
    {
        ISpoke.Reserve memory reserve = _reserve(ISpoke(config.market), collateralReserveId);
        IERC20 collateral = config.collateralToken;
        if (reserve.hub.previewAddByAssets(reserve.assetId, amount) != 0) {
            collateral.forceApprove(address(giver), amount);
            try giver.supplyOnBehalfOf(config.market, collateralReserveId, amount, borrower) returns (
                uint256, uint256 supplied
            ) {
                if (supplied != amount) revert UnexpectedTokenMovement();
                collateral.forceApprove(address(giver), 0);
                return 0;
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
        return collateral.balanceOf(borrower) - beforeRefund;
    }

    function _withdrawAllowance(address spoke) private view returns (uint256) {
        return taker.withdrawAllowance(spoke, collateralReserveId, borrower, address(this));
    }
}

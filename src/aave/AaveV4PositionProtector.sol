// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {IGiverPositionManager} from "aave-v4/src/position-manager/interfaces/IGiverPositionManager.sol";
import {IPositionManagerBase} from "aave-v4/src/position-manager/interfaces/IPositionManagerBase.sol";
import {ITakerPositionManager} from "aave-v4/src/position-manager/interfaces/ITakerPositionManager.sol";
import {IPriceOracle} from "aave-v4/src/spoke/interfaces/IPriceOracle.sol";
import {ReserveFlagsMap} from "aave-v4/src/spoke/libraries/ReserveFlagsMap.sol";
import {ISpoke, ReserveFlags} from "aave-v4/src/spoke/interfaces/ISpoke.sol";

import {IAaveFlashLender} from "../vendored/IAaveFlashLender.sol";
import {IFlashLoanRouter} from "../vendored/IFlashLoanRouter.sol";
import {CoWSettlement} from "../vendored/CoWSettlement.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {BaseAavePositionProtector} from "./BaseAavePositionProtector.sol";

/// @notice Sells the borrower's chosen collateral to repay their chosen debt on one Spoke.
/// @author CoW Foundation
contract AaveV4PositionProtector is BaseAavePositionProtector {
    using SafeERC20 for IERC20;

    // V3 uses bit 56 for active, 60 for paused and 63 for flash loans.
    uint256 internal constant FLASH_LOAN_ALLOWED = (1 << 56) | (1 << 63);
    uint256 internal constant FLASH_LOAN_FLAGS = FLASH_LOAN_ALLOWED | (1 << 60);

    /// @notice The oracle gave a price of zero.
    error InvalidOraclePrice();

    /// @notice The deposit failed and the borrower cannot get a wallet refund.
    error ResupplyFailed(bytes reason);

    /// @notice Manager that pays back debt for the borrower.
    IGiverPositionManager internal immutable GIVER;

    /// @notice Manager that takes out collateral with the borrower's approval.
    ITakerPositionManager internal immutable TAKER;

    /// @notice Reserve ID for the collateral the borrower agreed to sell.
    uint256 public collateralReserveId;

    /// @notice Reserve ID for the debt to pay back.
    uint256 public debtReserveId;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        CoWSettlement settlement_,
        IAaveFlashLender flashLender_,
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

    /// @notice Saves the borrower's rule for this pair.
    /// @param spoke Where the borrower holds the position.
    /// @param collateralId ID of the reserve to sell from.
    /// @param debtId ID of the reserve to repay.
    /// @param triggerHF Protection can start at or below this account health factor (1 is written as 1e18).
    /// @param targetHF Lowest account health factor allowed after the sale (1 is written as 1e18).
    /// @param maxOraclePriceDiscountBps How far below the oracle price the sale can go, in basis points.
    /// @param expiry Unix time when the rule ends, or zero to keep it open.
    function registerProtection(
        ISpoke spoke,
        uint256 collateralId,
        uint256 debtId,
        uint64 triggerHF,
        uint64 targetHF,
        uint16 maxOraclePriceDiscountBps,
        uint32 expiry
    ) external onlyBorrower whenIdle {
        // The borrower must approve both managers, and both must accept this Spoke.
        require(_managerEnabled(spoke, address(GIVER)) && _managerEnabled(spoke, address(TAKER)), UnsupportedPosition());

        collateralReserveId = collateralId;
        debtReserveId = debtId;

        _registerProtection(
            PositionProtectionConfig(
                address(spoke),
                expiry,
                IERC20(_reserve(spoke, collateralId).underlying),
                triggerHF,
                IERC20(_reserve(spoke, debtId).underlying),
                targetHF,
                maxOraclePriceDiscountBps
            )
        );
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayPositionDebt(PositionProtectionConfig memory config, uint256 repayment) internal override {
        IERC20 debt = config.debtToken;

        // Let Giver take up to this payment.
        debt.forceApprove(address(GIVER), repayment);

        // Pay back the debt the borrower chose.
        GIVER.repayOnBehalfOf(config.market, debtReserveId, repayment, BORROWER);

        // Giver may take less if the borrower owes less, so clear any approval left over.
        if (debt.allowance(address(this), address(GIVER)) != 0) {
            debt.forceApprove(address(GIVER), 0);
        }
    }

    /// @inheritdoc BaseAavePositionProtector
    function _withdrawCollateral(PositionProtectionConfig memory config, uint256 amount)
        internal
        override
        returns (uint256 spent)
    {
        ISpoke spoke = ISpoke(config.market);
        uint256 allowance = _withdrawAllowance(spoke);
        uint256 beforeAssets = _collateralBalance(spoke);

        // Ask Taker for the most collateral this order can sell.
        (, uint256 received) = TAKER.withdrawOnBehalfOf(address(spoke), collateralReserveId, amount, BORROWER);

        // A smaller withdrawal cannot cover the order.
        if (received != amount) revert UnexpectedTokenMovement();

        // Rounding can cost the borrower more than the tokens we receive.
        spent = beforeAssets - _collateralBalance(spoke);
        // Count that extra cost against the borrower's limit.
        if (spent > allowance) revert InsufficientCollateralAllowance();
    }

    /// @inheritdoc BaseAavePositionProtector
    function _refundUnusedCollateral(PositionProtectionConfig memory config, uint256 amount)
        internal
        override
        returns (uint256 refunded)
    {
        ISpoke spoke = ISpoke(config.market);
        IERC20 collateral = config.collateralToken;
        uint256 suppliedBefore = _collateralBalance(spoke);

        // Giver can take only what the sale left over.
        collateral.forceApprove(address(GIVER), amount);

        // Put the rest back where the borrower supplied it.
        try GIVER.supplyOnBehalfOf(address(spoke), collateralReserveId, amount, BORROWER) returns (
            uint256, uint256 assets
        ) {
            // The whole deposit must go through.
            require(assets == amount, UnexpectedTokenMovement());

            // Close Giver's approval after the deposit.
            collateral.forceApprove(address(GIVER), 0);

            // Count what the position gained, up to the amount we put back.
            return Math.min(_collateralBalance(spoke) - suppliedBefore, amount);
        } catch (bytes memory reason) {
            // Pay the wallet only if the cap blocks the deposit or the refund is too small for one share.
            require(
                bytes4(reason) == IHub.AddCapExceeded.selector || bytes4(reason) == IHub.InvalidShares.selector,
                ResupplyFailed(reason)
            );
        }

        // Close Giver's approval before paying the borrower's wallet.
        collateral.forceApprove(address(GIVER), 0);
        uint256 beforeRefund = _balance(collateral, BORROWER);
        collateral.safeTransfer(BORROWER, amount);

        // The wallet must get it all and the Aave balance must stay the same.
        require(
            _balance(collateral, BORROWER) - beforeRefund == amount && _collateralBalance(spoke) == suppliedBefore,
            UnexpectedTokenMovement()
        );
        return amount;
    }

    /// @inheritdoc BaseAavePositionProtector
    /// @dev Always report the health factor for the whole account.
    function _position(PositionProtectionConfig memory config) internal view override returns (Position memory p) {
        ISpoke spoke = ISpoke(config.market);
        p.healthFactor = _healthFactor(address(spoke));

        uint256 debt = _debtBalance(config);
        if (debt == 0) return p;

        ISpoke.Reserve memory collateral = _reserve(spoke, collateralReserveId);
        bool eligible;
        (eligible, p.collateralFactorBps) = _selectedReserves(spoke, collateral);

        // Skip the sale if either reserve or manager blocks it.
        if (!eligible || !_managerEnabled(spoke, address(GIVER)) || !_managerEnabled(spoke, address(TAKER))) return p;

        // The V3 pool must let us borrow this debt token in a flash loan.
        uint256 flags = FLASH_LENDER.getConfiguration(address(config.debtToken));
        if ((flags & FLASH_LOAN_FLAGS) != FLASH_LOAN_ALLOWED) return p;

        p.debt = debt;
        p.allowance = _withdrawAllowance(spoke);

        // Skip the sale if the withdrawal limit is zero or the health factor is outside the trigger range.
        if (p.allowance == 0 || !_isInTriggerRange(p.healthFactor, config.triggerHF)) return p;

        p.collateralBalance = _collateralBalance(spoke);
        // Leave one share for rounding.
        p.collateralDebitBuffer = collateral.hub.previewAddByShares(collateral.assetId, 1);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _healthFactor(address market) internal view override returns (uint256) {
        return ISpoke(market).getUserAccountData(BORROWER).healthFactor;
    }

    /// @inheritdoc BaseAavePositionProtector
    function _debtBalance(PositionProtectionConfig memory config) internal view override returns (uint256) {
        return ISpoke(config.market).getUserTotalDebt(debtReserveId, BORROWER);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _marketPrices(PositionProtectionConfig memory config)
        internal
        view
        override
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals)
    {
        ISpoke spoke = ISpoke(config.market);
        IPriceOracle oracle = IPriceOracle(spoke.ORACLE());

        // Read the price of one whole token on each side of the sale.
        collateralPrice = oracle.getReservePrice(collateralReserveId);
        debtPrice = oracle.getReservePrice(debtReserveId);

        // Both prices must be above zero to set the sale limit.
        if (collateralPrice == 0 || debtPrice == 0) revert InvalidOraclePrice();

        // With 6 decimals, the order writes 1 token as 1,000,000 units.
        collateralDecimals = _reserve(spoke, collateralReserveId).decimals;
        debtDecimals = _reserve(spoke, debtReserveId).decimals;
    }

    /// @notice Returns how much collateral the borrower's shares are worth in tokens.
    /// @param spoke Where the borrower supplied the collateral.
    /// @return Balance in the token's smallest units.
    function _collateralBalance(ISpoke spoke) internal view returns (uint256) {
        return spoke.getUserSuppliedAssets(collateralReserveId, BORROWER);
    }

    /// @notice Checks whether the pair allows repayment, withdrawal and a deposit of unsold collateral.
    /// @param spoke Where the borrower holds the pair.
    /// @param collateral Reserve the borrower sells from.
    /// @return eligible True if both reserves and the borrower's collateral pass these checks.
    /// @return collateralFactorBps Factor Aave uses after withdrawal, in basis points.
    function _selectedReserves(ISpoke spoke, ISpoke.Reserve memory collateral)
        internal
        view
        returns (bool eligible, uint16 collateralFactorBps)
    {
        (bool collateralEnabled,) = spoke.getUserReserveStatus(collateralReserveId, BORROWER);
        // The borrower must turn on collateral for this reserve.
        if (!collateralEnabled) return (false, 0);

        ISpoke.UserPosition memory supply = spoke.getUserPosition(collateralReserveId, BORROWER);
        // That setting can stay on with no shares left.
        if (supply.suppliedShares == 0) return (false, 0);

        collateralFactorBps =
            spoke.getDynamicReserveConfig(collateralReserveId, collateral.dynamicConfigKey).collateralFactor;

        // Check the saved factor now and use the latest factor to size the sale.
        uint16 savedFactor = supply.dynamicConfigKey == collateral.dynamicConfigKey
            ? collateralFactorBps
            : spoke.getDynamicReserveConfig(collateralReserveId, supply.dynamicConfigKey).collateralFactor;
        if (savedFactor == 0) return (false, collateralFactorBps);

        // Aave accepts repayments on frozen debt but blocks deposits of frozen collateral.
        ISpoke.Reserve memory debt = _reserve(spoke, debtReserveId);
        uint8 blockedCollateralFlags = ReserveFlagsMap.PAUSED_MASK | ReserveFlagsMap.FROZEN_MASK;
        eligible = (ReserveFlags.unwrap(collateral.flags) & blockedCollateralFlags) == 0
            && (ReserveFlags.unwrap(debt.flags) & ReserveFlagsMap.PAUSED_MASK) == 0
            && _hubAllowsTransfers(spoke, collateral) && _hubAllowsTransfers(spoke, debt);
    }

    /// @notice Checks if the Hub lets the Spoke move this asset.
    /// @param spoke Spoke that uses the Hub.
    /// @param reserve Reserve for this asset.
    /// @return True if the Spoke is active and transfers are open.
    function _hubAllowsTransfers(ISpoke spoke, ISpoke.Reserve memory reserve) internal view returns (bool) {
        IHub.SpokeConfig memory hubConfig = IHub(address(reserve.hub)).getSpokeConfig(reserve.assetId, address(spoke));
        return hubConfig.active && !hubConfig.halted;
    }

    /// @notice Checks if the manager can use the borrower's position.
    /// @param spoke Where the borrower holds the position.
    /// @param manager Manager to check (Giver or Taker).
    /// @return True if the borrower allows the manager and the manager accepts the Spoke.
    function _managerEnabled(ISpoke spoke, address manager) internal view returns (bool) {
        return spoke.isPositionManager(BORROWER, manager)
            && IPositionManagerBase(manager).isSpokeRegistered(address(spoke));
    }

    /// @notice Reads the withdrawal limit the borrower gave this Protector.
    /// @param spoke Where the borrower supplied the collateral.
    /// @return How much Taker lets the Protector take out, in the token's smallest units.
    function _withdrawAllowance(ISpoke spoke) internal view returns (uint256) {
        return TAKER.withdrawAllowance(address(spoke), collateralReserveId, BORROWER, address(this));
    }

    /// @notice Reads the current reserve from the spoke.
    /// @param spoke Spoke holding the reserve.
    /// @param id Reserve ID in that spoke.
    /// @return Current reserve data.
    function _reserve(ISpoke spoke, uint256 id) internal view returns (ISpoke.Reserve memory) {
        return spoke.getReserve(id);
    }
}

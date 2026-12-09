// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IPoolAddressesProvider} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProvider.sol";
import {IPoolAddressesProviderRegistry} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProviderRegistry.sol";
import {IPriceOracleGetter} from "aave-v3-origin/contracts/interfaces/IPriceOracleGetter.sol";
import {IScaledBalanceToken} from "aave-v3-origin/contracts/interfaces/IScaledBalanceToken.sol";
import {ReserveConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";
import {Errors} from "aave-v3-origin/contracts/protocol/libraries/helpers/Errors.sol";
import {TokenMath} from "aave-v3-origin/contracts/protocol/libraries/helpers/TokenMath.sol";
import {WadRayMath} from "aave-v3-origin/contracts/protocol/libraries/math/WadRayMath.sol";
import {DataTypes} from "aave-v3-origin/contracts/protocol/libraries/types/DataTypes.sol";

import {IAaveFlashLender} from "../vendored/IAaveFlashLender.sol";
import {IFlashLoanRouter} from "../vendored/IFlashLoanRouter.sol";
import {CoWSettlement} from "../vendored/CoWSettlement.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {BaseAavePositionProtector} from "./BaseAavePositionProtector.sol";

/// @notice Protects a borrower's position in a registered Aave V3 Origin Pool.
/// @dev Supports one enabled collateral reserve, one variable-debt reserve and e-mode off.
/// @author CoW Foundation
contract AaveV3PositionProtector is BaseAavePositionProtector {
    using SafeERC20 for IERC20;
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;

    // Flash loans require an active reserve with flash loans enabled and withdrawals unpaused.
    uint256 internal constant FLASH_LOAN_ALLOWED =
        ReserveConfiguration.ACTIVE_MASK | ReserveConfiguration.FLASHLOAN_ENABLED_MASK;
    uint256 internal constant FLASH_LOAN_FLAGS = FLASH_LOAN_ALLOWED | ReserveConfiguration.PAUSED_MASK;

    /// @notice The oracle gave a price of zero.
    error InvalidOraclePrice();

    /// @notice Aave registry used to check whether a rule's Pool belongs to a registered V3 market.
    /// @dev Its address is fixed at deployment. Registration, quotes and fills check the registry's current
    /// provider list and require the provider to point back to the selected Pool.
    IPoolAddressesProviderRegistry internal immutable PROVIDER_REGISTRY;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        CoWSettlement settlement_,
        IAaveFlashLender flashLender_,
        IFlashLoanRouter router_,
        address borrower_,
        IPoolAddressesProviderRegistry providerRegistry_
    ) BaseAavePositionProtector(handler_, registry, settlement_, flashLender_, router_, borrower_) {
        // A registered Pool must be verifiable against a deployed provider registry.
        require(address(providerRegistry_).code.length != 0, InvalidDeployment());

        PROVIDER_REGISTRY = providerRegistry_;
    }

    /// @notice Saves the borrower's rule, including before they supply collateral or approve aTokens.
    /// @param settings Pool, underlying tokens and sale limits selected by the borrower.
    function registerProtection(PositionProtectionConfig calldata settings) external onlyBorrower whenIdle {
        // Only accept the Pool currently registered for this market.
        IPool pool = IPool(settings.market);
        require(_canonicalPool(pool), UnsupportedPosition());

        // The Pool must issue aTokens for the collateral and variable debt tokens for the debt asset.
        address aToken = pool.getReserveAToken(address(settings.collateralToken));
        address variableDebtToken = pool.getReserveVariableDebtToken(address(settings.debtToken));
        require(aToken != address(0) && variableDebtToken != address(0), UnsupportedPosition());

        _registerProtection(settings);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayPositionDebt(PositionProtectionConfig memory config, uint256 repayment) internal override {
        IERC20 debt = config.debtToken;
        IPool pool = IPool(config.market);

        // Let the Pool pull this repayment for the borrower's variable debt, then clear its approval.
        debt.forceApprove(address(pool), repayment);
        pool.repay(address(debt), repayment, uint256(DataTypes.InterestRateMode.VARIABLE), BORROWER);
        debt.forceApprove(address(pool), 0);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _withdrawCollateral(PositionProtectionConfig memory config, uint256 amount)
        internal
        override
        returns (uint256 spent)
    {
        IPool pool = IPool(config.market);
        address collateralAsset = address(config.collateralToken);
        IERC20 aToken = IERC20(pool.getReserveAToken(collateralAsset));

        // Snapshot the approval to compare it with the rounded aToken debit after the transfer.
        uint256 allowance = aToken.allowance(BORROWER, address(this));

        // Keep the borrower's asset balance and the Protector's scaled shares for the checks after redemption.
        uint256 beforeAssets = _balance(aToken, BORROWER);
        IScaledBalanceToken shares = IScaledBalanceToken(address(aToken));
        uint256 sharesBefore = shares.scaledBalanceOf(address(this));

        // Redeem the approved aTokens for the underlying collateral.
        aToken.safeTransferFrom(BORROWER, address(this), amount);
        uint256 received = pool.withdraw(collateralAsset, amount, address(this));

        // Share rounding can debit more than the requested amount. Check the actual cost against the approval.
        spent = beforeAssets - _balance(aToken, BORROWER);
        require(spent <= allowance, InsufficientCollateralAllowance());

        // The Pool must pay the full amount and burn exactly the scaled shares the Protector received.
        require(received == amount && shares.scaledBalanceOf(address(this)) == sharesBefore, UnexpectedTokenMovement());
    }

    /// @inheritdoc BaseAavePositionProtector
    function _refundUnusedCollateral(PositionProtectionConfig memory config, uint256 amount)
        internal
        override
        returns (uint256 refunded)
    {
        IPool pool = IPool(config.market);
        IERC20 collateral = config.collateralToken;
        IERC20 aToken = IERC20(pool.getReserveAToken(address(collateral)));
        uint256 suppliedBefore = _balance(aToken, BORROWER);

        // A refund that buys zero scaled shares goes straight to the borrower's wallet.
        uint256 income = pool.getReserveNormalizedIncome(address(collateral));
        if (TokenMath.getATokenMintScaledAmount(amount, income) != 0) {
            // Approve only the unsold collateral for deposit on behalf of the borrower.
            collateral.forceApprove(address(pool), amount);

            try pool.supply(address(collateral), amount, BORROWER, 0) {
                // Clear the approval and credit the value of the aTokens actually minted.
                collateral.forceApprove(address(pool), 0);
                return Math.min(_balance(aToken, BORROWER) - suppliedBefore, amount);
            } catch (bytes memory reason) {
                // Only a full supply cap permits a wallet refund after a failed deposit.
                if (bytes4(reason) != Errors.SupplyCapExceeded.selector) {
                    assembly ("memory-safe") {
                        revert(add(reason, 32), mload(reason))
                    }
                }

                collateral.forceApprove(address(pool), 0);
            }
        }

        // The Pool could not take the refund. Send it to the borrower's wallet instead.
        uint256 beforeRefund = _balance(collateral, BORROWER);
        collateral.safeTransfer(BORROWER, amount);

        // A wallet refund must deliver the full amount and leave the supplied balance untouched.
        refunded = _balance(collateral, BORROWER) - beforeRefund;
        require(refunded == amount && _balance(aToken, BORROWER) == suppliedBefore, UnexpectedTokenMovement());
    }

    /// @inheritdoc BaseAavePositionProtector
    function _position(PositionProtectionConfig memory config) internal view override returns (Position memory p) {
        // A rule can outlive its Pool's registry entry. A replaced or deregistered Pool cannot fund a fill.
        IPool pool = IPool(config.market);
        if (!_canonicalPool(pool)) {
            // An unavailable Pool has no reportable health factor. Zero can mean a real position in distress.
            p.healthFactor = type(uint256).max;
            return p;
        }

        // Report account health even when the selected reserves cannot fund an order.
        p.healthFactor = _healthFactor(config.market);

        // Repayment needs a listed, active and unpaused variable debt reserve. Frozen debt can still be repaid.
        address debtAsset = address(config.debtToken);
        DataTypes.ReserveDataLegacy memory debtReserve = pool.getReserveData(debtAsset);
        if (
            debtReserve.variableDebtTokenAddress == address(0) || !debtReserve.configuration.getActive()
                || debtReserve.configuration.getPaused()
        ) {
            return p;
        }

        // Without outstanding debt there is nothing for this rule to repay.
        uint256 debt = _balance(IERC20(debtReserve.variableDebtTokenAddress), BORROWER);
        if (debt == 0) return p;

        // Collateral must have aTokens and allow both withdrawal and resupply.
        address collateralAsset = address(config.collateralToken);
        DataTypes.ReserveDataLegacy memory collateral = pool.getReserveData(collateralAsset);
        if (
            collateral.aTokenAddress == address(0) || !collateral.configuration.getActive()
                || collateral.configuration.getPaused() || collateral.configuration.getFrozen()
        ) return p;

        // Quote only when the selected assets are the borrower's sole enabled collateral and debt.
        // Other reserves also affect account health, and e-mode can change the liquidation threshold used for sizing.
        // Aave uses two bits per reserve, with borrowing first and collateral second.
        uint256 selectedPair =
            (uint256(1) << (2 * uint256(debtReserve.id))) | (uint256(2) << (2 * uint256(collateral.id)));
        if (pool.getUserConfiguration(BORROWER).data != selectedPair || pool.getUserEMode(BORROWER) != 0) return p;

        // The flash loan may come from a different Pool than the borrower's position.
        uint256 flags = address(pool) == address(FLASH_LENDER)
            ? debtReserve.configuration.data
            : FLASH_LENDER.getConfiguration(debtAsset);
        if ((flags & FLASH_LOAN_FLAGS) != FLASH_LOAN_ALLOWED) return p;

        IERC20 aToken = IERC20(collateral.aTokenAddress);
        p.collateralFactorBps = uint16(collateral.configuration.getLiquidationThreshold());
        p.debt = debt;
        p.allowance = aToken.allowance(BORROWER, address(this));

        // Expose collateral for sale only while protection is needed and the borrower permits a withdrawal.
        if (p.allowance == 0 || !_isInTriggerRange(p.healthFactor, config.triggerHF)) return p;

        // Size the sale from the aToken balance and leave room for one share of rounding.
        p.collateralBalance = _balance(aToken, BORROWER);
        p.collateralDebitBuffer = Math.ceilDiv(pool.getReserveNormalizedIncome(collateralAsset), WadRayMath.RAY);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _healthFactor(address market) internal view override returns (uint256 hf) {
        (,,,,, hf) = IPool(market).getUserAccountData(BORROWER);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _debtBalance(PositionProtectionConfig memory config) internal view override returns (uint256) {
        return _balance(IERC20(IPool(config.market).getReserveVariableDebtToken(address(config.debtToken))), BORROWER);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _marketPrices(PositionProtectionConfig memory config)
        internal
        view
        override
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals)
    {
        IPool pool = IPool(config.market);
        IPriceOracleGetter oracle = IPriceOracleGetter(pool.ADDRESSES_PROVIDER().getPriceOracle());
        address collateralAsset = address(config.collateralToken);
        address debtAsset = address(config.debtToken);

        // Read both whole-token prices from the same Pool oracle.
        collateralPrice = oracle.getAssetPrice(collateralAsset);
        debtPrice = oracle.getAssetPrice(debtAsset);

        // The settlement price floor needs a positive price for each asset.
        if (collateralPrice == 0 || debtPrice == 0) revert InvalidOraclePrice();

        // Convert whole-token prices to settlement units using the decimals configured for each reserve.
        collateralDecimals = uint8(pool.getConfiguration(collateralAsset).getDecimals());
        debtDecimals = uint8(pool.getConfiguration(debtAsset).getDecimals());
    }

    /// @dev A registered provider must still point to this Pool.
    function _canonicalPool(IPool pool) internal view returns (bool) {
        // Only a deployed Pool can identify its address provider.
        if (address(pool).code.length == 0) return false;

        IPoolAddressesProvider provider = pool.ADDRESSES_PROVIDER();
        return PROVIDER_REGISTRY.getAddressesProviderIdByAddress(address(provider)) != 0
            && provider.getPool() == address(pool);
    }
}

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

/// @notice Sells collateral to repay variable debt when the borrower's V3 health factor is at or below their trigger.
/// @dev Supports Aave V3 Origin positions with one asset enabled as collateral, one borrowed asset and e-mode disabled.
/// @author CoW Foundation
contract AaveV3PositionProtector is BaseAavePositionProtector {
    using SafeERC20 for IERC20;
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;

    // The lender can flash-loan the debt asset when its reserve is active, unpaused and has flash loans enabled.
    uint256 internal constant FLASH_LOAN_ALLOWED =
        ReserveConfiguration.ACTIVE_MASK | ReserveConfiguration.FLASHLOAN_ENABLED_MASK;
    uint256 internal constant FLASH_LOAN_FLAGS = FLASH_LOAN_ALLOWED | ReserveConfiguration.PAUSED_MASK;

    /// @notice The Pool's oracle returned zero for the collateral or debt asset.
    error InvalidOraclePrice();

    /// @notice Aave registry this protector trusts to identify V3 markets.
    /// @dev The registry is fixed at deployment. Each registered provider identifies its market's current Pool.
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
        require(address(providerRegistry_) != address(0), InvalidDeployment());

        PROVIDER_REGISTRY = providerRegistry_;
    }

    /// @notice Sets the borrower's protection rule. The borrower can supply collateral and approve its aTokens later.
    /// @param settings The Pool, collateral and debt assets, health factor limits, price discount and expiry.
    function registerProtection(PositionProtectionConfig calldata settings) external onlyBorrower whenIdle {
        // A registered Aave market must identify this Pool as its own.
        IPool pool = IPool(settings.market);
        require(_isRegisteredPool(pool), UnsupportedPosition());

        // Both assets must be listed. We use the aToken to withdraw collateral and the variable debt token to read debt.
        address aToken = pool.getReserveAToken(address(settings.collateralToken));
        address variableDebtToken = pool.getReserveVariableDebtToken(address(settings.debtToken));
        require(aToken != address(0) && variableDebtToken != address(0), UnsupportedPosition());

        _registerProtection(settings);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayPositionDebt(PositionProtectionConfig memory config, uint256 repayment) internal override {
        IERC20 debt = config.debtToken;
        IPool pool = IPool(config.market);

        // Aave V3 Origin only accepts VARIABLE for repayments. Clear any approval left if the Pool takes less.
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

        // A transfer uses up allowance, so read the borrower's limit before moving any aTokens.
        uint256 allowance = aToken.allowance(BORROWER, address(this));

        // Track what the borrower spends in aTokens and how many shares the protector already holds.
        uint256 beforeAssets = _balance(aToken, BORROWER);
        IScaledBalanceToken shares = IScaledBalanceToken(address(aToken));
        uint256 sharesBefore = shares.scaledBalanceOf(address(this));

        // Take the borrower's aTokens and exchange them for the collateral the order will sell.
        aToken.safeTransferFrom(BORROWER, address(this), amount);
        uint256 received = pool.withdraw(collateralAsset, amount, address(this));

        // Aave rounds up the shares transferred, so the borrower's balance can fall by more than the requested amount.
        spent = beforeAssets - _balance(aToken, BORROWER);
        require(spent <= allowance, InsufficientCollateralAllowance());

        // The Pool must return the requested collateral and leave the protector with its original share balance.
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

        // Put unsold collateral back into Aave if the deposit would mint at least one aToken share.
        uint256 income = pool.getReserveNormalizedIncome(address(collateral));
        if (TokenMath.getATokenMintScaledAmount(amount, income) != 0) {
            // Limit the Pool's approval to the amount being returned.
            collateral.forceApprove(address(pool), amount);

            try pool.supply(address(collateral), amount, BORROWER, 0) {
                // Count the aTokens the borrower gained, capped at the deposit amount in case Aave rounds up.
                collateral.forceApprove(address(pool), 0);
                return Math.min(_balance(aToken, BORROWER) - suppliedBefore, amount);
            } catch (bytes memory reason) {
                // If this deposit would exceed the supply cap, refund the wallet below. Otherwise return Aave's error.
                if (bytes4(reason) != Errors.SupplyCapExceeded.selector) {
                    assembly ("memory-safe") {
                        revert(add(reason, 32), mload(reason))
                    }
                }

                collateral.forceApprove(address(pool), 0);
            }
        }

        // Return the unsold collateral to the borrower's wallet when it cannot go back into Aave.
        uint256 beforeRefund = _balance(collateral, BORROWER);
        collateral.safeTransfer(BORROWER, amount);

        // Check that the wallet received every token and the borrower's Aave balance stayed the same.
        refunded = _balance(collateral, BORROWER) - beforeRefund;
        require(refunded == amount && _balance(aToken, BORROWER) == suppliedBefore, UnexpectedTokenMovement());
    }

    /// @inheritdoc BaseAavePositionProtector
    function _position(PositionProtectionConfig memory config) internal view override returns (Position memory p) {
        // Aave can replace the Pool or remove its provider after the borrower registers a rule.
        IPool pool = IPool(config.market);
        if (!_isRegisteredPool(pool)) {
            // Keep the rule above its trigger. A health factor of zero would trigger protection.
            p.healthFactor = type(uint256).max;
            return p;
        }

        // Return the borrower's health factor even if the checks below rule out a sale.
        p.healthFactor = _healthFactor(config.market);

        // Aave accepts repayments on a frozen debt reserve as long as it is listed, active and unpaused.
        address debtAsset = address(config.debtToken);
        DataTypes.ReserveDataLegacy memory debtReserve = pool.getReserveData(debtAsset);
        if (
            debtReserve.variableDebtTokenAddress == address(0) || !debtReserve.configuration.getActive()
                || debtReserve.configuration.getPaused()
        ) {
            return p;
        }

        // Skip the sale if the borrower owes nothing in the selected asset.
        uint256 debt = _balance(IERC20(debtReserve.variableDebtTokenAddress), BORROWER);
        if (debt == 0) return p;

        // A fill withdraws collateral and can deposit the unsold amount back. A frozen reserve blocks that deposit.
        address collateralAsset = address(config.collateralToken);
        DataTypes.ReserveDataLegacy memory collateral = pool.getReserveData(collateralAsset);
        if (
            collateral.aTokenAddress == address(0) || !collateral.configuration.getActive()
                || collateral.configuration.getPaused() || collateral.configuration.getFrozen()
        ) return p;

        // The quote uses only these two assets and the collateral reserve's standard liquidation threshold.
        // Aave stores borrowing in bit 2 * id and collateral in the next bit. Match both bits exactly to exclude
        // other assets, and exclude e-mode because it can change the threshold.
        uint256 selectedPair =
            (uint256(1) << (2 * uint256(debtReserve.id))) | (uint256(2) << (2 * uint256(collateral.id)));
        if (pool.getUserConfiguration(BORROWER).data != selectedPair || pool.getUserEMode(BORROWER) != 0) return p;

        // Check the debt reserve's flash loan flags on the lender. Reuse the Pool's flags if it is also the lender.
        uint256 flags = address(pool) == address(FLASH_LENDER)
            ? debtReserve.configuration.data
            : FLASH_LENDER.getConfiguration(debtAsset);
        if ((flags & FLASH_LOAN_FLAGS) != FLASH_LOAN_ALLOWED) return p;

        IERC20 aToken = IERC20(collateral.aTokenAddress);
        p.collateralFactorBps = uint16(collateral.configuration.getLiquidationThreshold());
        p.debt = debt;
        p.allowance = aToken.allowance(BORROWER, address(this));

        // The sale needs an aToken approval and a health factor at or below the borrower's trigger.
        if (p.allowance == 0 || !_isInTriggerRange(p.healthFactor, config.triggerHF)) return p;

        // Allow for the cost of one extra share when quoting how much collateral the borrower can sell.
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

        // The oracle prices one whole token of each asset in the Pool's common pricing unit.
        collateralPrice = oracle.getAssetPrice(collateralAsset);
        debtPrice = oracle.getAssetPrice(debtAsset);

        // A zero price for either asset makes the minimum sale price unusable.
        if (collateralPrice == 0 || debtPrice == 0) revert InvalidOraclePrice();

        // The order uses token base units, so it also needs the decimal places for each asset.
        collateralDecimals = uint8(pool.getConfiguration(collateralAsset).getDecimals());
        debtDecimals = uint8(pool.getConfiguration(debtAsset).getDecimals());
    }

    /// @dev Checks that the Pool's provider is in the registry and currently names this Pool.
    function _isRegisteredPool(IPool pool) internal view returns (bool) {
        // Skip the provider lookup if the borrower supplied an address without code.
        if (address(pool).code.length == 0) return false;

        IPoolAddressesProvider provider = pool.ADDRESSES_PROVIDER();
        return PROVIDER_REGISTRY.getAddressesProviderIdByAddress(address(provider)) != 0
            && provider.getPool() == address(pool);
    }
}

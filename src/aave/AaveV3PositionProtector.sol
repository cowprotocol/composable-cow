// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IPoolAddressesProvider} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProvider.sol";
import {IPoolAddressesProviderRegistry} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProviderRegistry.sol";
import {IPriceOracleGetter} from "aave-v3-origin/contracts/interfaces/IPriceOracleGetter.sol";
import {IScaledBalanceToken} from "aave-v3-origin/contracts/interfaces/IScaledBalanceToken.sol";
import {ReserveConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";
import {UserConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/UserConfiguration.sol";
import {Errors} from "aave-v3-origin/contracts/protocol/libraries/helpers/Errors.sol";
import {TokenMath} from "aave-v3-origin/contracts/protocol/libraries/helpers/TokenMath.sol";
import {WadRayMath} from "aave-v3-origin/contracts/protocol/libraries/math/WadRayMath.sol";
import {DataTypes} from "aave-v3-origin/contracts/protocol/libraries/types/DataTypes.sol";

import {IFlashLoanRouter} from "../../lib/flash-loan-router/src/interface/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {BaseAavePositionProtector} from "./BaseAavePositionProtector.sol";

/// @notice Protects a borrower's position in a registered Aave V3 Origin Pool.
/// @dev Supports one enabled collateral reserve, one variable-debt reserve and e-mode off.
contract AaveV3PositionProtector is BaseAavePositionProtector {
    using SafeERC20 for IERC20;
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;
    using UserConfiguration for DataTypes.UserConfigurationMap;

    IPoolAddressesProviderRegistry private immutable providers;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry,
        IPool flashLender_,
        IFlashLoanRouter router_,
        address borrower_,
        IPoolAddressesProviderRegistry providers_
    ) BaseAavePositionProtector(handler_, registry, flashLender_, router_, borrower_) {
        require(address(providers_).code.length != 0, InvalidDeployment());
        providers = providers_;
    }

    /// @notice Protects the position up to its current aToken allowance until cancelled or filled.
    /// @param config Market, selected pair and health factor thresholds.
    function registerProtection(PositionProtectionConfig calldata config) external {
        _enableProtection(config, type(uint256).max, 0);
    }

    /// @notice Enables protection with a fixed collateral cap and optional expiry (zero means no expiry).
    /// @param config Market, selected pair and health factor thresholds.
    /// @param cap Maximum collateral debit in underlying token base units.
    /// @param expiry Unix expiry timestamp, or zero for no expiry.
    function registerProtection(PositionProtectionConfig calldata config, uint192 cap, uint32 expiry) external {
        _enableProtection(config, cap, expiry);
    }

    /// @notice Returns the V3 position and market data for pricing a trade.
    /// @return inputs Selected pair, prices and current limits.
    function quoteInputs() external view returns (PositionQuoteData memory inputs) {
        (inputs,) = _quoteInputs();
    }

    /// @notice Whether this rule still needs protection, even when a permission prevents quoting.
    function protectionTriggered() external view returns (bool) {
        return _isActive() && _healthFactor(config) <= config.triggerHF;
    }

    /// @inheritdoc BaseAavePositionProtector
    function _withdrawCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 spent)
    {
        IPool pool = IPool(config.market);
        address collateral = address(config.collateralToken);
        IERC20 aToken = IERC20(pool.getReserveAToken(collateral));
        uint256 allowance = aToken.allowance(borrower, address(this));
        require(amount <= allowance, InsufficientCollateralAllowance());
        uint256 collateralBefore = aToken.balanceOf(borrower);
        IScaledBalanceToken shares = IScaledBalanceToken(address(aToken));
        uint256 sharesBefore = shares.scaledBalanceOf(address(this));

        aToken.safeTransferFrom(borrower, address(this), amount);
        uint256 received = pool.withdraw(collateral, amount, address(this));
        spent = collateralBefore - aToken.balanceOf(borrower);
        // Share rounding can debit more than the requested transfer and its allowance deduction.
        require(spent <= allowance, InsufficientCollateralAllowance());
        // Origin rounds the transfer and the burn up to the same number of scaled shares.
        if (received != amount || shares.scaledBalanceOf(address(this)) != sharesBefore) {
            revert UnexpectedTokenMovement();
        }
    }

    /// @inheritdoc BaseAavePositionProtector
    function _restoreCollateral(PositionProtectionConfig storage config, uint256 amount)
        internal
        override
        returns (uint256 restored)
    {
        IPool pool = IPool(config.market);
        IERC20 collateral = config.collateralToken;
        uint256 suppliedBefore = _collateralBalance(config);
        uint256 income = pool.getReserveNormalizedIncome(address(collateral));
        if (TokenMath.getATokenMintScaledAmount(amount, income) != 0) {
            collateral.forceApprove(config.market, amount);
            try pool.supply(address(collateral), amount, borrower, 0) {
                collateral.forceApprove(config.market, 0);
                uint256 credit = _collateralBalance(config) - suppliedBefore;
                return Math.min(credit, amount);
            } catch (bytes memory reason) {
                // A reduced supply cap can prevent restoring the unused collateral to the position.
                if (bytes4(reason) != Errors.SupplyCapExceeded.selector) {
                    assembly ("memory-safe") {
                        revert(add(reason, 32), mload(reason))
                    }
                }
                collateral.forceApprove(config.market, 0);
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
    function _repayDebt(PositionProtectionConfig storage config, uint256 repayment) internal override {
        IERC20 debt = config.debtToken;
        address pool = config.market;
        debt.forceApprove(pool, repayment);
        IPool(pool).repay(address(debt), repayment, uint256(DataTypes.InterestRateMode.VARIABLE), borrower);
        debt.forceApprove(pool, 0);
    }

    function _collateralBalance(PositionProtectionConfig storage config) internal view returns (uint256) {
        return IERC20(IPool(config.market).getReserveAToken(address(config.collateralToken))).balanceOf(borrower);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _marketPrices(PositionProtectionConfig storage config)
        internal
        view
        override
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals)
    {
        IPriceOracleGetter oracle = IPriceOracleGetter(IPool(config.market).ADDRESSES_PROVIDER().getPriceOracle());
        collateralPrice = oracle.getAssetPrice(address(config.collateralToken));
        debtPrice = oracle.getAssetPrice(address(config.debtToken));
        if (collateralPrice == 0 || debtPrice == 0) revert InvalidOraclePrice();
        collateralDecimals = IERC20Metadata(address(config.collateralToken)).decimals();
        debtDecimals = IERC20Metadata(address(config.debtToken)).decimals();
    }

    /// @inheritdoc BaseAavePositionProtector
    function _position(PositionProtectionConfig storage config, bool forQuote)
        internal
        view
        override
        returns (Position memory position)
    {
        IPool pool = IPool(config.market);
        if (!_canonicalPool(config.market)) return position;
        address collateralAsset = address(config.collateralToken);
        DataTypes.ReserveDataLegacy memory collateral = pool.getReserveData(collateralAsset);
        DataTypes.ReserveDataLegacy memory borrowed = pool.getReserveData(address(config.debtToken));
        IERC20 aToken = IERC20(collateral.aTokenAddress);
        position.healthFactor = _healthFactor(config);
        if (address(aToken) != address(0)) position.allowance = aToken.allowance(borrower, address(this));
        if (
            address(aToken) == address(0) || borrowed.variableDebtTokenAddress == address(0)
                || collateral.id == borrowed.id || pool.getUserEMode(borrower) != 0
        ) return position;

        DataTypes.UserConfigurationMap memory user = pool.getUserConfiguration(borrower);
        if (
            !user.isUsingAsCollateralOne() || !user.isUsingAsCollateral(collateral.id) || !user.isBorrowingOne()
                || !user.isBorrowing(borrowed.id)
        ) return position;

        // A sale can return unused collateral through supply. Repaying the debt still works when its reserve is frozen.
        if (
            !collateral.configuration.getActive() || collateral.configuration.getPaused()
                || collateral.configuration.getFrozen() || !borrowed.configuration.getActive()
                || borrowed.configuration.getPaused()
                || !_isFlashLoanEnabled(flashLender.getConfiguration(address(config.debtToken)))
        ) return position;
        position.debt = IERC20(borrowed.variableDebtTokenAddress).balanceOf(borrower);
        // Aave stores the reserve's liquidation threshold in a 16-bit field.
        position.collateralFactorBps = uint16(collateral.configuration.getLiquidationThreshold());
        // Quotes need the balance and a buffer for rounding shares up and assets down.
        if (forQuote && _canQuote(position, config)) {
            position.collateralBalance = aToken.balanceOf(borrower);
            position.collateralDebitBuffer =
                Math.ceilDiv(pool.getReserveNormalizedIncome(collateralAsset), WadRayMath.RAY);
        }
    }

    /// @inheritdoc BaseAavePositionProtector
    function _debtBalance(PositionProtectionConfig storage config) internal view override returns (uint256) {
        return IERC20(IPool(config.market).getReserveVariableDebtToken(address(config.debtToken))).balanceOf(borrower);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _healthFactor(PositionProtectionConfig storage config) internal view override returns (uint256 hf) {
        (,,,,, hf) = IPool(config.market).getUserAccountData(borrower);
    }

    function _enableProtection(PositionProtectionConfig calldata config, uint256 cap, uint32 expiry) private {
        require(msg.sender == borrower, BorrowerOnly());
        require(_canonicalPool(config.market), UnsupportedPosition());
        address aToken = IPool(config.market).getReserveAToken(address(config.collateralToken));
        require(aToken != address(0), UnsupportedPosition());
        uint256 allowance = IERC20(aToken).allowance(borrower, address(this));
        if (cap == type(uint256).max) cap = Math.min(allowance, type(uint192).max);
        require(cap <= allowance, InsufficientCollateralAllowance());
        _registerProtection(config, uint192(cap), expiry);
    }

    function _canonicalPool(address market) private view returns (bool) {
        if (market.code.length == 0) return false;
        IPoolAddressesProvider provider = IPool(market).ADDRESSES_PROVIDER();
        return providers.getAddressesProviderIdByAddress(address(provider)) != 0 && provider.getPool() == market;
    }
}

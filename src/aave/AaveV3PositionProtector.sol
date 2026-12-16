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
import {UserConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/UserConfiguration.sol";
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
/// @author CoW Foundation
contract AaveV3PositionProtector is BaseAavePositionProtector {
    using SafeERC20 for IERC20;
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;
    using UserConfiguration for DataTypes.UserConfigurationMap;

    /// @notice Aave registry this protector trusts to identify V3 markets.
    IPoolAddressesProviderRegistry internal immutable PROVIDER_REGISTRY;

    /// @notice Underlying tokens approved together for repayment.
    TokenPair[] internal pairs;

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

    /// @notice Sets the borrower's protection config. The borrower can supply collateral and approve its aTokens later.
    /// @param newConfig The Pool, health factor limits, price discount and expiry.
    /// @param pairs_ Approved collateral and debt tokens.
    function setProtection(PositionProtectionConfig calldata newConfig, TokenPair[] calldata pairs_)
        external
        onlyBorrower
        whenIdle
    {
        require(pairs_.length != 0, InvalidConfig());
        // A registered Aave market must identify this Pool as its own.
        IPool pool = IPool(newConfig.market);
        require(_isRegisteredPool(pool), UnsupportedPosition());

        _clearPairs(pairs);
        for (uint256 i; i < pairs_.length; ++i) {
            TokenPair calldata pair = pairs_[i];
            IERC20 aToken = _aToken(pool, pair.collateralToken);
            IERC20 variableDebtToken = _variableDebtToken(pool, pair.debtToken);
            require(address(aToken) != address(0) && address(variableDebtToken) != address(0), UnsupportedPosition());
            _approvePair(pair.collateralToken, pair.debtToken);
            pairs.push(pair);
        }
        _setProtection(newConfig);
    }

    /// @notice Return the shared config and all approved token pairs.
    function getConfig() external view returns (PositionProtectionConfig memory, TokenPair[] memory) {
        return (config, config.market == address(0) ? new TokenPair[](0) : pairs);
    }

    /// @notice Returns the quote inputs for each approved pair.
    function quoteInputs() external view override returns (PositionQuoteData[] memory) {
        return _quoteInputs(pairs);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayPositionDebt(TokenPair memory tokens, uint256 repayment) internal override {
        IERC20 debt = tokens.debtToken;
        IPool pool = IPool(config.market);

        // Repay the borrower's variable debt and clear any allowance the Pool did not use.
        debt.forceApprove(address(pool), repayment);
        pool.repay(address(debt), repayment, uint256(DataTypes.InterestRateMode.VARIABLE), BORROWER);
        debt.forceApprove(address(pool), 0);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _withdrawCollateral(TokenPair memory tokens, uint256 amount) internal override returns (uint256 spent) {
        IPool pool = IPool(config.market);
        address collateralAsset = address(tokens.collateralToken);
        IERC20 aToken = _aToken(pool, tokens.collateralToken);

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
    function _refundUnusedCollateral(TokenPair memory tokens, uint256 amount)
        internal
        override
        returns (uint256 refunded)
    {
        IPool pool = IPool(config.market);
        IERC20 collateral = tokens.collateralToken;
        IERC20 aToken = _aToken(pool, collateral);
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
    function _position(PositionProtectionConfig memory config, TokenPair memory tokens)
        internal
        view
        override
        returns (Position memory p)
    {
        // Aave can replace the Pool or remove its provider after the borrower registers a config.
        IPool pool = IPool(config.market);
        if (!_isRegisteredPool(pool)) {
            // Keep the config above its trigger. A health factor of zero would trigger protection.
            p.healthFactor = type(uint256).max;
            return p;
        }

        // Return the borrower's health factor even if the checks below prevent a sale.
        p.healthFactor = _healthFactor(address(pool));

        // Aave accepts repayments on a frozen debt reserve as long as it is listed, active and unpaused.
        DataTypes.ReserveDataLegacy memory debtReserve = pool.getReserveData(address(tokens.debtToken));
        if (
            debtReserve.variableDebtTokenAddress == address(0) || !debtReserve.configuration.getActive()
                || debtReserve.configuration.getPaused()
        ) {
            return p;
        }

        // Skip the sale if the borrower owes nothing in the selected asset.
        address account = BORROWER;
        uint256 debt = _balance(IERC20(debtReserve.variableDebtTokenAddress), account);
        if (debt == 0) return p;

        // A fill withdraws collateral and can deposit the unsold amount back. A frozen reserve blocks that deposit.
        address collateralAsset = address(tokens.collateralToken);
        DataTypes.ReserveDataLegacy memory collateral = pool.getReserveData(collateralAsset);
        if (
            collateral.aTokenAddress == address(0) || !collateral.configuration.getActive()
                || collateral.configuration.getPaused() || collateral.configuration.getFrozen()
        ) return p;

        // The quote covers only the selected collateral and debt.
        DataTypes.UserConfigurationMap memory user = pool.getUserConfiguration(account);
        if (!user.isUsingAsCollateralOne() || !user.isUsingAsCollateral(collateral.id)) return p;
        if (!user.isBorrowingOne() || !user.isBorrowing(debtReserve.id)) return p;

        // E-mode can change the liquidation threshold used in the quote.
        if (pool.getUserEMode(account) != 0) return p;

        IERC20 aToken = IERC20(collateral.aTokenAddress);
        p.collateralFactorBps = uint16(collateral.configuration.getLiquidationThreshold());
        p.debt = debt;
        p.allowance = aToken.allowance(account, address(this));

        // The sale needs an aToken approval and a health factor at or below the borrower's trigger.
        if (p.allowance == 0 || !_isInTriggerRange(p.healthFactor, config.triggerHF)) return p;

        // Allow for the cost of one extra share when quoting how much collateral the borrower can sell.
        p.collateralBalance = _balance(aToken, account);
        p.collateralDebitBuffer = Math.ceilDiv(pool.getReserveNormalizedIncome(collateralAsset), WadRayMath.RAY);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _healthFactor(address market) internal view override returns (uint256 hf) {
        (,,,,, hf) = IPool(market).getUserAccountData(BORROWER);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _debtBalance(TokenPair memory tokens) internal view override returns (uint256) {
        return _balance(_variableDebtToken(IPool(config.market), tokens.debtToken), BORROWER);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _marketPrices(TokenPair memory tokens)
        internal
        view
        override
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals)
    {
        IPool pool = IPool(config.market);
        IPriceOracleGetter oracle = IPriceOracleGetter(pool.ADDRESSES_PROVIDER().getPriceOracle());
        (collateralPrice, collateralDecimals) = _priceAndDecimals(pool, oracle, tokens.collateralToken);
        (debtPrice, debtDecimals) = _priceAndDecimals(pool, oracle, tokens.debtToken);
    }

    /// @dev Reads the oracle price for one whole token and the decimals used by the Pool.
    function _priceAndDecimals(IPool pool, IPriceOracleGetter oracle, IERC20 token)
        internal
        view
        returns (uint256 price, uint8 decimals)
    {
        price = oracle.getAssetPrice(address(token));
        decimals = uint8(pool.getConfiguration(address(token)).getDecimals());
    }

    /// @dev The aToken tracks the borrower's supplied balance.
    function _aToken(IPool pool, IERC20 asset) internal view returns (IERC20) {
        return IERC20(pool.getReserveAToken(address(asset)));
    }

    /// @dev The variable debt token tracks what the borrower owes.
    function _variableDebtToken(IPool pool, IERC20 asset) internal view returns (IERC20) {
        return IERC20(pool.getReserveVariableDebtToken(address(asset)));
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

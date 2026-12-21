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

    /// @notice The deposit failed and the borrower cannot get a wallet refund.
    error ResupplyFailed(bytes reason);

    /// @notice Manager that pays back debt for the borrower.
    IGiverPositionManager internal immutable GIVER;

    /// @notice Manager that takes out collateral with the borrower's approval.
    ITakerPositionManager internal immutable TAKER;

    /// @notice Tokens resolved at registration, used to quote and clear the exact approvals.
    TokenPair[] internal pairs;
    /// @notice Reserve IDs for the tokens in a signed order.
    mapping(IERC20 collateral => mapping(IERC20 debt => ReservePairV4)) internal reserves;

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

    /// @notice Saves the borrower's config for these pairs.
    /// @param spoke Where the borrower holds the position.
    /// @param pairs_ Collateral and debt reserve IDs approved together.
    /// @param triggerHF Each fill requires a health factor at or below this value (1 is written as 1e18).
    /// @param targetHF Minimum health factor after the final fill (1 is written as 1e18).
    /// @param maxOraclePriceDiscountBps How far below the oracle price the sale can go, in basis points.
    /// @param expiry Unix time when the config ends, or zero to keep it open.
    function setProtection(
        ISpoke spoke,
        ReservePairV4[] calldata pairs_,
        uint64 triggerHF,
        uint64 targetHF,
        uint16 maxOraclePriceDiscountBps,
        uint32 expiry
    ) external onlyBorrower whenIdle {
        require(pairs_.length != 0, InvalidConfig());
        // The borrower must approve both managers, and both must accept this Spoke.
        require(_managerEnabled(spoke, address(GIVER)) && _managerEnabled(spoke, address(TAKER)), UnsupportedPosition());

        _clearPairs(pairs);
        for (uint256 i; i < pairs_.length; ++i) {
            ReservePairV4 calldata pair = pairs_[i];
            IERC20 collateralToken = IERC20(_reserve(spoke, pair.collateralReserveId).underlying);
            IERC20 debtToken = IERC20(_reserve(spoke, pair.debtReserveId).underlying);
            _approvePair(collateralToken, debtToken);
            pairs.push(TokenPair(collateralToken, debtToken));
            reserves[collateralToken][debtToken] = pair;
        }
        _setProtection(PositionProtectionConfig(address(spoke), expiry, triggerHF, targetHF, maxOraclePriceDiscountBps));
    }

    /// @notice Return the shared config and all approved reserve pairs.
    function getConfig() external view returns (PositionProtectionConfig memory, ReservePairV4[] memory ids) {
        ids = new ReservePairV4[](config.market == address(0) ? 0 : pairs.length);
        for (uint256 i; i < ids.length; ++i) {
            TokenPair storage pair = pairs[i];
            ids[i] = reserves[pair.collateralToken][pair.debtToken];
        }
        return (config, ids);
    }

    /// @notice Returns the quote inputs for each approved pair.
    function quoteInputs() external view override returns (PositionQuoteData[] memory) {
        return _quoteInputs(pairs);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _repayPositionDebt(TokenPair memory tokens, uint256 repayment) internal override {
        IERC20 debt = tokens.debtToken;

        // Let Giver take up to this payment.
        debt.forceApprove(address(GIVER), repayment);

        // Pay back the debt the borrower chose.
        uint256 debtReserveId = reserves[tokens.collateralToken][debt].debtReserveId;
        GIVER.repayOnBehalfOf(config.market, debtReserveId, repayment, BORROWER);

        // Giver may take less if the borrower owes less, so clear any approval left over.
        if (debt.allowance(address(this), address(GIVER)) != 0) {
            debt.forceApprove(address(GIVER), 0);
        }
    }

    /// @inheritdoc BaseAavePositionProtector
    function _withdrawCollateral(TokenPair memory tokens, uint256 amount) internal override returns (uint256 spent) {
        ISpoke spoke = ISpoke(config.market);
        uint256 collateralReserveId = reserves[tokens.collateralToken][tokens.debtToken].collateralReserveId;
        uint256 allowance = _withdrawAllowance(spoke, collateralReserveId);
        uint256 beforeAssets = _collateralBalance(spoke, collateralReserveId);

        // Ask Taker for the most collateral this order can sell.
        (, uint256 received) = TAKER.withdrawOnBehalfOf(address(spoke), collateralReserveId, amount, BORROWER);

        // A smaller withdrawal cannot cover the order.
        if (received != amount) revert UnexpectedTokenMovement();

        // Rounding can cost the borrower more than the tokens we receive.
        spent = beforeAssets - _collateralBalance(spoke, collateralReserveId);
        // Count that extra cost against the borrower's limit.
        if (spent > allowance) revert InsufficientCollateralAllowance();
    }

    /// @inheritdoc BaseAavePositionProtector
    function _refundUnusedCollateral(TokenPair memory tokens, uint256 amount)
        internal
        override
        returns (uint256 refunded)
    {
        ISpoke spoke = ISpoke(config.market);
        IERC20 collateral = tokens.collateralToken;
        uint256 collateralReserveId = reserves[collateral][tokens.debtToken].collateralReserveId;
        uint256 suppliedBefore = _collateralBalance(spoke, collateralReserveId);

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
            return Math.min(_collateralBalance(spoke, collateralReserveId) - suppliedBefore, amount);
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
            _balance(collateral, BORROWER) - beforeRefund == amount
                && _collateralBalance(spoke, collateralReserveId) == suppliedBefore,
            UnexpectedTokenMovement()
        );
        return amount;
    }

    /// @inheritdoc BaseAavePositionProtector
    /// @dev Always report the health factor for the whole account.
    function _position(PositionProtectionConfig memory config, TokenPair memory tokens)
        internal
        view
        override
        returns (Position memory p)
    {
        ISpoke spoke = ISpoke(config.market);
        p.healthFactor = _healthFactor(address(spoke));

        uint256 debt = _debtBalance(tokens);
        if (debt == 0) return p;

        uint256 collateralReserveId = reserves[tokens.collateralToken][tokens.debtToken].collateralReserveId;
        ISpoke.Reserve memory collateral = _reserve(spoke, collateralReserveId);
        bool eligible;
        (eligible, p.collateralFactorBps) = _selectedReserves(tokens, collateral);

        // Skip the sale if either reserve or manager blocks it.
        if (!eligible || !_managerEnabled(spoke, address(GIVER)) || !_managerEnabled(spoke, address(TAKER))) return p;

        p.debt = debt;
        p.allowance = _withdrawAllowance(spoke, collateralReserveId);

        // Skip the sale if the withdrawal limit is zero or the health factor is outside the trigger range.
        if (p.allowance == 0 || !_isInTriggerRange(p.healthFactor, config.triggerHF)) return p;

        p.collateralBalance = _collateralBalance(spoke, collateralReserveId);
        // Leave one share for rounding.
        p.collateralDebitBuffer = collateral.hub.previewAddByShares(collateral.assetId, 1);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _healthFactor(address market) internal view override returns (uint256) {
        return ISpoke(market).getUserAccountData(BORROWER).healthFactor;
    }

    /// @inheritdoc BaseAavePositionProtector
    function _debtBalance(TokenPair memory tokens) internal view override returns (uint256) {
        uint256 debtReserveId = reserves[tokens.collateralToken][tokens.debtToken].debtReserveId;
        return ISpoke(config.market).getUserTotalDebt(debtReserveId, BORROWER);
    }

    /// @inheritdoc BaseAavePositionProtector
    function _marketPrices(TokenPair memory tokens)
        internal
        view
        override
        returns (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals)
    {
        ISpoke spoke = ISpoke(config.market);
        IPriceOracle oracle = IPriceOracle(spoke.ORACLE());

        ReservePairV4 storage pair = reserves[tokens.collateralToken][tokens.debtToken];
        uint256 collateralReserveId = pair.collateralReserveId;
        uint256 debtReserveId = pair.debtReserveId;
        // Read the price of one whole token on each side of the sale.
        collateralPrice = oracle.getReservePrice(collateralReserveId);
        debtPrice = oracle.getReservePrice(debtReserveId);

        // With 6 decimals, the order writes 1 token as 1,000,000 units.
        collateralDecimals = _reserve(spoke, collateralReserveId).decimals;
        debtDecimals = _reserve(spoke, debtReserveId).decimals;
    }

    /// @notice Returns how much collateral the borrower's shares are worth in tokens.
    /// @param spoke Where the borrower supplied the collateral.
    /// @param collateralReserveId Reserve to withdraw from.
    /// @return Balance in the token's smallest units.
    function _collateralBalance(ISpoke spoke, uint256 collateralReserveId) internal view returns (uint256) {
        return spoke.getUserSuppliedAssets(collateralReserveId, BORROWER);
    }

    /// @notice Checks the two tokens chosen for the sale because the health factor covers the whole account.
    /// @param tokens Selected collateral and debt tokens.
    /// @param collateral Reserve for the token the borrower chose to sell.
    /// @return eligible True if the borrower has usable collateral and the reserves allow us to
    /// repay the debt, withdraw collateral and put the leftover collateral back.
    /// @return collateralFactorBps Collateral factor Aave uses after withdrawal, in basis points.
    function _selectedReserves(TokenPair memory tokens, ISpoke.Reserve memory collateral)
        internal
        view
        returns (bool eligible, uint16 collateralFactorBps)
    {
        ISpoke spoke = ISpoke(config.market);
        ReservePairV4 storage pair = reserves[tokens.collateralToken][tokens.debtToken];
        uint256 collateralReserveId = pair.collateralReserveId;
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
        ISpoke.Reserve memory debt = _reserve(spoke, pair.debtReserveId);
        if (collateral.underlying != address(tokens.collateralToken) || debt.underlying != address(tokens.debtToken)) {
            return (false, 0);
        }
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
    /// @param collateralReserveId Reserve to withdraw from.
    /// @return How much Taker lets the Protector take out, in the token's smallest units.
    function _withdrawAllowance(ISpoke spoke, uint256 collateralReserveId) internal view returns (uint256) {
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

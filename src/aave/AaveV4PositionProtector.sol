// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {ConditionalOrdersUtilsLib} from "../types/ConditionalOrdersUtilsLib.sol";
import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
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
    error PriceExceeded();
    error DebtExceeded();

    event LeverageUsed(uint256 debtIncrease, uint256 finalHF);

    // Fix the debt ceiling at opt-in, even if the borrower later increases the allowance.
    uint256 internal debtCeiling;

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
    /// @param deleverageTriggerHF Repay debt at or below this health factor.
    /// @param leverageTriggerHF Buy collateral at or above this health factor, or zero to disable.
    /// @param targetHF Minimum health factor after the final fill (1 is written as 1e18).
    /// @param maxOraclePriceDiscountBps Maximum discount on sales or premium on purchases, in basis points.
    /// @param expiry Unix time when the config ends, or zero for open-ended repayment only.
    function setProtection(
        ISpoke spoke,
        ReservePairV4[] calldata pairs_,
        uint64 deleverageTriggerHF,
        uint64 leverageTriggerHF,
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

        if (leverageTriggerHF != 0) {
            require(pairs_.length == 1 && leverageTriggerHF > targetHF && expiry != 0, InvalidConfig());
            uint256 id = pairs_[0].debtReserveId;
            debtCeiling = spoke.getUserTotalDebt(id, BORROWER) + _borrowAllowance(address(spoke), id);
        }
        _setProtection(
            PositionProtectionConfig(
                address(spoke), expiry, deleverageTriggerHF, leverageTriggerHF, targetHF, maxOraclePriceDiscountBps
            )
        );
    }

    function leveragePosition(IERC20 sell, IERC20 buy, uint32 validTo)
        public
        view
        returns (uint256 debt, uint256 hf, uint256 allowance)
    {
        require(config.leverageTriggerHF != 0, InvalidConfig());
        require(validTo > block.timestamp && validTo <= config.expiry, InvalidOrderExpiry());
        require(approved[buy][sell], InvalidConfig());
        Position memory p = _position(config, TokenPair(buy, sell));
        uint256 id = reserves[buy][sell].debtReserveId;
        uint8 flags = ReserveFlags.unwrap(_reserve(ISpoke(config.market), id).flags);
        require(
            p.debt != 0
                && (flags & (ReserveFlagsMap.BORROWABLE_MASK | ReserveFlagsMap.FROZEN_MASK))
                    == ReserveFlagsMap.BORROWABLE_MASK,
            UnsupportedPosition()
        );
        require(p.healthFactor >= config.leverageTriggerHF, IneligibleHealthFactor(p.healthFactor));
        return (p.debt, p.healthFactor, _borrowAllowance(config.market, id));
    }

    function _borrowAllowance(address market, uint256 id) internal view returns (uint256 allowance) {
        allowance = TAKER.borrowAllowance(market, id, BORROWER, address(this));
        require(allowance != 0 && allowance != type(uint256).max, InvalidConfig());
    }

    function _increaseLeverage(
        TokenPair memory tokens,
        uint256 amount,
        GPv2Trade.Data memory trade,
        bytes memory uid,
        bytes calldata callbackData
    ) internal override {
        (uint256 debtBefore, uint256 hfBefore, uint256 allowance) =
            leveragePosition(tokens.debtToken, tokens.collateralToken, trade.validTo);
        require(amount != 0 && trade.sellAmount == amount, InvalidLoan());
        require(_flashLoan(tokens, amount, trade, uid, callbackData, 0) == trade.buyAmount, InvalidLoan());

        uint256 debt = _debtBalance(tokens);
        uint256 increase = debt - debtBefore;
        uint256 id = reserves[tokens.collateralToken][tokens.debtToken].debtReserveId;
        uint256 remaining = TAKER.borrowAllowance(config.market, id, BORROWER, address(this));
        require(increase != 0 && increase <= allowance && remaining == allowance - increase, UnexpectedTokenMovement());
        require(debt <= debtCeiling, DebtExceeded());
        uint256 finalHF = _healthFactor(config.market);
        require(finalHF >= config.targetHF, TargetHealthFactorMissed(finalHF));
        require(finalHF < hfBefore, IneligibleHealthFactor(finalHF));
        emit LeverageUsed(increase, finalHF);
    }

    function _supplyAndBorrow(
        TokenPair memory tokens,
        uint256 principal,
        uint256 collateral,
        bytes memory callbackData,
        uint256 originalFunds,
        uint256 repayment
    ) internal override returns (bool) {
        uint256 maxCost;
        {
            (uint256 collateralPrice, uint256 debtPrice, uint8 collateralDecimals, uint8 debtDecimals) =
                _marketPrices(tokens);
            require(collateralPrice != 0 && debtPrice != 0, InvalidOraclePrice());
            uint256 bps = ConditionalOrdersUtilsLib.MAX_BPS;
            maxCost = Math.mulDiv(
                collateral,
                collateralPrice * (bps + config.maxOraclePriceDiscountBps) * 10 ** uint256(debtDecimals),
                debtPrice * bps * 10 ** uint256(collateralDecimals)
            );
        }
        uint256 unused = _swap(tokens.debtToken, tokens.collateralToken, principal, collateral, callbackData);
        require(_balance(tokens.debtToken, address(this)) == originalFunds + unused, UnexpectedTokenMovement());
        // Unused principal goes straight back to the lender.
        uint256 shortfall = repayment - unused;
        require(shortfall <= maxCost, PriceExceeded());

        require(_supplyCollateral(tokens, collateral, false) != 0, UnexpectedTokenMovement());
        uint256 debtReserveId = reserves[tokens.collateralToken][tokens.debtToken].debtReserveId;
        TAKER.borrowOnBehalfOf(config.market, debtReserveId, shortfall, BORROWER);
        tokens.debtToken.forceApprove(address(FLASH_LENDER), repayment);
        return true;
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
        return _supplyCollateral(tokens, amount, true);
    }

    function _supplyCollateral(TokenPair memory tokens, uint256 amount, bool allowWalletRefund)
        private
        returns (uint256)
    {
        ISpoke spoke = ISpoke(config.market);
        IERC20 collateral = tokens.collateralToken;
        uint256 collateralReserveId = reserves[collateral][tokens.debtToken].collateralReserveId;
        uint256 suppliedBefore = _collateralBalance(spoke, collateralReserveId);

        collateral.forceApprove(address(GIVER), amount);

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
            require(allowWalletRefund, UnexpectedTokenMovement());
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
        bool eligible;
        (eligible, p.collateralFactorBps) =
            HANDLER.selectedReserves(spoke, BORROWER, tokens, reserves[tokens.collateralToken][tokens.debtToken]);

        // Skip the sale if either reserve or manager blocks it.
        if (!eligible || !_managerEnabled(spoke, address(GIVER)) || !_managerEnabled(spoke, address(TAKER))) return p;

        p.debt = debt;
        p.allowance = _withdrawAllowance(spoke, collateralReserveId);

        // Skip the sale if the withdrawal limit is zero or the health factor is outside the trigger range.
        if (p.allowance == 0 || !_isInTriggerRange(p.healthFactor, config.deleverageTriggerHF)) return p;

        p.collateralBalance = _collateralBalance(spoke, collateralReserveId);
        // Leave one share for rounding.
        ISpoke.Reserve memory collateral = _reserve(spoke, collateralReserveId);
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

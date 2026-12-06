// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IAavePositionProtector} from "./interfaces/IAavePositionProtector.sol";
import {ISpoke} from "aave-v4/src/spoke/interfaces/ISpoke.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {SpokeUtils} from "aave-v4/src/spoke/libraries/SpokeUtils.sol";
import {IPriceOracle} from "aave-v4/src/spoke/interfaces/IPriceOracle.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

import {BaseConditionalOrder} from "../BaseConditionalOrder.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {ERC1271Forwarder} from "../ERC1271Forwarder.sol";
import {IConditionalOrder, IConditionalOrderGenerator} from "../interfaces/IConditionalOrder.sol";
import {AaveProtectionSettlement} from "./AaveProtectionSettlement.sol";
import {IPositionProtectionOrderValidator} from "./interfaces/IPositionProtectionOrderValidator.sol";

/// @notice Builds a full-fill buy order for the debt token needed to repay a flash loan.
contract AavePositionProtectionHandler is BaseConditionalOrder {
    struct PortfolioValues {
        uint256 otherAdjustedCollateral;
        uint256 otherDebt;
        uint256 debtRoundingBuffer;
        uint256 collateralLiquidity;
        bool canWithdraw;
    }

    /// @notice Values the other assets at their refreshed factors and checks withdrawal constraints.
    function otherPositionValues(
        ISpoke spoke,
        address borrower,
        uint256 collateralReserveId,
        uint256 debtReserveId,
        uint256 maxDebit
    ) external view returns (PortfolioValues memory values) {
        ISpoke.Reserve memory selected = spoke.getReserve(debtReserveId);
        // Partial repayment rounds premium up and restored drawn shares down.
        values.debtRoundingBuffer = selected.hub.previewRestoreByShares(selected.assetId, 1) + 1;
        selected = spoke.getReserve(collateralReserveId);
        values.collateralLiquidity = selected.hub.getAssetLiquidity(selected.assetId);
        bool hasInactiveDebt;
        uint256 count = spoke.getReserveCount();
        for (uint256 id; id < count; ++id) {
            (bool collateral, bool borrowing) = spoke.getUserReserveStatus(id, borrower);
            collateral = collateral && id != collateralReserveId;
            borrowing = borrowing && id != debtReserveId;
            if (!collateral && !borrowing) continue;
            ISpoke.Reserve memory reserve = spoke.getReserve(id);
            if (borrowing && !IHub(address(reserve.hub)).getSpokeConfig(reserve.assetId, address(spoke)).active) {
                hasInactiveDebt = true;
            }
            (uint256 adjusted, uint256 debt) = _reserveValues(spoke, borrower, id, reserve, collateral, borrowing);
            values.otherAdjustedCollateral += adjusted;
            values.otherDebt += debt;
        }
        values.canWithdraw =
            !hasInactiveDebt || _zeroPremiumAfterWithdrawal(spoke, borrower, collateralReserveId, maxDebit);
    }

    /// @dev Withdrawal skips all debt Hub premium refreshes only if both old and new premiums are zero.
    /// Aave uses the lowest-risk collateral first. Bound its remaining value at the largest permitted debit,
    /// before crediting any repayment, since the quote has not selected a loan size yet.
    function _zeroPremiumAfterWithdrawal(ISpoke spoke, address borrower, uint256 collateralId, uint256 maxDebit)
        private
        view
        returns (bool)
    {
        if (spoke.getUserLastRiskPremium(borrower) != 0) return false;
        uint256 zeroRiskValue;
        bool hasRisk;
        uint256 count = spoke.getReserveCount();
        for (uint256 id; id < count; ++id) {
            (bool enabled,) = spoke.getUserReserveStatus(id, borrower);
            if (!enabled) continue;
            ISpoke.Reserve memory r = spoke.getReserve(id);
            if (spoke.getDynamicReserveConfig(id, r.dynamicConfigKey).collateralFactor == 0) continue;
            uint256 supplied = spoke.getUserSuppliedAssets(id, borrower);
            if (supplied == 0) continue;
            if (r.collateralRisk != 0) {
                hasRisk = true;
                continue;
            }
            if (id == collateralId) supplied = supplied > maxDebit ? supplied - maxDebit : 0;
            zeroRiskValue += SpokeUtils.toValue(supplied, r.decimals, IPriceOracle(spoke.ORACLE()).getReservePrice(id));
        }
        if (!hasRisk) return true;
        uint256 debtValueRay = spoke.getUserAccountData(borrower).totalDebtValueRay;
        return zeroRiskValue >= debtValueRay / 1e27 + (debtValueRay % 1e27 == 0 ? 0 : 1);
    }

    function _reserveValues(
        ISpoke spoke,
        address borrower,
        uint256 id,
        ISpoke.Reserve memory reserve,
        bool collateral,
        bool borrowing
    ) private view returns (uint256 adjusted, uint256 debt) {
        uint256 price = IPriceOracle(spoke.ORACLE()).getReservePrice(id);
        if (price == 0) revert IAavePositionProtector.InvalidOraclePrice();
        uint256 unit = 10 ** uint256(reserve.decimals);
        if (collateral) {
            uint256 cf = spoke.getDynamicReserveConfig(id, reserve.dynamicConfigKey).collateralFactor;
            uint256 supplied = spoke.getUserSuppliedAssets(id, borrower);
            adjusted = supplied * price * cf / (unit * 10_000);
        }
        if (borrowing) {
            uint256 value = spoke.getUserTotalDebt(id, borrower) * price;
            debt = value / unit + (value % unit == 0 ? 0 : 1);
        }
    }

    /// @notice The amounts, order metadata, and expiry supplied with a repayment quote.
    struct Quote {
        uint256 sellAmount;
        uint256 buyAmount;
        string appDataSuffix; // Exact JSON bytes after the quoted rule and principal tag in appData.
        uint32 validTo;
        uint256 loanPrincipal; // Debt tokens to borrow and repay on behalf of the borrower.
    }

    /// @notice Verifies the calling Protector's order in the router packet before it takes the loan.
    function orderFromCallback(bytes calldata callbackData)
        external
        view
        returns (uint256 sellLimit, uint256 buyAmount, bytes memory uid, uint256 loanPrincipal)
    {
        bytes memory signature = AaveProtectionSettlement.orderSignature(callbackData, msg.sender);
        (GPv2Order.Data memory order, ComposableCoW.PayloadStruct memory payload) =
            abi.decode(signature, (GPv2Order.Data, ComposableCoW.PayloadStruct));
        ERC1271Forwarder protector = ERC1271Forwarder(msg.sender);
        bytes32 digest = GPv2Order.hash(order, protector.composableCoW().domainSeparator());
        // This goes through the same registered rule, handler and digest check as a settlement signature.
        require(protector.isValidSignature(digest, signature) == protector.isValidSignature.selector);
        uid = new bytes(GPv2Order.UID_LENGTH);
        GPv2Order.packOrderUidParams(uid, digest, msg.sender, order.validTo);
        return (order.sellAmount, order.buyAmount, uid, abi.decode(payload.offchainInput, (Quote)).loanPrincipal);
    }

    /// @inheritdoc IConditionalOrderGenerator
    function getTradeableOrder(
        address owner,
        address sender,
        bytes32,
        bytes calldata staticInput,
        bytes calldata offchainInput
    ) public view override returns (GPv2Order.Data memory) {
        // Keep watching the position until a quote is available.
        if (offchainInput.length == 0) revert IConditionalOrder.PollTryNextBlock("repayment quote required");
        Quote memory quote = abi.decode(offchainInput, (Quote));
        require(
            quote.loanPrincipal != 0 && quote.buyAmount >= quote.loanPrincipal && quote.sellAmount != 0,
            IConditionalOrder.OrderNotValid("invalid repayment quote")
        );

        // ComposableCoW checks that this rule ID was registered for the order owner.
        bytes32 ruleId = abi.decode(staticInput, (bytes32));
        (address sellToken, address buyToken) =
            IPositionProtectionOrderValidator(owner).validateOrder(ruleId, quote.sellAmount, quote.validTo, sender);

        // The signed order commits to the loan principal even if Aave's fee changes after quoting.
        bytes32 appData = keccak256(
            abi.encodePacked(
                '{"metadata":{"utm":{"utmContent":"aave-rule-',
                Strings.toHexString(uint256(ruleId), 32),
                "-",
                Strings.toString(quote.loanPrincipal),
                '"',
                quote.appDataSuffix
            )
        );

        return GPv2Order.Data({
            sellToken: IERC20(sellToken),
            buyToken: IERC20(buyToken),
            receiver: owner,
            sellAmount: quote.sellAmount,
            buyAmount: quote.buyAmount,
            validTo: quote.validTo,
            appData: appData,
            // The sell limit includes the trading fee. The buy amount covers the Aave repayment.
            feeAmount: 0,
            kind: GPv2Order.KIND_BUY,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
    }
}

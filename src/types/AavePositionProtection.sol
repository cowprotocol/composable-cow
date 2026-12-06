// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IAavePositionProtector} from "../aave/interfaces/IAavePositionProtector.sol";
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
import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
import {GPv2Signing} from "cowprotocol/contracts/mixins/GPv2Signing.sol";
import {ICowSettlement} from "../../lib/flash-loan-router/src/interface/ICowSettlement.sol";
import {Loan} from "../../lib/flash-loan-router/src/library/Loan.sol";

interface IAaveProtectionTrigger {
    /// @notice Whether the position can be protected or this exact order is already settling.
    function isOrderEligible(GPv2Order.Data calldata order) external view returns (bool);
}

/// @notice Builds a full-fill buy order for the debt token needed to repay a flash loan.
contract AavePositionProtection is BaseConditionalOrder {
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
        IERC20 sellToken;
        IERC20 buyToken;
        uint256 sellAmount;
        uint256 buyAmount;
        string appDataSuffix; // Exact JSON bytes after the loan principal tag in appData.
        uint32 validTo;
        uint256 loanPrincipal; // Debt tokens to borrow and repay on behalf of the borrower.
    }

    /// @notice Verifies the calling Protector's order in the router packet before it takes the loan.
    function orderFromCallback(bytes calldata callbackData)
        external
        view
        returns (GPv2Order.Data memory order, bytes memory uid, uint256 loanPrincipal)
    {
        bytes memory signature = _orderSignature(callbackData, msg.sender);
        ComposableCoW.PayloadStruct memory payload;
        (order, payload) = abi.decode(signature, (GPv2Order.Data, ComposableCoW.PayloadStruct));
        ERC1271Forwarder protector = ERC1271Forwarder(msg.sender);
        bytes32 digest = GPv2Order.hash(order, protector.composableCoW().domainSeparator());
        // This goes through the same registered rule, handler and digest check as a settlement signature.
        require(protector.isValidSignature(digest, signature) == protector.isValidSignature.selector);
        uid = new bytes(GPv2Order.UID_LENGTH);
        GPv2Order.packOrderUidParams(uid, digest, msg.sender, order.validTo);
        return (order, uid, abi.decode(payload.offchainInput, (Quote)).loanPrincipal);
    }

    /// @dev The router forwards a loan count, settlement calldata, and any remaining loan records.
    /// The signed order preimage in the signature supplies the UID. Settlement authenticates
    /// the actual trade against that same preimage when it calls the Protector's EIP-1271 verifier.
    function _orderSignature(bytes calldata callbackData, address protector)
        private
        pure
        returns (bytes memory signature)
    {
        uint256 remainingLoans = uint256(bytes32(callbackData[:32]));
        uint256 settlementEnd = callbackData.length - remainingLoans * Loan.ENCODED_LOAN_BYTE_SIZE;
        bytes calldata settlement = callbackData[32:settlementEnd];
        require(bytes4(settlement[:4]) == ICowSettlement.settle.selector, IAavePositionProtector.InvalidLoan());

        (,, GPv2Trade.Data[] memory trades) = abi.decode(settlement[4:], (uint256, uint256, GPv2Trade.Data[]));
        for (uint256 i; i < trades.length; ++i) {
            GPv2Trade.Data memory trade = trades[i];
            bytes memory encoded = trade.signature;
            if (encoded.length <= 20 || address(bytes20(encoded)) != protector) continue;
            (,,,, GPv2Signing.Scheme scheme) = GPv2Trade.extractFlags(trade.flags);
            if (scheme != GPv2Signing.Scheme.Eip1271) continue;
            require(signature.length == 0, IAavePositionProtector.InvalidLoan());

            // GPv2 prefixes each EIP-1271 signature with its 20-byte verifier address.
            signature = new bytes(encoded.length - 20);
            assembly ("memory-safe") {
                mcopy(add(signature, 32), add(encoded, 52), mload(signature))
            }
        }
        require(signature.length != 0, IAavePositionProtector.InvalidLoan());
    }

    /// @inheritdoc IConditionalOrderGenerator
    function getTradeableOrder(address owner, address, bytes32, bytes calldata, bytes calldata offchainInput)
        public
        view
        override
        returns (GPv2Order.Data memory order)
    {
        // Watchtower must supply a quote.
        if (offchainInput.length == 0) revert IConditionalOrder.PollTryNextBlock("repayment quote required");
        Quote memory quote = abi.decode(offchainInput, (Quote));
        require(
            address(quote.sellToken) != address(0) && address(quote.buyToken) != address(0)
                && quote.sellToken != quote.buyToken && quote.sellAmount != 0 && quote.loanPrincipal != 0
                && quote.buyAmount >= quote.loanPrincipal,
            IConditionalOrder.OrderNotValid("invalid repayment quote")
        );

        // The signed order commits to the loan principal even if Aave's fee changes after quoting.
        bytes32 appData = keccak256(
            abi.encodePacked(
                '{"metadata":{"utm":{"utmContent":"aave-loan-',
                Strings.toString(quote.loanPrincipal),
                '"',
                quote.appDataSuffix
            )
        );

        order = GPv2Order.Data({
            sellToken: quote.sellToken,
            buyToken: quote.buyToken,
            receiver: owner,
            sellAmount: quote.sellAmount,
            buyAmount: quote.buyAmount,
            validTo: quote.validTo,
            appData: appData,
            feeAmount: 0, // Watchtower includes the CoW fee in sellAmount.
            kind: GPv2Order.KIND_BUY,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
        if (!IAaveProtectionTrigger(owner).isOrderEligible(order)) {
            revert IConditionalOrder.PollTryNextBlock("position outside protection trigger");
        }
    }
}

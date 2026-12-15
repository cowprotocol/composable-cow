// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Test, Vm} from "aave-v4/lib/forge-std/src/Test.sol";
import {IPool, DataTypes} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {PercentageMath} from "aave-v3-origin/contracts/protocol/libraries/math/PercentageMath.sol";
import {
    GPv2Interaction,
    GPv2Order,
    GPv2Settlement,
    GPv2Signing,
    GPv2Trade,
    IERC20 as SettlementToken
} from "cowprotocol/contracts/GPv2Settlement.sol";
import {Loan, IFlashLoanRouter} from "../../src/vendored/IFlashLoanRouter.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {GPv2TradeEncoder} from "../vendored/GPv2TradeEncoder.sol";

abstract contract AaveFork is Test {
    struct Fill {
        GPv2Order.Data order;
        bytes signature;
        bytes uid;
        uint256 principal;
        uint256 spent; // WETH sold by the solver.
    }

    GPv2Settlement internal constant SETTLEMENT = GPv2Settlement(payable(0x9008D19f58AAbD9eD0D60971565AA8510560ab41));
    IFlashLoanRouter internal constant ROUTER = IFlashLoanRouter(0x9da8B48441583a2b93e2eF8213aAD0EC0b392C69);
    ComposableCoW internal constant REGISTRY = ComposableCoW(0xfdaFc9d1902f4e0b84f65F49f244b32b31013b74);
    IConditionalOrder.ConditionalOrderParams internal orderParams;

    function _settle(Fill memory fill, address lender, address solver) internal {
        SettlementToken[] memory tokens = new SettlementToken[](2);
        tokens[0] = fill.order.sellToken;
        tokens[1] = fill.order.buyToken;
        uint256[] memory prices = new uint256[](2);
        prices[0] = fill.order.buyAmount;
        prices[1] = fill.spent;
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        GPv2Order.Data memory order = fill.order;
        trades[0] = GPv2Trade.Data({
            sellTokenIndex: 0,
            buyTokenIndex: 1,
            receiver: order.receiver,
            sellAmount: order.sellAmount,
            buyAmount: order.buyAmount,
            validTo: order.validTo,
            appData: order.appData,
            feeAmount: 0,
            flags: GPv2TradeEncoder.encodeFlags(order, GPv2Signing.Scheme.Eip1271),
            executedAmount: order.buyAmount,
            signature: abi.encodePacked(order.receiver, fill.signature)
        });

        GPv2Interaction.Data[][3] memory interactions;
        bytes memory settlement = abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions));
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(fill.principal, order.receiver, lender, address(order.buyToken));

        vm.prank(solver);
        ROUTER.flashLoanAndSettle(loans, settlement);
    }

    function _preview(address owner, bytes memory input, uint256 principal, uint256 spent)
        internal
        view
        returns (Fill memory fill)
    {
        (fill.order, fill.signature) =
            REGISTRY.getTradeableOrderWithSignature(owner, orderParams, input, new bytes32[](0));
        fill.uid = _uid(fill.order);
        fill.principal = principal;
        fill.spent = spent;
    }

    function _uid(GPv2Order.Data memory order) private view returns (bytes memory uid) {
        uid = new bytes(GPv2Order.UID_LENGTH);
        GPv2Order.packOrderUidParams(
            uid, GPv2Order.hash(order, SETTLEMENT.domainSeparator()), order.receiver, order.validTo
        );
    }

    // The setup touches the same contracts. Clear their warm slots before measuring ERC-1271 verification.
    function _coolSignatureReads(address owner, bytes memory request) private {
        vm.startStateDiffRecording();
        (bool ok,) = owner.staticcall(request);
        require(ok, "Signature check failed");
        Vm.AccountAccess[] memory reads = vm.stopAndReturnStateDiff();
        for (uint256 i; i < reads.length; ++i) {
            vm.cool(reads[i].account);
        }
    }

    // watchtowerFork.cjs repeats the same setup for each batch of reads and returns the actual signed order.
    function _watchtower(IAavePositionProtector owner, bytes32 expectedPair) internal returns (Fill memory fill) {
        bytes32[] memory pairs = owner.pairIds();
        assertEq(pairs[1], expectedPair);
        assertEq(owner.quoteInputs(pairs[0]).position.allowance, 0);
        IAavePositionProtector.PositionQuoteData memory quote = owner.quoteInputs(expectedPair);
        assertGt(quote.position.collateralBalance, 0);
        bytes memory calls = vm.envOr("WATCHTOWER_CALLS", bytes(""));
        if (calls.length != 0) {
            (address[] memory targets, bytes[] memory data) = abi.decode(calls, (address[], bytes[]));
            for (uint256 i; i < targets.length; ++i) {
                if (data[i].length == 0) {
                    emit log_named_bytes("Reply", targets[i].code);
                } else {
                    if (bytes4(data[i]) == 0x1626ba7e) _coolSignatureReads(targets[i], data[i]);
                    (bool ok, bytes memory reply) = targets[i].staticcall(data[i]);
                    if (bytes4(data[i]) == 0x1626ba7e) {
                        emit log_named_uint("VerificationGas", vm.lastCallGas().gasTotalUsed);
                    }
                    require(ok, "Watchtower read failed");
                    emit log_named_bytes("Reply", reply);
                }
            }
            return fill;
        }
        fill.signature = vm.envOr("WATCHTOWER_SIGNATURE", bytes(""));
        if (fill.signature.length == 0) {
            emit log_named_address("Protector", address(owner));
            emit log_named_address("Handler", address(orderParams.handler));
            emit log_named_address("Registry", address(REGISTRY));
            emit log_named_address("Settlement", address(SETTLEMENT));
            emit log_named_bytes32("Codehash", address(owner).codehash);
            emit log_named_uint("Timestamp", block.timestamp);
            emit log_named_uint("Block", block.number);
            emit log_named_uint("WETH", quote.collateralOraclePrice);
            emit log_named_uint("USDC", quote.debtOraclePrice);
            return fill;
        }
        fill.order = abi.decode(fill.signature, (GPv2Order.Data));
        fill.uid = _uid(fill.order);
        assertEq(fill.uid, vm.envBytes("WATCHTOWER_UID"));
        assertEq(fill.order.receiver, address(owner));
        assertEq(address(fill.order.sellToken), address(quote.config.collateralToken));
        assertEq(address(fill.order.buyToken), address(quote.config.debtToken));
        assertEq(fill.order.kind, GPv2Order.KIND_BUY);
        assertTrue(fill.order.partiallyFillable);
        fill.principal = vm.envUint("WATCHTOWER_PRINCIPAL");
        fill.spent = fill.order.sellAmount * 99 / 100;
        uint256 premium = PercentageMath.percentMulCeil(fill.principal, quote.flashLoanFeeBps);
        assertEq(fill.order.buyAmount, fill.principal + premium);
        assertLe(fill.order.sellAmount, quote.position.allowance);
        emit log_named_uint("Premium", premium);
        vm.expectEmit(quote.flashLender);
        emit IPool.FlashLoan(
            address(owner),
            address(owner),
            address(fill.order.buyToken),
            fill.principal,
            DataTypes.InterestRateMode.NONE,
            premium,
            0
        );
    }

    function _checkFill(Fill memory fill, uint256 debit, uint256 repaid, uint256 health, uint256 target) internal {
        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
        assertApproxEqAbs(debit, fill.spent, 10);
        assertLe(debit, fill.order.sellAmount);
        assertApproxEqAbs(repaid, fill.principal, 3);
        assertGe(health, target);
        emit log_named_uint("WethDebited", debit);
        emit log_named_uint("UsdcRepaid", repaid);
        emit log_named_uint("Health", health);
    }
}

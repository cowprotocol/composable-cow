// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Test, Vm} from "aave-v4/lib/forge-std/src/Test.sol";
import {IPool, DataTypes} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {PercentageMath} from "aave-v3-origin/contracts/protocol/libraries/math/PercentageMath.sol";
import {GPv2Order, GPv2Settlement} from "cowprotocol/contracts/GPv2Settlement.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";

abstract contract AaveFork is Test {
    struct Fill {
        GPv2Order.Data order;
        bytes signature;
        bytes uid;
        uint256 principal;
        uint256 spent; // WETH sold by the solver.
    }

    GPv2Settlement internal constant SETTLEMENT = GPv2Settlement(payable(0x9008D19f58AAbD9eD0D60971565AA8510560ab41));
    ComposableCoW internal constant REGISTRY = ComposableCoW(0xfdaFc9d1902f4e0b84f65F49f244b32b31013b74);
    IConditionalOrder.ConditionalOrderParams internal orderParams;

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
        bytes memory calls = vm.envOr("WATCHTOWER_CALLS", bytes(""));
        if (calls.length != 0) {
            (address[] memory targets, bytes[] memory data) = abi.decode(calls, (address[], bytes[]));
            for (uint256 i; i < targets.length; ++i) {
                if (data[i].length == 0) {
                    emit log_named_bytes("Reply", targets[i].code);
                } else {
                    bool verify = bytes4(data[i]) == 0x1626ba7e;
                    if (verify) _coolSignatureReads(targets[i], data[i]);
                    (bool ok, bytes memory reply) = targets[i].staticcall(data[i]);
                    if (verify) emit log_named_uint("VerificationGas", vm.lastCallGas().gasTotalUsed);
                    require(ok, "Watchtower read failed");
                    emit log_named_bytes("Reply", reply);
                }
            }
            return fill;
        }
        bytes32[] memory pairs = owner.pairIds();
        assertEq(pairs[1], expectedPair);
        assertEq(owner.quoteInputs(pairs[0]).position.allowance, 0);
        IAavePositionProtector.PositionQuoteData memory quote = owner.quoteInputs(expectedPair);
        assertGt(quote.position.collateralBalance, 0);
        fill.signature = vm.envOr("WATCHTOWER_SIGNATURE", bytes(""));
        if (fill.signature.length == 0) {
            emit log_named_address("Protector", address(owner));
            emit log_named_address("Handler", address(orderParams.handler));
            emit log_named_address("Registry", address(REGISTRY));
            emit log_named_address("Settlement", address(SETTLEMENT));
            emit log_named_bytes32("Codehash", address(owner).codehash);
            emit log_named_uint("Timestamp", block.timestamp);
            emit log_named_uint("Block", block.number);
            return fill;
        }
        fill.order = abi.decode(fill.signature, (GPv2Order.Data));
        // Check the UID from Watchtower against Settlement's fill record after the trade.
        fill.uid = vm.envBytes("WATCHTOWER_UID");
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

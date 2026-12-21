// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.0 <0.9.0;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {GPv2Order, IConditionalOrder} from "../src/BaseConditionalOrder.sol";
import {PerpetualStableSwap, NOT_FUNDED} from "../src/types/PerpetualStableSwap.sol";
import {MockERC20} from "./helpers/Tokens.t.sol";

contract PerpetualStableSwapTest is Test {
    PerpetualStableSwap private stableSwap;

    IERC20 private tokenA;
    IERC20 private tokenB;

    address private constant OWNER = address(0xBEEF);

    function setUp() public {
        stableSwap = new PerpetualStableSwap();

        tokenA = IERC20(address(new MockERC20("Token A", "A")));
        tokenB = IERC20(address(new MockERC20("Token B", "B")));

        vm.mockCall(address(tokenA), abi.encodeWithSelector(tokenA.decimals.selector), abi.encode(uint8(6)));
    }

    function test_getTradeableOrder_SellsTokenAWhenBalanceIsHigher() public {
        deal(address(tokenA), OWNER, 100e6);
        deal(address(tokenB), OWNER, 50e18);

        GPv2Order.Data memory order = _getOrder(0);

        assertEq(address(order.sellToken), address(tokenA));
        assertEq(address(order.buyToken), address(tokenB));
        assertEq(order.sellAmount, 100e6);
        assertEq(order.buyAmount, 100e18);
    }

    function test_getTradeableOrder_SellsTokenBWhenBalanceIsHigher() public {
        deal(address(tokenA), OWNER, 20e6);
        deal(address(tokenB), OWNER, 80e18);

        GPv2Order.Data memory order = _getOrder(0);

        assertEq(address(order.sellToken), address(tokenB));
        assertEq(address(order.buyToken), address(tokenA));
        assertEq(order.sellAmount, 80e18);
        assertEq(order.buyAmount, 80e6);
    }

    function test_getTradeableOrder_AppliesSpread() public {
        deal(address(tokenA), OWNER, 100e6);
        deal(address(tokenB), OWNER, 50e18);

        GPv2Order.Data memory order = _getOrder(100);

        assertEq(order.sellAmount, 100e6);
        assertEq(order.buyAmount, 101e18);
    }

    function test_getTradeableOrder_RevertsWhenNotFunded() public {
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, NOT_FUNDED));

        _getOrder(0);
    }

    function test_getTradeableOrder_UsesValidityBuckets() public {
        deal(address(tokenA), OWNER, 100e6);

        vm.warp(3601);
        GPv2Order.Data memory firstOrder = _getOrder(0);
        assertEq(firstOrder.validTo, 7200);

        vm.warp(7199);
        GPv2Order.Data memory secondOrder = _getOrder(0);
        assertEq(secondOrder.validTo, firstOrder.validTo);

        vm.warp(7200);
        GPv2Order.Data memory thirdOrder = _getOrder(0);
        assertEq(thirdOrder.validTo, 10800);
    }

    function testFuzz_getTradeableOrder_SellsHigherBalance(uint256 amountA, uint256 amountB) public {
        amountA = bound(amountA, 1, 1_000_000);
        amountB = bound(amountB, 1, 1_000_000);

        deal(address(tokenA), OWNER, amountA * 1e6);
        deal(address(tokenB), OWNER, amountB * 1e18);

        GPv2Order.Data memory order = _getOrder(0);

        if (amountA > amountB) {
            assertEq(address(order.sellToken), address(tokenA));
            assertEq(address(order.buyToken), address(tokenB));
            assertEq(order.sellAmount, amountA * 1e6);
            assertEq(order.buyAmount, amountA * 1e18);
        } else {
            assertEq(address(order.sellToken), address(tokenB));
            assertEq(address(order.buyToken), address(tokenA));
            assertEq(order.sellAmount, amountB * 1e18);
            assertEq(order.buyAmount, amountB * 1e6);
        }
    }

    function _getOrder(uint256 halfSpreadBps) internal view returns (GPv2Order.Data memory) {
        PerpetualStableSwap.Data memory data = PerpetualStableSwap.Data({
            tokenA: tokenA,
            tokenB: tokenB,
            validityBucketSeconds: 1 hours,
            halfSpreadBps: halfSpreadBps,
            appData: bytes32(0)
        });

        return stableSwap.getTradeableOrder(OWNER, address(0), bytes32(0), abi.encode(data), bytes(""));
    }
}

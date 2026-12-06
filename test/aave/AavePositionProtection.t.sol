// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";

contract AavePositionProtectionTest is Test {
    function test_fullBuyOrderIsBoundToSetup() external {
        AavePositionProtection handler = new AavePositionProtection();
        uint256 sellAmount = 1 ether;
        uint32 validTo = uint32(block.timestamp + 5 minutes);
        AavePositionProtection.Quote memory quote = AavePositionProtection.Quote(
            IERC20(makeAddr("collateral")), IERC20(makeAddr("debt")), sellAmount, 1e6, "}}}", validTo, 999_500
        );
        address sender = makeAddr("sender");
        bytes32[2] memory appData;

        for (uint256 i; i < appData.length; ++i) {
            bytes32 setupId = bytes32(i + 1);
            GPv2Order.Data memory order =
                handler.getTradeableOrder(address(this), sender, bytes32(0), abi.encode(setupId), abi.encode(quote));
            assertEq(address(order.sellToken), address(quote.sellToken));
            assertEq(address(order.buyToken), address(quote.buyToken));
            assertEq(order.kind, GPv2Order.KIND_BUY);
            assertEq(order.sellAmount, sellAmount);
            assertEq(order.buyAmount, 1e6);
            assertEq(order.feeAmount, 0);
            assertEq(order.receiver, address(this));
            assertFalse(order.partiallyFillable);
            appData[i] = order.appData;
            ++quote.loanPrincipal;
            GPv2Order.Data memory differentLoan =
                handler.getTradeableOrder(address(this), sender, bytes32(0), abi.encode(setupId), abi.encode(quote));
            assertTrue(order.appData != differentLoan.appData);
            --quote.loanPrincipal;
        }

        assertTrue(appData[0] != appData[1]);
    }
}

// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";

contract AavePositionProtectionTest is Test {
    function test_buildsOrderFromQuote() external {
        AavePositionProtection handler = new AavePositionProtection();
        uint256 sellAmount = 1 ether;
        uint256 buyAmount = 1e6;
        uint32 validTo = uint32(block.timestamp + 5 minutes);
        bytes32 appData = keccak256("quote app data");
        address owner = makeAddr("protector");
        address collateral = makeAddr("collateral");
        address debt = makeAddr("debt");
        bytes memory quote = abi.encode(
            AavePositionProtection.Quote(IERC20(collateral), IERC20(debt), sellAmount, buyAmount, appData, validTo)
        );

        GPv2Order.Data memory order = handler.getTradeableOrder(owner, address(0), bytes32(0), "", quote);
        assertEq(order.appData, appData);
        assertEq(address(order.sellToken), collateral);
        assertEq(address(order.buyToken), debt);
        assertEq(order.sellAmount, sellAmount);
        assertEq(order.buyAmount, buyAmount);
        assertEq(order.receiver, owner);
        assertFalse(order.partiallyFillable);
    }
}

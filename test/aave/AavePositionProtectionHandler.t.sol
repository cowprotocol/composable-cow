// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {Test} from "forge-std/Test.sol";

import {AavePositionProtectionHandler} from "../../src/aave/AavePositionProtectionHandler.sol";
import {IPositionProtectionOrderValidator} from "../../src/aave/interfaces/IPositionProtectionOrderValidator.sol";

contract AavePositionProtectionHandlerTest is Test {
    function test_buildsOrderWithQuotedAppData() external {
        AavePositionProtectionHandler handler = new AavePositionProtectionHandler();
        uint256 sellAmount = 1 ether;
        uint256 buyAmount = 1e6;
        uint32 validTo = uint32(block.timestamp + 5 minutes);
        bytes32 appData = keccak256("quote app data");
        bytes memory quote = abi.encode(AavePositionProtectionHandler.Quote(sellAmount, buyAmount, appData, validTo));
        address sender = makeAddr("sender");
        address collateral = makeAddr("collateral");
        address debt = makeAddr("debt");
        bytes memory validation =
            abi.encodeCall(IPositionProtectionOrderValidator.validateOrder, (sellAmount, validTo, sender));
        vm.mockCall(address(this), validation, abi.encode(collateral, debt));
        vm.expectCall(address(this), validation);

        GPv2Order.Data memory order = handler.getTradeableOrder(address(this), sender, bytes32(0), "", quote);
        assertEq(order.appData, appData);
        assertEq(address(order.sellToken), collateral);
        assertEq(address(order.buyToken), debt);
        assertEq(order.sellAmount, sellAmount);
        assertEq(order.buyAmount, buyAmount);
        assertEq(order.receiver, address(this));
        assertFalse(order.partiallyFillable);
    }
}

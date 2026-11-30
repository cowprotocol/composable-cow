// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {Test} from "forge-std/Test.sol";

import {AavePositionProtectionHandler} from "../../src/aave/AavePositionProtectionHandler.sol";
import {IPositionProtectionOrderValidator} from "../../src/aave/interfaces/IPositionProtectionOrderValidator.sol";

contract AavePositionProtectionHandlerTest is Test {
    function test_newSetupChangesOrderIdentity() external {
        AavePositionProtectionHandler handler = new AavePositionProtectionHandler();
        uint256 sellAmount = 1 ether;
        uint32 validTo = uint32(block.timestamp + 5 minutes);
        bytes memory quote = abi.encode(AavePositionProtectionHandler.Quote(sellAmount, 1e6, "}}}", validTo));
        address sender = makeAddr("sender");
        bytes32[2] memory appData;

        for (uint256 i; i < appData.length; ++i) {
            bytes32 setupId = bytes32(i + 1);
            bytes memory validation =
                abi.encodeCall(IPositionProtectionOrderValidator.validateOrder, (setupId, sellAmount, validTo, sender));
            vm.mockCall(address(this), validation, abi.encode(makeAddr("collateral"), makeAddr("debt")));
            vm.expectCall(address(this), validation);
            GPv2Order.Data memory order =
                handler.getTradeableOrder(address(this), sender, bytes32(0), abi.encode(setupId), quote);
            assertEq(order.receiver, address(this));
            assertFalse(order.partiallyFillable);
            appData[i] = order.appData;
        }

        assertTrue(appData[0] != appData[1]);
    }
}

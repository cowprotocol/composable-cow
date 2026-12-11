// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {GPv2Order, IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {
    AavePartialPositionProtection, IPartialPositionProtector
} from "../../src/types/AavePartialPositionProtection.sol";

contract AavePartialPositionProtectionTest is Test {
    AavePartialPositionProtection internal handler;
    address internal owner;
    bytes32 internal constant DOMAIN = keccak256("local settlement domain");
    bytes internal constant DOCUMENT = '{"appCode":"aave-protection-11","metadata":{}}';

    function setUp() public {
        handler = new AavePartialPositionProtection();
        owner = makeAddr("partial protector");
        address registry = makeAddr("local registry");
        vm.mockCall(owner, abi.encodeCall(IPartialPositionProtector.composableCoW, ()), abi.encode(registry));
        vm.mockCall(registry, abi.encodeWithSignature("domainSeparator()"), abi.encode(DOMAIN));
    }

    function input(uint256 generation, bytes memory document, bytes32 appData) private view returns (bytes memory) {
        return bytes.concat(
            abi.encode(
                IERC20(address(1)), IERC20(address(2)), 30, 20, appData, uint32(block.timestamp + 120), generation
            ),
            document
        );
    }

    function test_previewBindsBuyBudgetAndRegistration() external {
        vm.mockCall(
            owner, abi.encodeWithSelector(IPartialPositionProtector.partialOrderEligible.selector), abi.encode(true)
        );
        GPv2Order.Data memory order =
            handler.getTradeableOrder(owner, address(0), 0, "", input(11, DOCUMENT, keccak256(DOCUMENT)));
        assertEq(order.receiver, owner);
        assertEq(order.sellAmount, 30);
        assertEq(order.buyAmount, 20);
        assertEq(order.appData, keccak256(DOCUMENT));
        assertEq(order.kind, GPv2Order.KIND_BUY);
        assertEq(order.feeAmount, 0);
        assertTrue(order.partiallyFillable);
        assertEq(order.sellTokenBalance, GPv2Order.BALANCE_ERC20);
        assertEq(order.buyTokenBalance, GPv2Order.BALANCE_ERC20);
        vm.mockCall(
            owner,
            abi.encodeCall(IPartialPositionProtector.partialOrderEligible, (GPv2Order.hash(order, DOMAIN), 11)),
            abi.encode(false)
        );
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "position ineligible"));
        handler.getTradeableOrder(owner, address(0), 0, "", input(11, DOCUMENT, keccak256(DOCUMENT)));
    }

    function test_rejectsNewGenerationWithOldDocument() external {
        vm.expectRevert(
            abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, "different registration app data")
        );
        handler.getTradeableOrder(owner, address(0), 0, "", input(12, DOCUMENT, keccak256(DOCUMENT)));
    }

    function test_rejectsDifferentDocumentWithOldHash() external {
        vm.expectRevert(
            abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, "different registration app data")
        );
        handler.getTradeableOrder(
            owner, address(0), 0, "", input(11, bytes.concat(DOCUMENT, bytes(" ")), keccak256(DOCUMENT))
        );
    }
}

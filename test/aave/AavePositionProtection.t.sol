// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";

contract AavePositionProtectionTest is Test {
    AavePositionProtection private handler = new AavePositionProtection();
    uint256 private healthFactor = 1.2 ether;

    function test_validQuoteWaitsAboveTriggerAndIsReturnedAtTrigger() external {
        bytes memory quote = abi.encode(_quote());
        healthFactor = 1.21 ether;
        vm.expectRevert(
            abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "position or sell limit ineligible")
        );
        handler.getTradeableOrder(address(this), address(0), 0, "", quote);

        healthFactor = 1.2 ether;
        assertEq(handler.getTradeableOrder(address(this), address(0), 0, "", quote).receiver, address(this));
    }

    function test_missingQuoteRequestsAnotherPoll() external {
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "repayment quote required"));
        handler.getTradeableOrder(address(this), address(0), 0, "", "");
    }

    function test_rejectsQuotedSaleAboveAllowanceAtTrigger() external {
        AavePositionProtection.Quote memory q = _quote();
        q.sellAmount = 1 ether + 1;
        vm.expectRevert(
            abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "position or sell limit ineligible")
        );
        handler.getTradeableOrder(address(this), address(0), 0, "", abi.encode(q));
    }

    function test_rejectsMalformedQuote() external {
        vm.expectRevert();
        handler.getTradeableOrder(address(this), address(0), 0, "", hex"01");
    }

    function testFuzz_invalidQuoteRevertsBeforeEligibility(AavePositionProtection.Quote memory q) external {
        vm.assume(address(q.sellToken) != address(0) && address(q.buyToken) != address(0) && q.sellToken != q.buyToken);
        vm.assume(q.sellAmount != 0 && q.buyAmount != 0);
        healthFactor = 2 ether;

        IERC20 sell = q.sellToken;
        IERC20 buy = q.buyToken;
        q.sellToken = IERC20(address(0));
        _expectInvalid(q);
        q.sellToken = sell;
        q.buyToken = IERC20(address(0));
        _expectInvalid(q);
        q.buyToken = sell;
        _expectInvalid(q);
        q.buyToken = buy;

        uint256 sellAmount = q.sellAmount;
        q.sellAmount = 0;
        _expectInvalid(q);
        q.sellAmount = sellAmount;
        q.buyAmount = 0;
        _expectInvalid(q);
    }

    function testFuzz_fullBuyOrderPreservesQuote(AavePositionProtection.Quote memory quote) external {
        vm.assume(
            address(quote.sellToken) != address(0) && address(quote.buyToken) != address(0)
                && quote.sellToken != quote.buyToken
        );
        vm.assume(quote.buyAmount != 0);
        quote.sellAmount = bound(quote.sellAmount, 1, 1 ether);
        address sender = makeAddr("sender");
        vm.expectCall(
            address(this), abi.encodeCall(this.isOrderEligible, (quote.sellAmount, keccak256(abi.encode(quote))))
        );
        GPv2Order.Data memory order =
            handler.getTradeableOrder(address(this), sender, bytes32(0), "", abi.encode(quote));
        assertEq(address(order.sellToken), address(quote.sellToken));
        assertEq(address(order.buyToken), address(quote.buyToken));
        assertEq(order.kind, GPv2Order.KIND_BUY);
        assertEq(order.sellAmount, quote.sellAmount);
        assertEq(order.buyAmount, quote.buyAmount);
        assertEq(order.feeAmount, 0);
        assertEq(order.receiver, address(this));
        assertEq(order.validTo, quote.validTo);
        assertEq(order.buyTokenBalance, GPv2Order.BALANCE_ERC20);
        assertEq(order.sellTokenBalance, GPv2Order.BALANCE_ERC20);
        assertFalse(order.partiallyFillable);
        assertEq(order.appData, quote.appData);
    }

    function isOrderEligible(uint256 sellLimit, bytes32) external view returns (bool) {
        return sellLimit <= 1 ether && healthFactor > 1 ether && healthFactor <= 1.2 ether;
    }

    function _expectInvalid(AavePositionProtection.Quote memory q) private {
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, "invalid repayment quote"));
        handler.getTradeableOrder(address(this), address(0), 0, "", abi.encode(q));
    }

    function _quote() private pure returns (AavePositionProtection.Quote memory) {
        return
            AavePositionProtection.Quote(IERC20(address(1)), IERC20(address(2)), 1 ether, 1e6, keccak256("quote"), 3600);
    }
}

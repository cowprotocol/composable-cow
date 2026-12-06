// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";

contract AavePositionProtectionTest is Test {
    uint256 private healthFactor = 1.2 ether;

    function isOrderEligible(uint256 sellLimit, bytes32) external view returns (bool) {
        return sellLimit <= 1 ether && healthFactor > 1 ether && healthFactor <= 1.2 ether;
    }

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

    AavePositionProtection private handler = new AavePositionProtection();

    function test_missingQuoteRequestsAnotherPoll() external {
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "repayment quote required"));
        handler.getTradeableOrder(address(this), address(0), 0, "", "");
    }

    function test_validatesQuoteBeforeCheckingEligibility() external {
        healthFactor = 1.21 ether;
        AavePositionProtection.Quote memory q = _quote();
        q.sellAmount = 0;
        _expectInvalid(q);
    }

    function test_rejectsQuotedSaleAboveCapAtTrigger() external {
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

    function _quote() private pure returns (AavePositionProtection.Quote memory) {
        return AavePositionProtection.Quote(IERC20(address(1)), IERC20(address(2)), 1 ether, 1e6, "}}}", 3600, 999_500);
    }

    function _expectInvalid(AavePositionProtection.Quote memory q) private {
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, "invalid repayment quote"));
        handler.getTradeableOrder(address(this), address(0), 0, "", abi.encode(q));
    }

    function test_rejectsZeroSellToken() external {
        AavePositionProtection.Quote memory q = _quote();
        q.sellToken = IERC20(address(0));
        _expectInvalid(q);
    }

    function test_rejectsZeroBuyToken() external {
        AavePositionProtection.Quote memory q = _quote();
        q.buyToken = IERC20(address(0));
        _expectInvalid(q);
    }

    function test_rejectsIdenticalTokens() external {
        AavePositionProtection.Quote memory q = _quote();
        q.buyToken = q.sellToken;
        _expectInvalid(q);
    }

    function test_rejectsZeroSellAmount() external {
        AavePositionProtection.Quote memory q = _quote();
        q.sellAmount = 0;
        _expectInvalid(q);
    }

    function test_rejectsZeroBuyAmount() external {
        AavePositionProtection.Quote memory q = _quote();
        q.buyAmount = 0;
        _expectInvalid(q);
    }

    function test_rejectsZeroPrincipal() external {
        AavePositionProtection.Quote memory q = _quote();
        q.loanPrincipal = 0;
        _expectInvalid(q);
    }

    function test_rejectsUncoveredPrincipal() external {
        AavePositionProtection.Quote memory q = _quote();
        q.loanPrincipal = q.buyAmount + 1;
        _expectInvalid(q);
    }

    function test_fullBuyOrderCommitsToLoanPrincipal() external {
        uint256 sellAmount = 1 ether;
        uint32 validTo = uint32(block.timestamp + 5 minutes);
        AavePositionProtection.Quote memory quote = AavePositionProtection.Quote(
            IERC20(makeAddr("collateral")), IERC20(makeAddr("debt")), sellAmount, 1e6, "}}}", validTo, 999_500
        );
        address sender = makeAddr("sender");
        GPv2Order.Data memory order =
            handler.getTradeableOrder(address(this), sender, bytes32(0), "", abi.encode(quote));
        assertEq(address(order.sellToken), address(quote.sellToken));
        assertEq(address(order.buyToken), address(quote.buyToken));
        assertEq(order.kind, GPv2Order.KIND_BUY);
        assertEq(order.sellAmount, sellAmount);
        assertEq(order.buyAmount, 1e6);
        assertEq(order.feeAmount, 0);
        assertEq(order.receiver, address(this));
        assertEq(order.validTo, validTo);
        assertEq(order.buyTokenBalance, GPv2Order.BALANCE_ERC20);
        assertEq(order.sellTokenBalance, GPv2Order.BALANCE_ERC20);
        assertFalse(order.partiallyFillable);
        ++quote.loanPrincipal;
        GPv2Order.Data memory differentLoan =
            handler.getTradeableOrder(address(this), sender, bytes32(0), "", abi.encode(quote));
        assertTrue(order.appData != differentLoan.appData);
    }
}

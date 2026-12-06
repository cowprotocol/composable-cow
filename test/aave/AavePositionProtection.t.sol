// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {AavePositionProtection, IAaveProtectionTrigger} from "../../src/types/AavePositionProtection.sol";

contract AavePositionProtectionTest is Test, IAaveProtectionTrigger {
    uint256 private healthFactor = 1.2 ether;

    function isOrderEligible(bytes calldata, GPv2Order.Data calldata) external view override returns (bool) {
        return healthFactor > 1 ether && healthFactor <= 1.2 ether;
    }

    function test_validQuoteWaitsAboveTriggerAndIsReturnedAtTrigger() external {
        bytes memory quote = abi.encode(_quote());
        healthFactor = 1.21 ether;
        vm.expectRevert(
            abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "position outside protection trigger")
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

    function test_rejectsMalformedQuote() external {
        vm.expectRevert();
        handler.getTradeableOrder(address(this), address(0), 0, "", hex"01");
    }

    function _quote() private pure returns (AavePositionProtection.Quote memory) {
        return AavePositionProtection.Quote(IERC20(address(1)), IERC20(address(2)), 1 ether, 1e6, bytes32(0), 3600);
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

    function test_buildsOrderFromQuote() external {
        uint256 sellAmount = 1 ether;
        uint256 buyAmount = 1e6;
        uint32 validTo = uint32(block.timestamp + 5 minutes);
        bytes32 appData = keccak256("quote app data");
        address owner = address(this);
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
        assertEq(order.validTo, validTo);
        assertEq(order.buyTokenBalance, GPv2Order.BALANCE_ERC20);
        assertEq(order.sellTokenBalance, GPv2Order.BALANCE_ERC20);
        assertEq(order.kind, GPv2Order.KIND_SELL);
        assertEq(order.feeAmount, 0);
        assertFalse(order.partiallyFillable);
    }
}

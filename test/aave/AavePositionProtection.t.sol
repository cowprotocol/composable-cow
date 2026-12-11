// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";

contract AavePositionProtectionTest is Test {
    uint256 internal constant DEFAULT_SELL_AMOUNT = 1 ether;
    uint256 internal constant DEFAULT_BUY_AMOUNT = 1e6;
    uint256 internal constant GENERATION = 11;
    bytes internal constant DOCUMENT = '{"appCode":"aave-protection-11","metadata":{}}';

    AavePositionProtection internal handler;
    address internal protector;

    /// @notice Deploys the handler and defaults the Protector to accepting quotes.
    function setUp() public {
        handler = new AavePositionProtection();
        protector = makeAddr("protector");
        _mockProtectorEligibility(true);
    }

    function test_revertWhen_PollTryNextBlock_quoteIsMissing() external {
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "repayment quote required"));
        handler.getTradeableOrder(protector, address(0), 0, "", "");
    }

    function test_revertWhen_OrderNotValid_sellTokenIsZero() external {
        AavePositionProtection.Quote memory quote = _defaultQuote();
        quote.sellToken = IERC20(address(0));
        _assertInvalidQuoteTakesPrecedence(quote);
    }

    function test_revertWhen_OrderNotValid_buyTokenIsZero() external {
        AavePositionProtection.Quote memory quote = _defaultQuote();
        quote.buyToken = IERC20(address(0));
        _assertInvalidQuoteTakesPrecedence(quote);
    }

    function test_revertWhen_OrderNotValid_tokensAreIdentical() external {
        AavePositionProtection.Quote memory quote = _defaultQuote();
        quote.buyToken = quote.sellToken;
        _assertInvalidQuoteTakesPrecedence(quote);
    }

    function test_revertWhen_OrderNotValid_sellAmountIsZero() external {
        _assertInvalidQuoteTakesPrecedence(_quoteWithAmounts(0, DEFAULT_BUY_AMOUNT));
    }

    function test_revertWhen_OrderNotValid_buyAmountIsZero() external {
        _assertInvalidQuoteTakesPrecedence(_quoteWithAmounts(DEFAULT_SELL_AMOUNT, 0));
    }

    function test_revertWhen_PollTryNextBlock_protectorRejectsQuote() external {
        bytes memory input = bytes.concat(abi.encode(_defaultQuote(), GENERATION), DOCUMENT);
        GPv2Order.Data memory order = handler.getTradeableOrder(protector, address(0), 0, "", input);
        vm.mockCall(
            protector, abi.encodeCall(IAavePositionProtector.isOrderEligible, (order, GENERATION)), abi.encode(false)
        );
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "position ineligible"));
        handler.getTradeableOrder(protector, address(0), 0, "", input);
    }

    function testFuzz_rejectsQuoteWithoutDocument(uint256 length) external {
        bytes memory input = new bytes(bound(length, 1, 7 * 32));
        vm.expectRevert(
            abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, "invalid partial quote length")
        );
        handler.getTradeableOrder(protector, address(0), 0, "", input);
    }

    function test_rejectsNewGenerationWithOldDocument() external {
        bytes memory input = bytes.concat(abi.encode(_defaultQuote(), GENERATION + 1), DOCUMENT);
        vm.expectRevert(
            abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, "different registration app data")
        );
        handler.getTradeableOrder(protector, address(0), 0, "", input);
    }

    function test_rejectsDifferentDocumentWithOldHash() external {
        bytes memory input = bytes.concat(abi.encode(_defaultQuote(), GENERATION), DOCUMENT, bytes(" "));
        vm.expectRevert(
            abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, "different registration app data")
        );
        handler.getTradeableOrder(protector, address(0), 0, "", input);
    }

    function test_fuzz_success_buildsPartiallyFillableBuyFromQuote(AavePositionProtection.Quote memory quote)
        external
    {
        vm.assume(
            address(quote.sellToken) != address(0) && address(quote.buyToken) != address(0)
                && quote.sellToken != quote.buyToken
        );
        vm.assume(quote.sellAmount != 0 && quote.buyAmount != 0);

        vm.assume(quote.validTo > block.timestamp);
        quote.appData = keccak256(DOCUMENT);
        bytes memory encodedQuote = bytes.concat(abi.encode(quote, GENERATION), DOCUMENT);
        GPv2Order.Data memory order = handler.getTradeableOrder(protector, makeAddr("sender"), 0, "", encodedQuote);

        assertEq(address(order.sellToken), address(quote.sellToken));
        assertEq(address(order.buyToken), address(quote.buyToken));
        assertEq(order.kind, GPv2Order.KIND_BUY);
        assertEq(order.sellAmount, quote.sellAmount);
        assertEq(order.buyAmount, quote.buyAmount);
        assertEq(order.feeAmount, 0);
        assertEq(order.receiver, protector);
        assertEq(order.validTo, quote.validTo);
        assertEq(order.buyTokenBalance, GPv2Order.BALANCE_ERC20);
        assertEq(order.sellTokenBalance, GPv2Order.BALANCE_ERC20);
        assertTrue(order.partiallyFillable);
        assertEq(order.appData, quote.appData);
    }

    /// @notice Checks that an invalid quote takes precedence over a Protector rejection.
    function _assertInvalidQuoteTakesPrecedence(AavePositionProtection.Quote memory quote) internal {
        _mockProtectorEligibility(false);
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.OrderNotValid.selector, "invalid partial quote"));
        handler.getTradeableOrder(protector, address(0), 0, "", bytes.concat(abi.encode(quote, GENERATION), DOCUMENT));
    }

    /// @notice Sets the Protector's response to eligibility checks.
    function _mockProtectorEligibility(bool eligible) internal {
        vm.mockCall(
            protector, abi.encodeWithSelector(IAavePositionProtector.isOrderEligible.selector), abi.encode(eligible)
        );
    }

    /// @notice Returns a valid quote using the default tokens, amounts, app data, and expiry.
    function _defaultQuote() internal pure returns (AavePositionProtection.Quote memory) {
        return _quoteWithAmounts(DEFAULT_SELL_AMOUNT, DEFAULT_BUY_AMOUNT);
    }

    /// @notice Returns a quote using the given amounts and defaults for the remaining fields.
    function _quoteWithAmounts(uint256 sellAmount, uint256 buyAmount)
        internal
        pure
        returns (AavePositionProtection.Quote memory)
    {
        return AavePositionProtection.Quote({
            sellToken: IERC20(address(1)),
            buyToken: IERC20(address(2)),
            sellAmount: sellAmount,
            buyAmount: buyAmount,
            appData: keccak256(DOCUMENT),
            validTo: 3600
        });
    }
}

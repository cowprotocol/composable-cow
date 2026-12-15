// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {AavePositionProtectionHandler} from "../../src/types/AavePositionProtectionHandler.sol";

contract AavePositionProtectionHandlerTest is Test {
    uint256 internal constant DEFAULT_SELL_AMOUNT = 1 ether;
    uint256 internal constant DEFAULT_BUY_AMOUNT = 1e6;

    AavePositionProtectionHandler internal handler;
    address internal protector;

    /// @notice Deploys the handler and defaults the Protector to accepting quotes.
    function setUp() public {
        handler = new AavePositionProtectionHandler();
        protector = makeAddr("protector");
        _mockProtectorEligibility(true);
    }

    function test_revertWhen_PollTryNextBlock_quoteIsMissing() external {
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "repayment quote required"));
        handler.getTradeableOrder(protector, address(0), 0, "", "");
    }

    function testFuzz_revertWhen_quoteHasWrongLength(bytes calldata input) external {
        vm.assume(input.length != 0 && (input.length < 8 * 32 || input.length % 32 != 0));
        vm.expectRevert(AavePositionProtectionHandler.InvalidOrderLength.selector);
        handler.getTradeableOrder(protector, address(0), 0, "", input);
    }

    function test_revertWhen_sellTokenIsZero() external {
        AavePositionProtectionHandler.Quote memory quote = _defaultQuote();
        quote.sellToken = IERC20(address(0));
        _assertInvalidQuoteTakesPrecedence(quote, AavePositionProtectionHandler.ZeroSellToken.selector);
    }

    function test_revertWhen_buyTokenIsZero() external {
        AavePositionProtectionHandler.Quote memory quote = _defaultQuote();
        quote.buyToken = IERC20(address(0));
        _assertInvalidQuoteTakesPrecedence(quote, AavePositionProtectionHandler.ZeroBuyToken.selector);
    }

    function test_revertWhen_tokensAreIdentical() external {
        AavePositionProtectionHandler.Quote memory quote = _defaultQuote();
        quote.buyToken = quote.sellToken;
        _assertInvalidQuoteTakesPrecedence(quote, AavePositionProtectionHandler.IdenticalTokens.selector);
    }

    function test_revertWhen_sellAmountIsZero() external {
        _assertInvalidQuoteTakesPrecedence(
            _quoteWithAmounts(0, DEFAULT_BUY_AMOUNT), AavePositionProtectionHandler.ZeroSellAmount.selector
        );
    }

    function test_revertWhen_buyAmountIsZero() external {
        _assertInvalidQuoteTakesPrecedence(
            _quoteWithAmounts(DEFAULT_SELL_AMOUNT, 0), AavePositionProtectionHandler.ZeroBuyAmount.selector
        );
    }

    function test_revertWhen_quoteExpiresAtCurrentTimestamp() external {
        AavePositionProtectionHandler.Quote memory quote = _defaultQuote();
        quote.validTo = uint32(block.timestamp);
        _assertInvalidQuoteTakesPrecedence(quote, AavePositionProtectionHandler.ExpiredQuote.selector);
    }

    function test_revertWhen_PollTryNextBlock_protectorRejectsQuote() external {
        AavePositionProtectionHandler.Quote memory quote = _defaultQuote();
        bytes memory input = abi.encode(quote, bytes(""));
        vm.mockCall(
            protector,
            abi.encodeCall(
                IAavePositionProtector.isProtectionNeeded,
                (quote.pairId, address(quote.sellToken), address(quote.buyToken), quote.validTo)
            ),
            abi.encode(false)
        );
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "position ineligible"));
        handler.getTradeableOrder(protector, address(0), 0, "", input);
    }

    function testFuzz_buildsOrderFromQuote(AavePositionProtectionHandler.Quote memory quote, bytes calldata suffix)
        external
    {
        vm.assume(
            address(quote.sellToken) != address(0) && address(quote.buyToken) != address(0)
                && quote.sellToken != quote.buyToken
        );
        vm.assume(quote.sellAmount != 0 && quote.buyAmount != 0);

        vm.assume(quote.validTo > block.timestamp);
        bytes memory encodedQuote = abi.encode(quote, suffix);

        GPv2Order.Data memory order = handler.getTradeableOrder(protector, makeAddr("sender"), 0, "", encodedQuote);

        assertEq(address(order.sellToken), address(quote.sellToken));
        assertEq(address(order.buyToken), address(quote.buyToken));
        assertEq(order.receiver, protector);
        assertEq(order.sellAmount, quote.sellAmount);
        assertEq(order.buyAmount, quote.buyAmount);
        assertEq(order.validTo, quote.validTo);
        assertEq(order.appData, handler.appDataHash(quote.pairId, suffix));
        assertEq(order.feeAmount, 0);
        assertEq(order.kind, GPv2Order.KIND_BUY);
        assertTrue(order.partiallyFillable);
        assertEq(order.sellTokenBalance, GPv2Order.BALANCE_ERC20);
        assertEq(order.buyTokenBalance, GPv2Order.BALANCE_ERC20);
    }

    function test_appDataBindsReservePairAndLoanMetadata() external {
        bytes memory suffix = bytes('"metadata":{}}');
        assertEq(
            handler.appDataHash(bytes32(uint256(42)), suffix),
            keccak256(
                '{"appCode":"aave-0x000000000000000000000000000000000000000000000000000000000000002a","metadata":{}}'
            )
        );
    }

    /// @notice Checks that an invalid quote takes precedence over a Protector rejection.
    function _assertInvalidQuoteTakesPrecedence(AavePositionProtectionHandler.Quote memory quote, bytes4 errorSelector)
        internal
    {
        _mockProtectorEligibility(false);
        vm.expectRevert(errorSelector);
        handler.getTradeableOrder(protector, address(0), 0, "", abi.encode(quote, bytes("")));
    }

    /// @notice Sets the Protector's response to eligibility checks.
    function _mockProtectorEligibility(bool eligible) internal {
        vm.mockCall(
            protector, abi.encodeWithSelector(IAavePositionProtector.isProtectionNeeded.selector), abi.encode(eligible)
        );
    }

    /// @notice Returns a valid quote using the default tokens, amounts, pair ID and expiry.
    function _defaultQuote() internal pure returns (AavePositionProtectionHandler.Quote memory) {
        return _quoteWithAmounts(DEFAULT_SELL_AMOUNT, DEFAULT_BUY_AMOUNT);
    }

    /// @notice Returns a quote using the given amounts and defaults for the remaining fields.
    function _quoteWithAmounts(uint256 sellAmount, uint256 buyAmount)
        internal
        pure
        returns (AavePositionProtectionHandler.Quote memory)
    {
        return AavePositionProtectionHandler.Quote({
            sellToken: IERC20(address(1)),
            buyToken: IERC20(address(2)),
            sellAmount: sellAmount,
            buyAmount: buyAmount,
            pairId: keccak256("pair"),
            validTo: 3600
        });
    }
}

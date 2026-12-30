// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Test} from "aave-v4/lib/forge-std/src/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPool, DataTypes} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IPoolAddressesProvider} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProvider.sol";
import {IPoolAddressesProviderRegistry} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProviderRegistry.sol";
import {IPriceOracleGetter} from "aave-v3-origin/contracts/interfaces/IPriceOracleGetter.sol";
import {IScaledBalanceToken} from "aave-v3-origin/contracts/interfaces/IScaledBalanceToken.sol";
import {ReserveConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";
import {PercentageMath} from "aave-v3-origin/contracts/protocol/libraries/math/PercentageMath.sol";
import {Errors} from "aave-v3-origin/contracts/protocol/libraries/helpers/Errors.sol";
import {TokenMath} from "aave-v3-origin/contracts/protocol/libraries/helpers/TokenMath.sol";
import {
    GPv2Interaction,
    GPv2Order,
    GPv2Settlement,
    GPv2Signing,
    GPv2Trade,
    IERC20 as SettlementToken
} from "cowprotocol/contracts/GPv2Settlement.sol";
import {Loan, IFlashLoanRouter} from "../../src/vendored/IFlashLoanRouter.sol";
import {IAaveFlashLender} from "../../src/vendored/IAaveFlashLender.sol";
import {CoWSettlement} from "../../src/vendored/CoWSettlement.sol";
import {AavePositionProtectionHandler} from "../../src/types/AavePositionProtectionHandler.sol";
import {AaveV3PositionProtector} from "../../src/aave/AaveV3PositionProtector.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {IWETH} from "../helpers/IWETH.sol";
import {GPv2TradeEncoder} from "../vendored/GPv2TradeEncoder.sol";

abstract contract AaveV3PositionProtectorForkFixture is Test {
    struct Fill {
        GPv2Order.Data order;
        bytes signature;
        bytes uid;
        uint256 spent; // WETH sold by the solver.
    }

    GPv2Settlement internal constant SETTLEMENT = GPv2Settlement(payable(0x9008D19f58AAbD9eD0D60971565AA8510560ab41));
    IFlashLoanRouter internal constant ROUTER = IFlashLoanRouter(0x9da8B48441583a2b93e2eF8213aAD0EC0b392C69);
    ComposableCoW internal constant REGISTRY = ComposableCoW(0xfdaFc9d1902f4e0b84f65F49f244b32b31013b74);

    uint64 internal constant TRIGGER_HF = 2 ether;
    uint64 internal constant TARGET_HF = 2.1 ether;
    uint64 internal constant UNREACHABLE_TARGET_HF = 3 ether;
    uint16 internal constant DISCOUNT_BPS = 200;
    uint256 internal constant VARIABLE = uint256(DataTypes.InterestRateMode.VARIABLE);

    IPool internal pool;
    IPoolAddressesProviderRegistry internal providers;
    IERC20 internal weth;
    IERC20 internal usdc;
    address internal solver;
    address internal borrower;
    IConditionalOrder.ConditionalOrderParams internal orderParams;
    AaveV3PositionProtector internal protector;
    bool internal partiallyFillable = true;
    IERC20 internal aWeth;
    IERC20 internal variableUsdc;
    uint256 internal principal;
    uint256 internal buyAmount;
    uint256 internal sellLimit;
    uint256 internal spent;

    modifier onFork() {
        vm.skip(address(protector) == address(0));
        _;
    }

    function _openPosition() internal {
        borrower = makeAddr("debt-first V3 borrower");
        AavePositionProtectionHandler handler = new AavePositionProtectionHandler();
        orderParams = IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), "");
        protector = new AaveV3PositionProtector(
            handler,
            REGISTRY,
            CoWSettlement(address(SETTLEMENT)),
            IAaveFlashLender(address(pool)),
            ROUTER,
            borrower,
            providers
        );
        aWeth = IERC20(pool.getReserveAToken(address(weth)));
        variableUsdc = IERC20(pool.getReserveVariableDebtToken(address(usdc)));

        // Borrow half the USDC value of 0.03 WETH. The tokens use 18 and 6 decimals.
        uint256 supply = 0.03 ether;
        IPriceOracleGetter oracle = IPriceOracleGetter(pool.ADDRESSES_PROVIDER().getPriceOracle());
        uint256 wethPrice = oracle.getAssetPrice(address(weth));
        uint256 usdcPrice = oracle.getAssetPrice(address(usdc));
        uint256 debt = supply * wethPrice / (2 * 1e12 * usdcPrice);

        // Repay half the debt and price the sale at the oracle rate, including the flash-loan fee.
        principal = debt / 2;
        buyAmount = principal + PercentageMath.percentMulCeil(principal, pool.FLASHLOAN_PREMIUM_TOTAL());
        uint256 oracleSale = buyAmount * usdcPrice * 1e12 / wethPrice;
        sellLimit = oracleSale * 101 / 100;
        spent = oracleSale * 98 / 100;

        // Open the position and leave ten wei of approval for aToken rounding.
        vm.deal(borrower, supply);
        vm.startPrank(borrower);
        IWETH(address(weth)).deposit{value: supply}();
        weth.approve(address(pool), supply);
        pool.supply(address(weth), supply, borrower, 0);
        pool.borrow(address(usdc), debt, VARIABLE, 0, borrower);
        aWeth.approve(address(protector), sellLimit + 10);
        vm.stopPrank();

        _setProtection(TARGET_HF, DISCOUNT_BPS);

        // Provide the USDC that a solver would bring to Settlement.
        deal(address(usdc), address(SETTLEMENT), usdc.balanceOf(address(SETTLEMENT)) + buyAmount);
    }

    function _setProtection(uint64 targetHF, uint16 maxOraclePriceDiscountBps) internal {
        vm.prank(borrower);
        _setPair(
            IAavePositionProtector.PositionProtectionConfig(
                address(pool), 0, TRIGGER_HF, targetHF, maxOraclePriceDiscountBps
            )
        );
    }

    function _setPair(IAavePositionProtector.PositionProtectionConfig memory config) internal {
        IAavePositionProtector.TokenPair[] memory pairs = new IAavePositionProtector.TokenPair[](1);
        pairs[0] = IAavePositionProtector.TokenPair(weth, usdc);
        protector.setProtection(config, pairs);
    }

    function _settle(Fill memory fill) internal {
        _settle(fill, fill.order.buyAmount);
    }

    function _settle(Fill memory fill, uint256 executedAmount) internal {
        SettlementToken[] memory tokens = new SettlementToken[](2);
        tokens[0] = fill.order.sellToken;
        tokens[1] = fill.order.buyToken;
        uint256[] memory prices = new uint256[](2);
        prices[0] = fill.order.buyAmount;
        prices[1] = fill.spent;
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        GPv2Order.Data memory order = fill.order;
        trades[0] = GPv2Trade.Data({
            sellTokenIndex: 0,
            buyTokenIndex: 1,
            receiver: order.receiver,
            sellAmount: order.sellAmount,
            buyAmount: order.buyAmount,
            validTo: order.validTo,
            appData: order.appData,
            feeAmount: 0,
            flags: GPv2TradeEncoder.encodeFlags(order, GPv2Signing.Scheme.Eip1271),
            executedAmount: executedAmount,
            signature: abi.encodePacked(address(protector), fill.signature)
        });

        GPv2Interaction.Data[][3] memory interactions;
        bytes memory settlement = abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions));
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(principal, address(protector), address(pool), address(usdc));

        vm.prank(solver);
        ROUTER.flashLoanAndSettle(loans, settlement);
    }

    function _previewFill(uint256 limit) internal view returns (Fill memory fill) {
        bytes memory input = abi.encode(
            AavePositionProtectionHandler.Quote(
                SettlementToken(address(weth)),
                SettlementToken(address(usdc)),
                limit,
                buyAmount,
                bytes32(0),
                uint32(block.timestamp + 5 minutes),
                partiallyFillable
            )
        );
        (fill.order, fill.signature) =
            REGISTRY.getTradeableOrderWithSignature(address(protector), orderParams, input, new bytes32[](0));
        fill.uid = new bytes(GPv2Order.UID_LENGTH);
        GPv2Order.packOrderUidParams(
            fill.uid, GPv2Order.hash(fill.order, SETTLEMENT.domainSeparator()), address(protector), fill.order.validTo
        );
        fill.spent = spent;
    }

    function test_partialBuyUsesTheSameLoanHintForBothFills() external onFork {
        Fill memory fill = _previewFill(sellLimit);
        uint256 first = fill.order.buyAmount / 100;
        _settle(fill, first);
        assertEq(SETTLEMENT.filledAmount(fill.uid), first);
        _settle(fill, fill.order.buyAmount - first);
        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
    }

    function test_success_fillRepaysUsdcAndResuppliesUnsoldWeth() external onFork {
        IAavePositionProtector.PositionQuoteData memory quote = protector.quoteInputs()[0];
        assertTrue(quote.position.collateralBalance != 0);
        assertEq(address(quote.pair.collateralToken), address(weth));
        assertEq(address(quote.pair.debtToken), address(usdc));
        assertEq(quote.collateralDecimals, 18);
        assertEq(quote.debtDecimals, 6);
        assertEq(quote.position.allowance, sellLimit + 10);
        IPriceOracleGetter oracle = IPriceOracleGetter(pool.ADDRESSES_PROVIDER().getPriceOracle());
        assertEq(quote.collateralOraclePrice, oracle.getAssetPrice(address(weth)));
        assertEq(quote.debtOraclePrice, oracle.getAssetPrice(address(usdc)));

        uint256 existingWeth = 1 ether;
        deal(address(weth), address(protector), existingWeth);
        Fill memory fill = _previewFill(sellLimit);
        vm.expectCall(address(pool), abi.encodeCall(IPool.supply, (address(weth), sellLimit - spent, borrower, 0)));
        _settle(fill);

        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
        assertApproxEqAbs(quote.position.collateralBalance - aWeth.balanceOf(borrower), spent, 3);
        assertApproxEqAbs(quote.position.debt - variableUsdc.balanceOf(borrower), principal, 2);
        (,,,,, uint256 hf) = pool.getUserAccountData(borrower);
        assertGe(hf, TARGET_HF);
        assertEq(weth.balanceOf(address(protector)), existingWeth);
        assertEq(aWeth.balanceOf(address(protector)), 0);
        assertEq(weth.allowance(address(protector), address(SETTLEMENT.vaultRelayer())), 0);
        assertEq(weth.allowance(address(protector), address(pool)), 0);
        assertEq(usdc.allowance(address(protector), address(pool)), 0);
    }
}

contract AaveV3PositionProtectorForkTest is AaveV3PositionProtectorForkFixture {
    function setUp() public {
        // Run the pinned fork when its RPC is configured.
        string memory rpc = vm.envOr("ETH_RPC_URL", vm.envOr("AAVE_V3_FORK_RPC", string("")));
        if (bytes(rpc).length == 0) return;

        vm.createSelectFork(rpc, 26_500_000);
        pool = IPool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
        weth = IERC20(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
        usdc = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
        solver = 0x95480d3f27658E73b2785D30beb0c847D78294c7;

        providers = IPoolAddressesProviderRegistry(0xbaA999AC55EAce41CcAE355c77809e68Bb345170);
        _openPosition();
    }

    function test_success_fillSecondPairAndCancel() external onFork {
        Fill memory fill = _previewFill(sellLimit);
        IAavePositionProtector.TokenPair[] memory pairs = new IAavePositionProtector.TokenPair[](2);
        IAavePositionProtector.PositionProtectionConfig memory config = protector.quoteInputs()[0].config;
        pairs[0] = pairs[1] = IAavePositionProtector.TokenPair(weth, usdc);
        vm.startPrank(borrower);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(config, pairs);
        IERC20 usdt = IERC20(0xdAC17F958D2ee523a2206206994597C13D831ec7);
        pool.borrow(address(usdt), 1e6, VARIABLE, 0, borrower);
        pairs[0] = IAavePositionProtector.TokenPair(weth, usdt);
        protector.setProtection(config, pairs);
        vm.stopPrank();
        IAavePositionProtector.PositionQuoteData[] memory quotes = protector.quoteInputs();
        IERC20 variableUsdt = IERC20(pool.getReserveVariableDebtToken(address(usdt)));
        assertGt(quotes[0].position.debt, 0);
        assertEq(quotes[0].position.debt, variableUsdt.balanceOf(borrower));
        assertEq(address(quotes[1].pair.debtToken), address(usdc));
        _settle(fill);
        assertApproxEqAbs(quotes[1].position.debt - variableUsdc.balanceOf(borrower), principal, 2);
        assertEq(variableUsdt.balanceOf(borrower), quotes[0].position.debt);
        vm.prank(borrower);
        protector.cancel();
        (, pairs) = protector.getConfig();
        assertEq(pairs.length, 0);
        assertEq(protector.quoteInputs().length, 0);
    }

    function test_success_protectsPositionThatStartsBelowLiquidationThreshold() external onFork {
        IAavePositionProtector.PositionProtectionConfig memory config = protector.quoteInputs()[0].config;
        config.triggerHF = 1.1 ether;
        config.targetHF = 1.4 ether;
        vm.prank(borrower);
        _setPair(config);

        // Lower the WETH price until the real Pool reports a liquidatable position.
        address oracle = pool.ADDRESSES_PROVIDER().getPriceOracle();
        uint256 price = IPriceOracleGetter(oracle).getAssetPrice(address(weth));
        vm.mockCall(
            oracle, abi.encodeCall(IPriceOracleGetter.getAssetPrice, (address(weth))), abi.encode(price * 59 / 100)
        );
        IAavePositionProtector.PositionQuoteData memory quote = protector.quoteInputs()[0];
        assertLt(quote.position.healthFactor, 1 ether);
        assertTrue(quote.needsProtection);
        assertGt(quote.position.collateralBalance, sellLimit);

        vm.prank(borrower);
        vm.expectRevert(Errors.HealthFactorLowerThanLiquidationThreshold.selector);
        pool.withdraw(address(weth), sellLimit, borrower);

        // Repayment comes first through the router, so the same withdrawal can now succeed.
        Fill memory fill = _previewFill(sellLimit);
        _settle(fill);

        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
        assertApproxEqAbs(quote.position.debt - variableUsdc.balanceOf(borrower), principal, 2);
        (,,,,, uint256 hf) = pool.getUserAccountData(borrower);
        assertGe(hf, config.targetHF);
    }

    function test_revertWhen_BorrowerOnly_otherCallerCannotReplaceConfig() external onFork {
        IAavePositionProtector.PositionProtectionConfig memory config = protector.quoteInputs()[0].config;
        config.expiry = uint32(block.timestamp + 1 days);

        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        _setPair(config);

        assertEq(protector.quoteInputs()[0].config.expiry, 0);
    }

    function test_success_unusedDebtApprovalIsRevoked() external onFork {
        // Leave slightly less actual debt than the pre-loan balance read.
        uint256 repayment = variableUsdc.balanceOf(borrower) - principal + 2;
        vm.startPrank(borrower);
        usdc.approve(address(pool), repayment);
        pool.repay(address(usdc), repayment, VARIABLE, borrower);
        _setPair(IAavePositionProtector.PositionProtectionConfig(address(pool), 0, 4 ether, 4.1 ether, DISCOUNT_BPS));
        vm.stopPrank();
        uint256 remaining = variableUsdc.balanceOf(borrower);
        assertLt(remaining, principal);
        Fill memory fill = _previewFill(sellLimit);
        uint256 balance = usdc.balanceOf(borrower);

        // The Protector reads token balances before and after the loan. The Pool repays from the real scaled debt.
        bytes[] memory reads = new bytes[](2);
        reads[0] = abi.encode(principal);
        reads[1] = abi.encode(uint256(0));
        vm.mockCalls(address(variableUsdc), abi.encodeCall(IERC20.balanceOf, (borrower)), reads);
        vm.expectCall(address(usdc), abi.encodeCall(IERC20.approve, (address(pool), 0)));
        _settle(fill);
        vm.clearMockedCalls();

        assertEq(variableUsdc.balanceOf(borrower), 0);
        assertEq(usdc.balanceOf(borrower) - balance, principal - remaining);
        assertEq(usdc.allowance(address(protector), address(pool)), 0);
    }

    function test_revertWhen_IneligibleHealthFactor_borrowerRepaysAfterQuote() external onFork {
        Fill memory fill = _previewFill(sellLimit);
        // Repay less than half the debt so the quoted principal still fits the balance.
        uint256 repayment = principal * 3 / 4;
        vm.startPrank(borrower);
        usdc.approve(address(pool), repayment);
        pool.repay(address(usdc), repayment, VARIABLE, borrower);
        vm.stopPrank();

        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs()[0];
        assertGt(inputs.position.healthFactor, TRIGGER_HF);
        assertFalse(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 0);
        vm.expectRevert(
            abi.encodeWithSelector(IAavePositionProtector.IneligibleHealthFactor.selector, inputs.position.healthFactor)
        );
        _settle(fill);
    }

    function test_revertWhen_InvalidOrderExpiry_orderOutlivesConfigOrExpiresNow() external onFork {
        Fill memory fill = _previewFill(sellLimit);
        IAavePositionProtector.PositionProtectionConfig memory config = protector.quoteInputs()[0].config;
        config.expiry = fill.order.validTo - 1;
        vm.prank(borrower);
        _setPair(config);

        assertFalse(
            protector.isProtectionNeeded(
                address(fill.order.sellToken), address(fill.order.buyToken), fill.order.validTo
            )
        );
        vm.expectRevert(IAavePositionProtector.InvalidOrderExpiry.selector);
        _settle(fill);

        _setProtection(TARGET_HF, DISCOUNT_BPS);
        vm.warp(fill.order.validTo);
        vm.expectRevert(IAavePositionProtector.InvalidOrderExpiry.selector);
        _settle(fill);
    }

    function test_revertWhen_savedOrderExceedsCurrentAllowanceOrPriceFloor() external onFork {
        Fill memory fill = _previewFill(sellLimit);
        vm.prank(borrower);
        aWeth.approve(address(protector), sellLimit - 1);
        vm.expectRevert(IAavePositionProtector.InsufficientCollateralAllowance.selector);
        _settle(fill);

        vm.prank(borrower);
        aWeth.approve(address(protector), sellLimit + 10);
        _setProtection(TARGET_HF, 0);
        fill.spent = sellLimit;
        vm.expectPartialRevert(IAavePositionProtector.PriceBelowOracleFloor.selector);
        _settle(fill);
    }

    function testFuzz_revertWhen_InsufficientCollateralAllowance_shareRoundingExceedsCap(uint256 amount)
        external
        onFork
    {
        uint256 limit = bound(amount, spent, sellLimit);
        uint256 index = pool.getReserveNormalizedIncome(address(weth));
        uint256 shares = IScaledBalanceToken(address(aWeth)).scaledBalanceOf(borrower);
        uint256 supplied = aWeth.balanceOf(borrower);
        uint256 remainingShares = shares - TokenMath.getATokenTransferScaledAmount(limit, index);
        uint256 debit = supplied - TokenMath.getATokenBalance(remainingShares, index);
        vm.assume(debit > limit);

        Fill memory fill = _previewFill(limit);
        fill.spent = limit;
        vm.prank(borrower);
        aWeth.approve(address(protector), limit);
        IAavePositionProtector.PositionQuoteData memory quote = protector.quoteInputs()[0];
        assertEq(quote.position.allowance, limit);
        assertLe(debit - limit, quote.position.collateralDebitBuffer);

        vm.expectRevert(IAavePositionProtector.InsufficientCollateralAllowance.selector);
        _settle(fill);

        vm.prank(borrower);
        aWeth.approve(address(protector), debit);
        // A higher allowance cannot raise the signed order's collateral limit.
        vm.expectRevert(IAavePositionProtector.InsufficientCollateralAllowance.selector);
        _settle(fill);
        assertEq(aWeth.balanceOf(borrower), supplied);
    }

    function test_success_unsoldCollateralGoesToWalletWhenReserveCannotTakeIt() external onFork {
        uint256 balance = weth.balanceOf(borrower);
        uint256 snapshot = vm.snapshotState();
        Fill memory fill = _previewFill(sellLimit);

        _disableCollateralDeposits();
        _settle(fill);
        assertEq(weth.balanceOf(borrower) - balance, sellLimit - spent);
        assertEq(weth.allowance(address(protector), address(pool)), 0);

        assertTrue(vm.revertToState(snapshot));
        assertEq(TokenMath.getATokenMintScaledAmount(1, pool.getReserveNormalizedIncome(address(weth))), 0);
        fill.spent = sellLimit - 1;
        _settle(fill);
        assertEq(weth.balanceOf(borrower) - balance, 1);
    }

    function test_revertWhen_poolReportsWrongAmountOrRefundFails() external onFork {
        Fill memory fill = _previewFill(sellLimit);
        vm.mockCall(
            address(pool),
            abi.encodeCall(IPool.withdraw, (address(weth), sellLimit, address(protector))),
            abi.encode(sellLimit - 1)
        );
        vm.expectRevert(IAavePositionProtector.UnexpectedTokenMovement.selector);
        _settle(fill);
        vm.clearMockedCalls();

        bytes memory supply = abi.encodeCall(IPool.supply, (address(weth), sellLimit - spent, borrower, 0));
        // A successful response without moving the WETH leaves the Protector holding the refund.
        vm.mockCall(address(pool), supply, "");
        vm.expectRevert(IAavePositionProtector.UnexpectedTokenMovement.selector);
        _settle(fill);
        vm.clearMockedCalls();

        vm.mockCallRevert(address(pool), supply, abi.encodeWithSelector(Errors.ReservePaused.selector));
        vm.expectRevert(Errors.ReservePaused.selector);
        _settle(fill);
        vm.clearMockedCalls();

        _disableCollateralDeposits();
        vm.mockCall(address(weth), abi.encodeCall(IERC20.balanceOf, (borrower)), abi.encode(0));
        vm.expectRevert(IAavePositionProtector.UnexpectedTokenMovement.selector);
        _settle(fill);
    }

    function test_revertWhen_TargetHealthFactorMissed_walletRefundLeavesTooLittleCollateral() external onFork {
        _setProtection(UNREACHABLE_TARGET_HF, DISCOUNT_BPS);
        _disableCollateralDeposits();
        uint256 balance = weth.balanceOf(borrower);
        uint256 debt = variableUsdc.balanceOf(borrower);
        uint256 supplied = aWeth.balanceOf(borrower);

        partiallyFillable = false;
        Fill memory fill = _previewFill(sellLimit);
        vm.expectPartialRevert(IAavePositionProtector.TargetHealthFactorMissed.selector);
        _settle(fill);
        assertEq(weth.balanceOf(borrower), balance);
        assertEq(variableUsdc.balanceOf(borrower), debt);
        assertEq(aWeth.balanceOf(borrower), supplied);
    }

    function test_success_quoteRequiresCollateralDebtAndAllowance() external onFork {
        bytes memory collateralBalance = abi.encodeCall(IERC20.balanceOf, (borrower));
        vm.mockCall(address(aWeth), collateralBalance, abi.encode(0));
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
        vm.clearMockedCalls();

        vm.mockCall(address(variableUsdc), abi.encodeCall(IERC20.balanceOf, (borrower)), abi.encode(0));
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
        vm.clearMockedCalls();

        vm.prank(borrower);
        aWeth.approve(address(protector), 0);
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
    }

    function test_revertWhen_UnsupportedPosition_poolLosesProviderRegistration() external onFork {
        // Pay down enough debt to bring the borrower's real health factor above the trigger first.
        vm.startPrank(borrower);
        usdc.approve(address(pool), principal);
        pool.repay(address(usdc), principal, VARIABLE, borrower);
        vm.stopPrank();
        assertGt(protector.quoteInputs()[0].position.healthFactor, TRIGGER_HF);

        IPoolAddressesProvider provider = pool.ADDRESSES_PROVIDER();
        vm.mockCall(
            address(providers),
            abi.encodeCall(IPoolAddressesProviderRegistry.getAddressesProviderIdByAddress, (address(provider))),
            abi.encode(0)
        );
        IAavePositionProtector.PositionQuoteData memory quote = protector.quoteInputs()[0];
        assertEq(quote.position.collateralBalance, 0);
        assertFalse(quote.needsProtection);
        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        _setProtection(TARGET_HF, DISCOUNT_BPS);
        vm.clearMockedCalls();

        vm.mockCall(address(provider), abi.encodeCall(IPoolAddressesProvider.getPool, ()), abi.encode(address(1)));
        quote = protector.quoteInputs()[0];
        assertEq(quote.position.collateralBalance, 0);
        assertFalse(quote.needsProtection);
        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        _setProtection(TARGET_HF, DISCOUNT_BPS);
    }

    function test_revertWhen_UnsupportedPosition_eitherReserveIsUnlisted() external onFork {
        (IAavePositionProtector.PositionProtectionConfig memory config, IAavePositionProtector.TokenPair[] memory pairs)
        = protector.getConfig();
        IERC20 unlisted = IERC20(makeAddr("unlisted token"));
        pairs[0].collateralToken = unlisted;
        vm.startPrank(borrower);
        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        protector.setProtection(config, pairs);

        pairs[0] = IAavePositionProtector.TokenPair(weth, unlisted);
        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        protector.setProtection(config, pairs);
        vm.stopPrank();
    }

    function test_success_quoteRequiresSelectedPairAndStandardRiskMode() external onFork {
        DataTypes.UserConfigurationMap memory user = pool.getUserConfiguration(borrower);
        uint256 usdtId = pool.getReserveData(0xdAC17F958D2ee523a2206206994597C13D831ec7).id;
        uint256 extraDebt = uint256(1) << (2 * usdtId);
        uint256 extraCollateral = extraDebt << 1;
        uint256 selectedCollateral = uint256(2) << (2 * pool.getReserveData(address(weth)).id);
        uint256 selectedDebt = uint256(1) << (2 * pool.getReserveData(address(usdc)).id);
        // Add an extra reserve, or replace the selected reserve with a different one.
        uint256[4] memory configurations = [
            user.data | extraCollateral,
            user.data | extraDebt,
            (user.data & ~selectedCollateral) | extraCollateral,
            (user.data & ~selectedDebt) | extraDebt
        ];
        for (uint256 i; i < configurations.length; ++i) {
            vm.mockCall(
                address(pool), abi.encodeCall(IPool.getUserConfiguration, (borrower)), abi.encode(configurations[i])
            );
            assertEq(protector.quoteInputs()[0].position.collateralBalance > 0, i < 2);
        }
        vm.clearMockedCalls();

        vm.mockCall(address(pool), abi.encodeCall(IPool.getUserEMode, (borrower)), abi.encode(1));
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
    }

    function test_success_quoteRequiresUsableReserves() external onFork {
        address[2] memory assets = [address(weth), address(usdc)];
        for (uint256 i; i < assets.length; ++i) {
            DataTypes.ReserveDataLegacy memory reserve = pool.getReserveData(assets[i]);
            bytes memory read = abi.encodeCall(IPool.getReserveData, (assets[i]));
            DataTypes.ReserveConfigurationMap memory original =
                DataTypes.ReserveConfigurationMap(reserve.configuration.data);
            ReserveConfiguration.setActive(reserve.configuration, false);
            vm.mockCall(address(pool), read, abi.encode(reserve));
            assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);

            reserve.configuration = DataTypes.ReserveConfigurationMap(original.data);
            ReserveConfiguration.setPaused(reserve.configuration, true);
            vm.mockCall(address(pool), read, abi.encode(reserve));
            assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);

            reserve.configuration = original;
            ReserveConfiguration.setFrozen(reserve.configuration, true);
            vm.mockCall(address(pool), read, abi.encode(reserve));
            assertEq(protector.quoteInputs()[0].position.collateralBalance != 0, assets[i] == address(usdc));
            vm.clearMockedCalls();
        }
    }

    function test_revertWhen_FlashloanDisabled_lenderRejectsEligibleFill() external onFork {
        DataTypes.ReserveConfigurationMap memory reserve = pool.getConfiguration(address(usdc));
        ReserveConfiguration.setFlashLoanEnabled(reserve, false);
        vm.prank(pool.ADDRESSES_PROVIDER().getPoolConfigurator());
        pool.setConfiguration(address(usdc), reserve);

        Fill memory fill = _previewFill(sellLimit);
        assertTrue(
            protector.isProtectionNeeded(
                address(fill.order.sellToken), address(fill.order.buyToken), fill.order.validTo
            )
        );

        vm.expectRevert(Errors.FlashloanDisabled.selector);
        _settle(fill);
    }

    function test_revertWhen_InvalidOraclePrice_eitherTokenHasNoPrice() external onFork {
        Fill memory fill = _previewFill(sellLimit);
        // Keep Aave's whole-account health independent of the selected pair's price reads.
        (uint256 collateral, uint256 debt, uint256 available, uint256 threshold, uint256 ltv, uint256 hf) =
            pool.getUserAccountData(borrower);
        address oracle = pool.ADDRESSES_PROVIDER().getPriceOracle();
        address[2] memory assets = [address(weth), address(usdc)];
        for (uint256 i; i < assets.length; ++i) {
            vm.mockCall(
                address(pool),
                abi.encodeCall(IPool.getUserAccountData, (borrower)),
                abi.encode(collateral, debt, available, threshold, ltv, hf)
            );
            vm.mockCall(oracle, abi.encodeCall(IPriceOracleGetter.getAssetPrice, (assets[i])), abi.encode(0));
            assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
            vm.expectRevert(IAavePositionProtector.InvalidOraclePrice.selector);
            _settle(fill);
            vm.clearMockedCalls();
        }
    }

    function _disableCollateralDeposits() internal {
        // Zero means unlimited on V3. Set the cap below the existing WETH supply.
        DataTypes.ReserveConfigurationMap memory config = pool.getConfiguration(address(weth));
        ReserveConfiguration.setSupplyCap(config, 1);
        vm.prank(pool.ADDRESSES_PROVIDER().getPoolConfigurator());
        pool.setConfiguration(address(weth), config);
    }
}

contract AaveV3PositionProtectorBaseForkTest is AaveV3PositionProtectorForkFixture {
    function setUp() public {
        // Run the pinned fork when its RPC is configured.
        string memory rpc = vm.envOr("AAVE_V3_BASE_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) return;

        vm.createSelectFork(rpc, 65_569_638);
        pool = IPool(0xA238Dd80C259a72e81d7e4664a9801593F98d1c5);
        weth = IERC20(0x4200000000000000000000000000000000000006);
        usdc = IERC20(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        solver = 0xb222da0155640eB2f604164d4a3684139dcC1f95;

        providers = IPoolAddressesProviderRegistry(0x2f6571d3Eb9a4e350C68C36bCD2afe39530078E2);
        _openPosition();
    }
}

// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20 as OZToken} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {GPv2AllowListAuthentication} from "cowprotocol/contracts/GPv2AllowListAuthentication.sol";
import {
    GPv2Settlement,
    GPv2Order,
    GPv2Trade,
    GPv2Signing,
    GPv2Interaction,
    IERC20
} from "cowprotocol/contracts/GPv2Settlement.sol";

import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";
import {ConditionalOrdersUtilsLib} from "../../src/types/ConditionalOrdersUtilsLib.sol";
import {CoWSettlement} from "../../src/vendored/CoWSettlement.sol";
import {IAaveFlashLender} from "../../src/vendored/IAaveFlashLender.sol";
import {IFlashLoanRouter, Loan} from "../../src/vendored/IFlashLoanRouter.sol";
import {CoWProtocol} from "../helpers/CoWProtocol.t.sol";
import {MockBaseAavePositionProtector} from "../helpers/MockBaseAavePositionProtector.sol";
import {GPv2TradeEncoder} from "../vendored/GPv2TradeEncoder.sol";

contract BaseAavePositionProtectorTest is CoWProtocol {
    uint128 public constant FLASHLOAN_PREMIUM_TOTAL = 500;

    uint256 internal constant INITIAL_COLLATERAL = 100;
    uint256 internal constant INITIAL_DEBT = 100;
    uint64 internal constant TRIGGER_HF = 1.1 ether;
    uint64 internal constant TARGET_HF = 1.5 ether;
    uint256 internal constant HEALTH_FACTOR_AFTER_REPAYMENT = 2 ether;
    uint256 internal constant LIQUIDATION_THRESHOLD = 1 ether;
    uint256 internal constant BELOW_LIQUIDATION_THRESHOLD = 0.99 ether;
    uint256 internal constant HF_ABOVE_TRIGGER = 1.2 ether;
    uint256 internal constant ORACLE_PRICE = 1;
    uint8 internal constant TOKEN_DECIMALS = 18;

    uint256 internal constant PRINCIPAL = 40;
    uint256 internal constant FLASH_LOAN_REPAYMENT =
        PRINCIPAL + PRINCIPAL * FLASHLOAN_PREMIUM_TOTAL / ConditionalOrdersUtilsLib.MAX_BPS;
    uint256 internal constant SELL_LIMIT = 50;
    uint256 internal constant BUY_AMOUNT = 50;
    uint256 internal constant SETTLEMENT_LIQUIDITY = 2 * BUY_AMOUNT;
    uint256 internal constant COLLATERAL_CLEARING_PRICE = 2;
    uint256 internal constant DEBT_CLEARING_PRICE = 1;
    uint256 internal constant COLLATERAL_SOLD = BUY_AMOUNT * DEBT_CLEARING_PRICE / COLLATERAL_CLEARING_PRICE;
    uint256 internal constant DEBT_TOKEN_INDEX = 1;
    uint32 internal constant ORDER_VALID_TO = type(uint32).max;
    bytes32 internal constant DEFAULT_APP_DATA = bytes32(0);
    bytes32 internal constant OTHER_APP_DATA = keccak256("another quote");

    AavePositionProtection internal immutable HANDLER = new AavePositionProtection();
    address internal immutable BORROWER = makeAddr("borrower");

    ComposableCoW internal registry;
    IFlashLoanRouter internal router;
    MockBaseAavePositionProtector internal protector;
    bool internal repeatLenderCallback;

    function setUp() public override {
        super.setUp();

        registry = new ComposableCoW(address(settlement));

        // Use the upstream router with the local Settlement.
        router = IFlashLoanRouter(deployCode("./test/vendored/FlashLoanRouter.json", abi.encode(settlement)));
        GPv2AllowListAuthentication allowList = GPv2AllowListAuthentication(address(settlement.authenticator()));
        vm.prank(admin.addr);
        allowList.addSolver(address(router));

        protector = new MockBaseAavePositionProtector(
            HANDLER, registry, CoWSettlement(address(settlement)), IAaveFlashLender(address(this)), router, BORROWER
        );

        protector.setDebt(INITIAL_DEBT);
        protector.setHealthFactors(TRIGGER_HF, HEALTH_FACTOR_AFTER_REPAYMENT);
        protector.setOraclePrices(ORACLE_PRICE, ORACLE_PRICE, TOKEN_DECIMALS, TOKEN_DECIMALS);
        deal(address(token0), BORROWER, INITIAL_COLLATERAL);
        deal(address(token1), address(this), PRINCIPAL);

        // Fund batches with two trades so the rejection tests isolate order validation.
        deal(address(token1), address(settlement), SETTLEMENT_LIQUIDITY);

        vm.startPrank(BORROWER);
        token0.approve(address(protector), INITIAL_COLLATERAL);
        protector.registerProtection(
            IAavePositionProtector.PositionProtectionConfig({
                market: address(this),
                collateralToken: OZToken(address(token0)),
                debtToken: OZToken(address(token1)),
                triggerHF: TRIGGER_HF,
                targetHF: TARGET_HF,
                expiry: 0,
                maxOraclePriceDiscountBps: 0
            })
        );
        vm.stopPrank();
    }

    function test_success_quoteIncludesCollateralAndLoanTerms() external {
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();

        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, INITIAL_COLLATERAL);
        assertEq(inputs.flashLender, address(this));
        assertEq(inputs.flashLoanFeeBps, FLASHLOAN_PREMIUM_TOTAL);
    }

    function test_success_quoteStillReportsNeedWithoutCollateralApproval() external {
        vm.prank(BORROWER);
        token0.approve(address(protector), 0);

        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();

        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 0);
        assertEq(inputs.flashLender, address(0));
    }

    function test_success_quoteReportsNoNeedAboveTrigger() external {
        protector.setHealthFactors(HF_ABOVE_TRIGGER, HEALTH_FACTOR_AFTER_REPAYMENT);

        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();

        assertEq(inputs.config.market, address(this));
        assertFalse(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 0);
    }

    function test_revertWhen_InvalidRule_marketIsZero() external {
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        settings.market = address(0);

        vm.prank(BORROWER);
        vm.expectRevert(IAavePositionProtector.InvalidRule.selector);
        protector.registerProtection(settings);

        assertEq(protector.quoteInputs().config.market, address(this));
    }

    function test_revertWhen_BorrowerOnly_otherAccountRegistersProtection() external {
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;

        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        protector.registerProtection(settings);
    }

    function test_success_cancelRemovesExpiredRegistration() external {
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        settings.expiry = uint32(block.timestamp + 1 seconds);
        bytes32 key = registry.hash(IConditionalOrder.ConditionalOrderParams(HANDLER, 0, ""));
        vm.prank(BORROWER);
        protector.registerProtection(settings);
        vm.warp(settings.expiry);

        // The config has expired, but the registry still holds the order.
        assertEq(protector.quoteInputs().config.market, address(0));
        assertTrue(registry.singleOrders(address(protector), key));

        vm.startPrank(BORROWER);
        protector.cancel();
        protector.cancel();
        vm.stopPrank();

        assertFalse(registry.singleOrders(address(protector), key));
    }

    function test_revertWhen_InvalidLoan_lenderSkipsCallback() external {
        GPv2Trade.Data[] memory trades = _singleTrade();

        vm.mockCall(address(this), abi.encodeWithSelector(IAaveFlashLender.flashLoanSimple.selector), "");
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        _fill(trades);

        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL);
    }

    function test_revertWhen_InvalidLoan_lenderCallsBackTwice() external {
        GPv2Trade.Data[] memory trades = _singleTrade();
        repeatLenderCallback = true;

        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        _fill(trades);

        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL);
    }

    function test_success_fillReturnsSurplusAndPreservesExistingBalances() external {
        uint256 prefundedCollateral = 7;
        uint256 prefundedDebtTokens = 9;
        deal(address(token0), address(protector), prefundedCollateral);
        deal(address(token1), address(protector), prefundedDebtTokens);
        GPv2Trade.Data[] memory trades = _singleTrade();

        vm.expectEmit(address(protector));
        emit IAavePositionProtector.ProtectionUsed(COLLATERAL_SOLD, HEALTH_FACTOR_AFTER_REPAYMENT);
        _fill(trades);

        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL - COLLATERAL_SOLD);
        assertEq(token1.balanceOf(BORROWER), BUY_AMOUNT - FLASH_LOAN_REPAYMENT);
        assertEq(token0.balanceOf(address(protector)), prefundedCollateral);
        assertEq(token1.balanceOf(address(protector)), prefundedDebtTokens);
        assertEq(token1.balanceOf(address(this)), PRINCIPAL + FLASH_LOAN_REPAYMENT);
        assertEq(token0.allowance(address(protector), relayer), 0);
        assertEq(token1.allowance(address(protector), address(this)), 0);
    }

    function test_success_fillRescuesAtLiquidationThreshold() external {
        _assertRescueAt(LIQUIDATION_THRESHOLD);
    }

    function test_success_fillRescuesBelowLiquidationThreshold() external {
        _assertRescueAt(BELOW_LIQUIDATION_THRESHOLD);
    }

    function test_revertWhen_TargetHealthFactorMissed_fillRollsBack() external {
        protector.setHealthFactors(TRIGGER_HF, HF_ABOVE_TRIGGER);
        GPv2Trade.Data[] memory trades = _singleTrade();

        vm.expectRevert(
            abi.encodeWithSelector(IAavePositionProtector.TargetHealthFactorMissed.selector, HF_ABOVE_TRIGGER)
        );
        _fill(trades);

        assertEq(protector.quoteInputs().position.debt, INITIAL_DEBT);
        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL);
        assertEq(token0.allowance(BORROWER, address(protector)), INITIAL_COLLATERAL);
        assertEq(token1.balanceOf(BORROWER), 0);
        assertEq(token1.balanceOf(address(this)), PRINCIPAL);
        assertEq(token1.balanceOf(address(settlement)), SETTLEMENT_LIQUIDITY);
    }

    function test_revertWhen_InvalidRule_borrowerRegistersDuringSettlement() external {
        GPv2Trade.Data[] memory trades = _singleTrade();
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        GPv2Interaction.Data[][3] memory interactions;
        interactions[0] = new GPv2Interaction.Data[](1);
        interactions[0][0] =
            GPv2Interaction.Data(address(this), 0, abi.encodeCall(this.checkRegistrationLocked, (settings)));

        _fill(trades, interactions);
    }

    function test_success_idlePreviewAcceptsRegisteredOrder() external {
        (GPv2Order.Data memory order, bytes memory signature) = _quote(DEFAULT_APP_DATA);
        bytes32 digest = GPv2Order.hash(order, settlement.domainSeparator());

        assertEq(bytes32(protector.isValidSignature(digest, signature)), bytes32(protector.isValidSignature.selector));
    }

    function test_revertWhen_InvalidLoan_settlementVerifiesWhileIdle() external {
        (GPv2Order.Data memory order, bytes memory signature) = _quote(DEFAULT_APP_DATA);
        bytes32 digest = GPv2Order.hash(order, settlement.domainSeparator());

        vm.prank(address(settlement));
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        protector.isValidSignature(digest, signature);
    }

    function test_revertWhen_InvalidLoan_otherCallerVerifiesDuringSettlement() external {
        GPv2Trade.Data[] memory trades = _singleTrade();
        GPv2Interaction.Data[][3] memory interactions;
        interactions[0] = new GPv2Interaction.Data[](1);
        interactions[0][0] =
            GPv2Interaction.Data(address(this), 0, abi.encodeCall(this.checkPreviewLocked, (trades[0].signature)));

        _fill(trades, interactions);
    }

    function test_revertWhen_tradeDiffersFromSignedOrder() external {
        GPv2Trade.Data[] memory trades = _singleTrade();
        trades[0].appData = OTHER_APP_DATA;

        vm.expectRevert(bytes("Settlement reverted"));
        _fill(trades);

        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL);
    }

    function test_revertWhen_sameOrderFillsTwiceInOneBatch() external {
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](2);
        trades[0] = _trade(DEFAULT_APP_DATA);
        trades[1] = trades[0];

        vm.expectRevert(bytes("Settlement reverted"));
        _fill(trades);

        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL);
    }

    function test_revertWhen_secondOrderUsesSameLoan() external {
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](2);
        trades[0] = _trade(DEFAULT_APP_DATA);
        trades[1] = _trade(OTHER_APP_DATA);

        vm.expectRevert(bytes("Settlement reverted"));
        _fill(trades);

        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL);
    }

    // Settlement calls this interaction while the loan is open.
    function checkRegistrationLocked(IAavePositionProtector.PositionProtectionConfig calldata settings) external {
        vm.prank(BORROWER);
        vm.expectRevert(IAavePositionProtector.InvalidRule.selector);
        protector.registerProtection(settings);
    }

    function checkPreviewLocked(bytes calldata prefixed) external {
        // Settlement strips the owner's address before passing the signature to the Protector.
        bytes calldata signature = prefixed[20:];
        GPv2Order.Data memory order = abi.decode(signature, (GPv2Order.Data));
        bytes32 digest = GPv2Order.hash(order, settlement.domainSeparator());

        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        protector.isValidSignature(digest, signature);
    }

    // Aave transfers the principal before the callback and collects repayment afterwards.
    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata data, uint16) external {
        uint256 premium = amount * FLASHLOAN_PREMIUM_TOTAL / ConditionalOrdersUtilsLib.MAX_BPS;
        require(IERC20(asset).transfer(receiver, amount));
        require(IAavePositionProtector(receiver).executeOperation(asset, amount, premium, msg.sender, data));

        if (repeatLenderCallback) {
            require(IAavePositionProtector(receiver).executeOperation(asset, amount, premium, msg.sender, data));
        }

        require(IERC20(asset).transferFrom(receiver, address(this), amount + premium));
    }

    function _quote(bytes32 appData) internal view returns (GPv2Order.Data memory order, bytes memory signature) {
        AavePositionProtection.Quote memory quote =
            AavePositionProtection.Quote(token0, token1, SELL_LIMIT, BUY_AMOUNT, appData, ORDER_VALID_TO);
        return registry.getTradeableOrderWithSignature(
            address(protector),
            IConditionalOrder.ConditionalOrderParams(HANDLER, 0, ""),
            abi.encode(quote),
            new bytes32[](0)
        );
    }

    function _trade(bytes32 appData) internal view returns (GPv2Trade.Data memory trade) {
        (GPv2Order.Data memory order, bytes memory signature) = _quote(appData);

        trade.buyTokenIndex = DEBT_TOKEN_INDEX;
        trade.receiver = order.receiver;
        trade.sellAmount = order.sellAmount;
        trade.buyAmount = order.buyAmount;
        trade.validTo = order.validTo;
        trade.appData = order.appData;
        trade.flags = GPv2TradeEncoder.encodeFlags(order, GPv2Signing.Scheme.Eip1271);
        trade.signature = abi.encodePacked(address(protector), signature);
    }

    function _singleTrade() internal view returns (GPv2Trade.Data[] memory trades) {
        trades = new GPv2Trade.Data[](1);
        trades[0] = _trade(DEFAULT_APP_DATA);
    }

    function _assertRescueAt(uint256 healthFactor) internal {
        protector.setHealthFactors(healthFactor, HEALTH_FACTOR_AFTER_REPAYMENT);
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        GPv2Trade.Data[] memory trades = _singleTrade();

        assertEq(inputs.position.healthFactor, healthFactor);
        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, INITIAL_COLLATERAL);

        _fill(trades);

        inputs = protector.quoteInputs();
        assertEq(inputs.position.debt, INITIAL_DEBT - PRINCIPAL);
        assertGe(inputs.position.healthFactor, TARGET_HF);
        assertFalse(inputs.needsProtection);
    }

    function _fill(GPv2Trade.Data[] memory trades) internal {
        GPv2Interaction.Data[][3] memory interactions;
        _fill(trades, interactions);
    }

    function _fill(GPv2Trade.Data[] memory trades, GPv2Interaction.Data[][3] memory interactions) internal {
        IERC20[] memory tokens = new IERC20[](2);
        (tokens[0], tokens[DEBT_TOKEN_INDEX]) = (token0, token1);
        uint256[] memory prices = new uint256[](2);
        (prices[0], prices[DEBT_TOKEN_INDEX]) = (COLLATERAL_CLEARING_PRICE, DEBT_CLEARING_PRICE);
        bytes memory batch = abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions));
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(PRINCIPAL, address(protector), address(this), address(token1));

        vm.prank(solver.addr);
        router.flashLoanAndSettle(loans, batch);
    }
}

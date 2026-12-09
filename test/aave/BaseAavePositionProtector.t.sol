// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IERC20 as OZToken} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CoWSettlement} from "../../src/vendored/CoWSettlement.sol";
import {IAaveFlashLender} from "../../src/vendored/IAaveFlashLender.sol";
import {GPv2AllowListAuthentication} from "cowprotocol/contracts/GPv2AllowListAuthentication.sol";
import {
    GPv2Settlement,
    GPv2Order,
    GPv2Trade,
    GPv2Signing,
    GPv2Interaction,
    IERC20
} from "cowprotocol/contracts/GPv2Settlement.sol";

import {IFlashLoanRouter, Loan} from "../../src/vendored/IFlashLoanRouter.sol";
import {BaseAavePositionProtector} from "../../src/aave/BaseAavePositionProtector.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";
import {CoWProtocol} from "../helpers/CoWProtocol.t.sol";
import {GPv2TradeEncoder} from "../vendored/GPv2TradeEncoder.sol";

// Only the market is simulated. The registry, router, Settlement and relayer execute their normal code.
contract TestMarketProtector is BaseAavePositionProtector {
    uint256 internal debt = 100;
    uint256 internal startingHF = 1.1 ether;

    constructor(
        IConditionalOrder handler,
        ComposableCoW registry,
        GPv2Settlement settlement,
        IFlashLoanRouter router,
        address owner
    )
        BaseAavePositionProtector(
            handler,
            registry,
            CoWSettlement(address(settlement)),
            IAaveFlashLender(msg.sender),
            router,
            owner
        )
    {}

    function setStartingHealthFactor(uint256 hf) external {
        startingHF = hf;
    }

    function registerProtection(PositionProtectionConfig calldata settings) external onlyBorrower whenIdle {
        _registerProtection(settings);
    }

    function _position(PositionProtectionConfig memory settings) internal view override returns (Position memory p) {
        p.debt = debt;
        p.healthFactor = _healthFactor(settings.market);
        p.allowance = settings.collateralToken.allowance(BORROWER, address(this));
        if (p.allowance != 0 && p.debt != 0 && _isInTriggerRange(p.healthFactor, settings.triggerHF)) {
            p.collateralBalance = settings.collateralToken.balanceOf(BORROWER);
        }
    }

    function _debtBalance(PositionProtectionConfig memory) internal view override returns (uint256) {
        return debt;
    }

    function _healthFactor(address) internal view override returns (uint256) {
        return debt == 100 ? startingHF : 2 ether;
    }

    function _marketPrices(PositionProtectionConfig memory)
        internal
        pure
        override
        returns (uint256, uint256, uint8, uint8)
    {
        return (1, 1, 18, 18);
    }

    function _repayPositionDebt(PositionProtectionConfig memory settings, uint256 amount) internal override {
        debt -= amount;
        require(settings.debtToken.transfer(address(FLASH_LENDER), amount));
    }

    function _withdrawCollateral(PositionProtectionConfig memory settings, uint256 amount)
        internal
        override
        returns (uint256)
    {
        require(settings.collateralToken.transferFrom(BORROWER, address(this), amount));
        return amount;
    }

    function _refundUnusedCollateral(PositionProtectionConfig memory settings, uint256 amount)
        internal
        override
        returns (uint256)
    {
        require(settings.collateralToken.transfer(BORROWER, amount));
        return amount;
    }
}

contract BaseAavePositionProtectorTest is CoWProtocol {
    uint128 public constant FLASHLOAN_PREMIUM_TOTAL = 500;
    AavePositionProtection internal immutable handler = new AavePositionProtection();
    ComposableCoW internal registry;
    IFlashLoanRouter internal router;
    TestMarketProtector internal protector;
    bool internal repeatLenderCallback;
    address internal immutable borrower = makeAddr("borrower");

    function setUp() public override {
        super.setUp();
        registry = new ComposableCoW(address(settlement));
        // Deploy the mainnet creation bytecode with the local Settlement as its constructor argument.
        router = IFlashLoanRouter(deployCode("./test/vendored/FlashLoanRouter.json", abi.encode(settlement)));
        GPv2AllowListAuthentication allowList = GPv2AllowListAuthentication(address(settlement.authenticator()));
        vm.prank(admin.addr);
        allowList.addSolver(address(router));
        protector = new TestMarketProtector(handler, registry, settlement, router, borrower);

        deal(address(token0), borrower, 100);
        deal(address(token1), address(this), 100);
        deal(address(token1), address(settlement), 100);
        vm.startPrank(borrower);
        token0.approve(address(protector), 100);
        protector.registerProtection(
            IAavePositionProtector.PositionProtectionConfig({
                market: address(this),
                collateralToken: OZToken(address(token0)),
                debtToken: OZToken(address(token1)),
                triggerHF: 1.1 ether,
                targetHF: 1.5 ether,
                expiry: 0,
                maxOraclePriceDiscountBps: 0
            })
        );
        vm.stopPrank();
    }

    function test_quoteNeedsProtectionEvenWhenMarketCannotQuote() public {
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 100);
        assertEq(inputs.flashLoanFeeBps, FLASHLOAN_PREMIUM_TOTAL);

        // The collateral and health factor stay the same when the borrower revokes approval.
        vm.prank(borrower);
        token0.approve(address(protector), 0);
        inputs = protector.quoteInputs();
        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 0);
        assertEq(inputs.flashLender, address(0));

        inputs.config.triggerHF = 1.05 ether;
        vm.prank(borrower);
        protector.registerProtection(inputs.config);
        inputs = protector.quoteInputs();
        assertEq(inputs.config.market, address(this));
        assertFalse(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 0);
    }

    function test_registrationRejectsAnEmptyMarket() public {
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        settings.market = address(0);
        vm.prank(borrower);
        vm.expectRevert(IAavePositionProtector.InvalidRule.selector);
        protector.registerProtection(settings);
        assertEq(protector.quoteInputs().config.market, address(this));
    }

    function test_onlyBorrowerCanRegisterThroughAdapter() public {
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        protector.registerProtection(settings);
    }

    function test_expiredRuleCanStillBeRemovedFromRegistry() public {
        vm.startPrank(borrower);
        token0.approve(address(protector), 0);
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        settings.expiry = uint32(block.timestamp + 1);
        protector.registerProtection(settings);
        vm.warp(settings.expiry);

        bytes32 key = registry.hash(IConditionalOrder.ConditionalOrderParams(handler, 0, ""));
        assertEq(protector.quoteInputs().config.market, address(0));
        assertTrue(registry.singleOrders(address(protector), key));
        protector.cancel();
        protector.cancel();
        assertFalse(registry.singleOrders(address(protector), key));
        vm.stopPrank();
    }

    function test_lenderMustCallBackExactlyOnce() public {
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0] = _trade(0);
        GPv2Interaction.Data[][3] memory interactions;

        vm.mockCall(address(this), abi.encodeWithSelector(IAaveFlashLender.flashLoanSimple.selector), bytes(""));
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        _fill(trades, interactions);

        vm.clearMockedCalls();
        repeatLenderCallback = true;
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        _fill(trades, interactions);
        assertEq(token0.balanceOf(borrower), 100);
    }

    function test_routedFillReturnsPriceImprovementAndChecksCaller() public {
        deal(address(token0), address(protector), 7);
        deal(address(token1), address(protector), 9);
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0] = _trade(0);
        GPv2Interaction.Data[][3] memory interactions;
        interactions[0] = new GPv2Interaction.Data[](1);
        interactions[0][0] =
            GPv2Interaction.Data(address(this), 0, abi.encodeCall(this.checkOtherCaller, (trades[0].signature)));
        vm.expectEmit(address(protector));
        emit IAavePositionProtector.ProtectionUsed(25, 2 ether);
        _fill(trades, interactions);
        assertEq(token0.balanceOf(borrower), 75);
        assertEq(token0.allowance(address(protector), relayer), 0);
        assertEq(token0.balanceOf(address(protector)), 7);
        assertEq(token1.balanceOf(address(protector)), 9);
        // Buying 50 covers 40 principal and 2 premium, leaving 8 for the borrower.
        assertEq(token1.balanceOf(borrower), 8);
        assertEq(token1.balanceOf(address(this)), 142);
        assertEq(token1.allowance(address(protector), address(this)), 0);
    }

    function test_rescueAtLiquidationThreshold() public {
        _assertRescueAt(1 ether);
    }

    function test_rescueBelowLiquidationThreshold() public {
        _assertRescueAt(0.99 ether);
    }

    function test_missedHealthTargetRollsBackTheWholeFill() public {
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        settings.targetHF = 2.1 ether;
        vm.prank(borrower);
        protector.registerProtection(settings);

        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0] = _trade(0);
        GPv2Interaction.Data[][3] memory interactions;
        vm.expectRevert(abi.encodeWithSelector(IAavePositionProtector.TargetHealthFactorMissed.selector, 2 ether));
        _fill(trades, interactions);

        assertEq(protector.quoteInputs().position.debt, 100);
        assertEq(token0.balanceOf(borrower), 100);
        assertEq(token0.allowance(borrower, address(protector)), 100);
        assertEq(token1.balanceOf(borrower), 0);
        assertEq(token1.balanceOf(address(this)), 100);
        assertEq(token1.balanceOf(address(settlement)), 100);
    }

    function test_registrationStaysLockedDuringSettlement() public {
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0] = _trade(0);
        GPv2Interaction.Data[][3] memory interactions;
        interactions[0] = new GPv2Interaction.Data[](1);
        interactions[0][0] = GPv2Interaction.Data(
            address(this), 0, abi.encodeCall(this.checkRegistrationLocked, (protector.quoteInputs().config))
        );
        _fill(trades, interactions);
    }

    function checkRegistrationLocked(IAavePositionProtector.PositionProtectionConfig calldata settings) external {
        vm.prank(borrower);
        vm.expectRevert(IAavePositionProtector.InvalidRule.selector);
        protector.registerProtection(settings);
    }

    function test_idlePreviewAcceptsTheRegisteredOrderButSettlementNeedsTheLoan() public {
        (GPv2Order.Data memory order, bytes memory signature) = _quote(0);
        bytes32 digest = GPv2Order.hash(order, settlement.domainSeparator());
        assertEq(bytes32(protector.isValidSignature(digest, signature)), bytes32(protector.isValidSignature.selector));

        vm.prank(address(settlement));
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        protector.isValidSignature(digest, signature);
    }

    function test_matchingSignatureStillHasToAuthorizeActualTrade() public {
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0] = _trade(0);
        trades[0].appData = bytes32(uint256(1));
        _assertSettlementRejects(trades);
    }

    function test_secondTradeCannotUseThisLoan() public {
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](2);
        trades[0] = _trade(0);
        trades[1] = trades[0];
        _assertSettlementRejects(trades);
        trades[1] = _trade(bytes32(uint256(1)));
        _assertSettlementRejects(trades);
    }

    function checkOtherCaller(bytes calldata prefixed) external {
        bytes calldata signature = prefixed[20:];
        GPv2Order.Data memory order = abi.decode(signature, (GPv2Order.Data));
        bytes32 digest = GPv2Order.hash(order, settlement.domainSeparator());
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        protector.isValidSignature(digest, signature);
    }

    // Aave transfers the principal before the callback and collects repayment afterwards.
    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata data, uint16) external {
        uint256 premium = amount * FLASHLOAN_PREMIUM_TOTAL / 10_000;
        require(IERC20(asset).transfer(receiver, amount));
        require(IAavePositionProtector(receiver).executeOperation(asset, amount, premium, msg.sender, data));
        if (repeatLenderCallback) {
            require(IAavePositionProtector(receiver).executeOperation(asset, amount, premium, msg.sender, data));
        }
        require(IERC20(asset).transferFrom(receiver, address(this), amount + premium));
    }

    function _quote(bytes32 appData) internal view returns (GPv2Order.Data memory order, bytes memory signature) {
        AavePositionProtection.Quote memory quote =
            AavePositionProtection.Quote(token0, token1, 50, 50, appData, type(uint32).max);
        return registry.getTradeableOrderWithSignature(
            address(protector),
            IConditionalOrder.ConditionalOrderParams(handler, 0, ""),
            abi.encode(quote),
            new bytes32[](0)
        );
    }

    function _trade(bytes32 appData) internal view returns (GPv2Trade.Data memory trade) {
        (GPv2Order.Data memory order, bytes memory signature) = _quote(appData);
        trade.buyTokenIndex = 1;
        trade.receiver = order.receiver;
        trade.sellAmount = order.sellAmount;
        trade.buyAmount = order.buyAmount;
        trade.validTo = order.validTo;
        trade.appData = order.appData;
        trade.flags = GPv2TradeEncoder.encodeFlags(order, GPv2Signing.Scheme.Eip1271);
        trade.signature = abi.encodePacked(address(protector), signature);
    }

    function _assertRescueAt(uint256 startingHF) internal {
        protector.setStartingHealthFactor(startingHF);
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertEq(inputs.position.healthFactor, startingHF);
        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 100);
        assertEq(inputs.flashLender, address(this));

        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0] = _trade(0);
        GPv2Interaction.Data[][3] memory interactions;
        _fill(trades, interactions);

        inputs = protector.quoteInputs();
        assertEq(inputs.position.debt, 60);
        assertGe(inputs.position.healthFactor, inputs.config.targetHF);
        assertFalse(inputs.needsProtection);
    }

    function _assertSettlementRejects(GPv2Trade.Data[] memory trades) internal {
        GPv2Interaction.Data[][3] memory interactions;
        vm.expectRevert(bytes("Settlement reverted"));
        _fill(trades, interactions);
        assertEq(token0.balanceOf(borrower), 100);
    }

    function _fill(GPv2Trade.Data[] memory trades, GPv2Interaction.Data[][3] memory interactions) internal {
        IERC20[] memory tokens = new IERC20[](2);
        (tokens[0], tokens[1]) = (token0, token1);
        uint256[] memory prices = new uint256[](2);
        (prices[0], prices[1]) = (2, 1);
        bytes memory batch = abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions));
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(40, address(protector), address(this), address(token1));
        vm.prank(solver.addr);
        router.flashLoanAndSettle(loans, batch);
    }
}

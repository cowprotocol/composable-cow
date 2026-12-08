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
    uint256 private debt = 100;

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

    function _position(PositionProtectionConfig storage settings) internal view override returns (Position memory p) {
        p.debt = debt;
        p.healthFactor = _healthFactor(settings.market);
        p.collateralBalance = settings.collateralToken.balanceOf(BORROWER);
        p.allowance = settings.collateralToken.allowance(BORROWER, address(this));
    }

    function _marketAllowsQuote(Position memory position) internal pure override returns (bool) {
        return position.debt != 0 && position.allowance != 0;
    }

    function _debtBalance(PositionProtectionConfig storage) internal view override returns (uint256) {
        return debt;
    }

    function _healthFactor(address) internal view override returns (uint256) {
        return debt == 100 ? 1.1 ether : 2 ether;
    }

    function _marketPrices(PositionProtectionConfig storage)
        internal
        pure
        override
        returns (uint256, uint256, uint8, uint8)
    {
        return (1, 1, 18, 18);
    }

    function _repayPositionDebt(PositionProtectionConfig storage settings, uint256 amount) internal override {
        debt -= amount;
        require(settings.debtToken.transfer(address(FLASH_LENDER), amount));
    }

    function _withdrawCollateral(PositionProtectionConfig storage settings, uint256 amount)
        internal
        override
        returns (uint256)
    {
        require(settings.collateralToken.transferFrom(BORROWER, address(this), amount));
        return amount;
    }

    function _restoreCollateral(PositionProtectionConfig storage settings, uint256 amount)
        internal
        override
        returns (uint256)
    {
        require(settings.collateralToken.transfer(BORROWER, amount));
        return amount;
    }
}

contract BaseAavePositionProtectorTest is CoWProtocol {
    AavePositionProtection private immutable handler = new AavePositionProtection();
    ComposableCoW private registry;
    IFlashLoanRouter private router;
    TestMarketProtector private protector;
    bool private repeatLenderCallback;
    address private immutable borrower = makeAddr("borrower");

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
        vm.mockCall(
            address(this),
            abi.encodeWithSelector(IAaveFlashLender.FLASHLOAN_PREMIUM_TOTAL.selector),
            abi.encode(uint128(5))
        );
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertTrue(inputs.active && inputs.needsProtection && inputs.canQuote);
        assertEq(inputs.flashLoanFeeBps, 5);

        // The collateral and health factor stay the same when the borrower revokes approval.
        vm.prank(borrower);
        token0.approve(address(protector), 0);
        inputs = protector.quoteInputs();
        assertTrue(inputs.active && inputs.needsProtection);
        assertFalse(inputs.canQuote);
        assertEq(inputs.flashLender, address(0));

        inputs.config.triggerHF = 1.05 ether;
        vm.prank(borrower);
        protector.registerProtection(inputs.config);
        inputs = protector.quoteInputs();
        assertTrue(inputs.active);
        assertFalse(inputs.needsProtection);
        assertFalse(inputs.canQuote);
    }

    function test_expiredRuleCanStillBeRemovedFromRegistry() public {
        vm.startPrank(borrower);
        token0.approve(address(protector), 0);
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        settings.expiry = uint32(block.timestamp + 1);
        protector.registerProtection(settings);
        vm.warp(settings.expiry);

        bytes32 key = registry.hash(IConditionalOrder.ConditionalOrderParams(handler, 0, ""));
        assertFalse(protector.quoteInputs().active);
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
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0] = _trade(0);
        GPv2Interaction.Data[][3] memory interactions;
        interactions[0] = new GPv2Interaction.Data[](1);
        interactions[0][0] =
            GPv2Interaction.Data(address(this), 0, abi.encodeCall(this.checkOtherCaller, (trades[0].signature)));
        _fill(trades, interactions);
        assertEq(token0.balanceOf(borrower), 75);
        assertEq(token0.allowance(address(protector), relayer), 0);
        assertEq(token1.balanceOf(address(protector)), 0);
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
        require(IERC20(asset).transfer(receiver, amount));
        require(IAavePositionProtector(receiver).executeOperation(asset, amount, 0, msg.sender, data));
        if (repeatLenderCallback) {
            require(IAavePositionProtector(receiver).executeOperation(asset, amount, 0, msg.sender, data));
        }
        require(IERC20(asset).transferFrom(receiver, address(this), amount));
    }

    function _quote(bytes32 appData) private view returns (GPv2Order.Data memory order, bytes memory signature) {
        AavePositionProtection.Quote memory quote =
            AavePositionProtection.Quote(token0, token1, 50, 50, appData, type(uint32).max);
        return registry.getTradeableOrderWithSignature(
            address(protector),
            IConditionalOrder.ConditionalOrderParams(handler, 0, ""),
            abi.encode(quote),
            new bytes32[](0)
        );
    }

    function _trade(bytes32 appData) private view returns (GPv2Trade.Data memory trade) {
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

    function _assertSettlementRejects(GPv2Trade.Data[] memory trades) private {
        GPv2Interaction.Data[][3] memory interactions;
        vm.expectRevert(bytes("Settlement reverted"));
        _fill(trades, interactions);
        assertEq(token0.balanceOf(borrower), 100);
    }

    function _fill(GPv2Trade.Data[] memory trades, GPv2Interaction.Data[][3] memory interactions) private {
        IERC20[] memory tokens = new IERC20[](2);
        (tokens[0], tokens[1]) = (token0, token1);
        uint256[] memory prices = new uint256[](2);
        (prices[0], prices[1]) = (2, 1);
        bytes memory batch = abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions));
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(50, address(protector), address(this), address(token1));
        vm.prank(solver.addr);
        router.flashLoanAndSettle(loans, batch);
    }
}

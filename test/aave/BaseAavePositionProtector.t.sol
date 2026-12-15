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
import {AavePositionProtectionHandler} from "../../src/types/AavePositionProtectionHandler.sol";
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

    AavePositionProtectionHandler internal immutable HANDLER = new AavePositionProtectionHandler();
    address internal immutable BORROWER = makeAddr("borrower");

    ComposableCoW internal registry;
    IFlashLoanRouter internal router;
    MockBaseAavePositionProtector internal protector;
    GPv2Trade.Data[] internal quotedTrades;
    bytes32 internal pairId;
    bool internal repeatLenderCallback;

    function setUp() public override {
        super.setUp();

        registry = new ComposableCoW(address(settlement));

        // Use the upstream router with the local Settlement.
        router = IFlashLoanRouter(deployCode("./test/vendored/FlashLoanRouter.json", abi.encode(settlement)));
        GPv2AllowListAuthentication allowList = GPv2AllowListAuthentication(address(settlement.authenticator()));
        vm.prank(admin.addr);
        allowList.addSolver(address(router));

        pairId = keccak256(abi.encode(address(this), token0, token1));
        deal(address(token0), BORROWER, INITIAL_COLLATERAL);
        deal(address(token1), address(this), PRINCIPAL);

        // Fund batches with two trades so the rejection tests isolate order validation.
        deal(address(token1), address(settlement), SETTLEMENT_LIQUIDITY);

        _openPosition(1);
        quotedTrades.push(_trade(DEFAULT_APP_DATA));
    }

    function _limits() internal pure returns (IAavePositionProtector.Limits memory) {
        return IAavePositionProtector.Limits(TRIGGER_HF, TARGET_HF, 0, 0);
    }

    // Put the pair used for settlement last to exercise lookup at the end of the list.
    function _pairs(uint256 count) internal view returns (IAavePositionProtector.Pair[] memory pairs) {
        pairs = new IAavePositionProtector.Pair[](count);
        for (uint256 i; i < count; ++i) {
            OZToken debt = i + 1 == count ? OZToken(address(token1)) : OZToken(address(uint160(i + 1)));
            pairs[i] = IAavePositionProtector.Pair(OZToken(address(token0)), debt, 0, 0);
        }
    }

    function _openPosition(uint256 count) internal {
        protector = _deploy(BORROWER, address(this));
        protector.setDebt(INITIAL_DEBT);
        protector.setHealthFactors(TRIGGER_HF, HEALTH_FACTOR_AFTER_REPAYMENT);
        protector.setOraclePrices(ORACLE_PRICE, ORACLE_PRICE, TOKEN_DECIMALS, TOKEN_DECIMALS);
        vm.startPrank(BORROWER);
        token0.approve(address(protector), INITIAL_COLLATERAL);
        protector.setProtection(_limits(), _pairs(count));
        vm.stopPrank();
    }

    function test_revertWhen_InvalidDeployment_borrowerMarketOrRelayerIsZero() external {
        vm.expectRevert(IAavePositionProtector.InvalidDeployment.selector);
        _deploy(address(0), address(this));

        vm.expectRevert(IAavePositionProtector.InvalidDeployment.selector);
        _deploy(BORROWER, address(0));

        vm.mockCall(address(settlement), abi.encodeCall(CoWSettlement.vaultRelayer, ()), abi.encode(address(0)));
        vm.expectRevert(IAavePositionProtector.InvalidDeployment.selector);
        _deploy(BORROWER, address(this));
    }

    function test_success_quoteIncludesCollateralAndLoanTerms() external {
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs(pairId);

        assertEq(protector.borrower(), BORROWER);
        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, INITIAL_COLLATERAL);
        assertEq(inputs.flashLender, address(this));
        assertEq(inputs.flashLoanFeeBps, FLASHLOAN_PREMIUM_TOTAL);
    }

    function test_success_quoteStillReportsNeedWithoutCollateralApproval() external {
        vm.prank(BORROWER);
        token0.approve(address(protector), 0);

        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs(pairId);

        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 0);
        assertEq(inputs.flashLender, address(0));
    }

    function test_success_recoveredPositionNeedsNoNewQuoteAndRejectsOldFill() external {
        protector.setHealthFactors(HF_ABOVE_TRIGGER, HEALTH_FACTOR_AFTER_REPAYMENT);

        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs(pairId);

        assertTrue(protector.isProtectionActive());
        assertEq(inputs.config.market, address(this));
        assertFalse(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, 0);

        vm.expectRevert(
            abi.encodeWithSelector(IAavePositionProtector.IneligibleHealthFactor.selector, HF_ABOVE_TRIGGER)
        );
        _fill(quotedTrades);
    }

    function test_revertWhen_BorrowerOnly_otherAccountChangesProtection() external {
        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        protector.setProtection(_limits(), _pairs(1));

        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        protector.cancel();
    }

    function test_invalidReplacementKeepsPreviousPairs() external {
        IAavePositionProtector.Pair[] memory pairs = _pairs(2);
        vm.startPrank(BORROWER);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(_limits(), _pairs(0));

        pairs[1].debtToken = pairs[0].debtToken;
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(_limits(), pairs);

        pairs[1].debtToken = pairs[1].collateralToken;
        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        protector.setProtection(_limits(), pairs);

        pairs[1].debtToken = OZToken(address(0));
        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        protector.setProtection(_limits(), pairs);
        vm.stopPrank();

        assertEq(protector.pairIds().length, 1);
        _fill(quotedTrades);
    }

    function test_oldOrderCannotUseAnUnapprovedCombination() external {
        IAavePositionProtector.Pair[] memory pairs = _pairs(2);
        // Both tokens remain approved, but only in separate pairs.
        pairs[1].collateralToken = OZToken(address(token2));
        vm.prank(BORROWER);
        protector.setProtection(_limits(), pairs);

        assertFalse(protector.isProtectionNeeded(pairId, address(token0), address(token1), ORDER_VALID_TO));
        assertEq(protector.quoteInputs(pairId).config.market, address(0));
        _expectFillRevert(IAavePositionProtector.InvalidConfig.selector);
    }

    function test_reorderingKeepsTheRemainderAndSharesCollateralAllowance() external {
        (GPv2Trade.Data[] memory trades, bytes memory uid) = _firstPartialFill(TARGET_HF);
        protector.setHealthFactors(TRIGGER_HF, TARGET_HF);
        vm.prank(BORROWER);
        protector.setProtection(_limits(), _pairs(2));

        bytes32[] memory ids = protector.pairIds();
        assertEq(ids[1], pairId);
        uint256 remaining = token0.allowance(BORROWER, address(protector));
        assertLt(remaining, INITIAL_COLLATERAL);
        assertEq(protector.quoteInputs(ids[0]).position.allowance, remaining);
        assertEq(protector.quoteInputs(ids[1]).position.allowance, remaining);

        trades[0].executedAmount = 20;
        GPv2Interaction.Data[][3] memory interactions;
        _fill(trades, interactions, 16);
        assertEq(settlement.filledAmount(uid), BUY_AMOUNT);
    }

    function test_sameTokensCannotRedirectAnOrderToDifferentReserves() external {
        IAavePositionProtector.Pair[] memory pairs = _pairs(1);
        pairs[0].debtReserveId = 1;
        vm.prank(BORROWER);
        protector.setProtection(_limits(), pairs);
        pairId = keccak256(abi.encode(address(this), uint256(0), uint256(1)));
        GPv2Trade.Data[] memory trades = _singleTrade();

        pairs[0].debtReserveId = 2;
        vm.prank(BORROWER);
        protector.setProtection(_limits(), pairs);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        _fill(trades);

        pairId = keccak256(abi.encode(address(this), uint256(0), uint256(2)));
        GPv2Trade.Data memory replacement = _trade(DEFAULT_APP_DATA);
        assertTrue(trades[0].appData != replacement.appData);
        trades[0].signature = replacement.signature;
        vm.expectRevert(bytes("Settlement reverted"));
        _fill(trades);
    }

    // Run with --isolate -vvvv to compare individual calls, including settlement of the last pair.
    function test_gas_onePair() external {
        _benchmark(1);
    }

    function test_gas_32Pairs() external {
        _benchmark(32);
    }

    function _benchmark(uint256 count) internal {
        _openPosition(count);
        _assertRescueAt(LIQUIDATION_THRESHOLD);
        IAavePositionProtector.Limits memory limits = _limits();
        limits.expiry = uint32(block.timestamp + 1 seconds);
        vm.prank(BORROWER);
        protector.setProtection(limits, _pairs(count));
        vm.warp(limits.expiry);
        vm.prank(BORROWER);
        protector.cancel();
        assertEq(protector.pairIds().length, 0);
    }

    function test_success_cancelDeactivatesConfigWithoutExpiry() external {
        vm.prank(BORROWER);
        protector.cancel();

        assertEq(protector.config().market, address(0));
        assertEq(protector.pairIds().length, 0);
        assertFalse(protector.isProtectionActive());
    }

    function test_success_cancelRemovesExpiredRegistration() external {
        IAavePositionProtector.Limits memory limits = _limits();
        limits.expiry = uint32(block.timestamp + 1 seconds);
        bytes32 key = registry.hash(IConditionalOrder.ConditionalOrderParams(HANDLER, 0, ""));
        vm.prank(BORROWER);
        protector.setProtection(limits, _pairs(1));
        assertTrue(protector.isProtectionActive());
        vm.warp(limits.expiry);

        // The config has expired, but the registry still holds the order.
        IAavePositionProtector.PositionProtectionConfig memory config = protector.config();
        assertEq(config.market, address(this));
        assertEq(config.expiry, limits.expiry);
        assertEq(address(config.collateralToken), address(token0));
        assertEq(address(config.debtToken), address(token1));
        assertFalse(protector.isProtectionActive());
        assertEq(protector.quoteInputs(pairId).config.market, address(0));
        assertTrue(registry.singleOrders(address(protector), key));

        vm.startPrank(BORROWER);
        protector.cancel();
        protector.cancel();
        vm.stopPrank();

        assertFalse(registry.singleOrders(address(protector), key));
    }

    function test_revertWhen_InvalidConfig_borrowerCancelsAfterQuote() external {
        vm.prank(BORROWER);
        protector.cancel();
        _expectFillRevert(IAavePositionProtector.InvalidConfig.selector);
    }

    function test_revertWhen_InvalidLoan_callerIsNotRouter() external {
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        protector.flashLoanAndCallBack(address(this), address(token1), PRINCIPAL, "");
    }

    function test_revertWhen_InvalidLoan_positionDebtFallsBelowPrincipal() external {
        protector.setDebt(PRINCIPAL - 1);
        _expectFillRevert(IAavePositionProtector.InvalidLoan.selector);
    }

    function test_revertWhen_InsufficientCollateralAllowance_borrowerLowersApproval() external {
        vm.prank(BORROWER);
        token0.approve(address(protector), SELL_LIMIT - 1);
        _expectFillRevert(IAavePositionProtector.InsufficientCollateralAllowance.selector);
    }

    function test_revertWhen_UnsupportedPosition_collateralFallsBelowSellLimit() external {
        deal(address(token0), BORROWER, SELL_LIMIT - 1);
        _expectFillRevert(IAavePositionProtector.UnsupportedPosition.selector);
    }

    function test_revertWhen_InvalidLoan_callbackIsNotSettle() external {
        bytes memory callback = abi.encodePacked(uint256(0), CoWSettlement.vaultRelayer.selector);

        vm.prank(address(router));
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        protector.flashLoanAndCallBack(address(this), address(token1), PRINCIPAL, callback);
    }

    function test_revertWhen_InvalidLoan_batchHasNoMatchingTrade() external {
        quotedTrades[0].signature = abi.encodePacked(BORROWER, quotedTrades[0].signature);
        _expectFillRevert(IAavePositionProtector.InvalidLoan.selector);
    }

    function test_revertWhen_InvalidConfig_buyTokenIsNotDebtToken() external {
        quotedTrades[0].buyTokenIndex = quotedTrades[0].sellTokenIndex;
        _expectFillRevert(IAavePositionProtector.InvalidConfig.selector);
    }

    function test_revertWhen_InvalidOrderExpiry_orderHasExpired() external {
        vm.warp(quotedTrades[0].validTo);
        _expectFillRevert(IAavePositionProtector.InvalidOrderExpiry.selector);
    }

    function test_revertWhen_InvalidLoan_buyAmountDoesNotCoverFee() external {
        quotedTrades[0].executedAmount = FLASH_LOAN_REPAYMENT - 1;
        _expectFillRevert(IAavePositionProtector.InvalidLoan.selector);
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

    function test_success_fullFillReachesTargetAndPreservesExistingBalances() external {
        uint256 prefundedCollateral = 7;
        uint256 prefundedDebtTokens = 9;
        deal(address(token0), address(protector), prefundedCollateral);
        deal(address(token1), address(protector), prefundedDebtTokens);
        GPv2Trade.Data[] memory trades = _singleTrade();

        (GPv2Order.Data memory order,) = _quote(DEFAULT_APP_DATA);
        bytes32 digest = GPv2Order.hash(order, settlement.domainSeparator());

        vm.expectEmit(address(protector));
        emit IAavePositionProtector.ProtectionUsed(COLLATERAL_SOLD, HEALTH_FACTOR_AFTER_REPAYMENT);
        _fill(trades);

        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL - COLLATERAL_SOLD);
        assertEq(token1.balanceOf(BORROWER), BUY_AMOUNT - FLASH_LOAN_REPAYMENT);
        assertEq(settlement.filledAmount(abi.encodePacked(digest, address(protector), ORDER_VALID_TO)), BUY_AMOUNT);
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs(pairId);
        assertEq(inputs.position.debt, INITIAL_DEBT - PRINCIPAL);
        assertGe(inputs.position.healthFactor, TARGET_HF);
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

    function test_revertWhen_UnexpectedTokenMovement_principalDoesNotArrive() external {
        _expectMissingTransfer(abi.encodeCall(IERC20.transfer, (address(protector), PRINCIPAL)));
    }

    function test_revertWhen_UnexpectedTokenMovement_saleProceedsDoNotArrive() external {
        _expectMissingTransfer(abi.encodeCall(IERC20.transfer, (address(protector), BUY_AMOUNT)));
    }

    function test_revertWhen_UnexpectedTokenMovement_repaymentWouldUseExistingFunds() external {
        uint256 fee = BUY_AMOUNT - FLASH_LOAN_REPAYMENT + 1;
        deal(address(token1), address(protector), fee);
        protector.setRepaymentFee(fee);
        _expectFillRevert(IAavePositionProtector.UnexpectedTokenMovement.selector);

        assertEq(token1.balanceOf(address(protector)), fee);
    }

    function test_revertWhen_UnexpectedTokenMovement_lenderLeavesRepaymentUncollected() external {
        _expectMissingTransfer(
            abi.encodeCall(IERC20.transferFrom, (address(protector), address(this), FLASH_LOAN_REPAYMENT))
        );
    }

    function test_revertWhen_PriceBelowOracleFloor_collateralPriceRises() external {
        uint256 collateralPrice = BUY_AMOUNT / COLLATERAL_SOLD + 1;
        protector.setOraclePrices(collateralPrice, ORACLE_PRICE, TOKEN_DECIMALS, TOKEN_DECIMALS);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAavePositionProtector.PriceBelowOracleFloor.selector, BUY_AMOUNT, COLLATERAL_SOLD * collateralPrice
            )
        );
        _fill(quotedTrades);
    }

    function test_revertWhen_DebtNotReduced_positionStillOwesOriginalAmount() external {
        GPv2Interaction.Data[][3] memory interactions;
        interactions[2] = new GPv2Interaction.Data[](1);
        interactions[2][0] =
            GPv2Interaction.Data(address(protector), 0, abi.encodeCall(protector.setDebt, (INITIAL_DEBT)));

        vm.expectRevert(IAavePositionProtector.DebtNotReduced.selector);
        _fill(quotedTrades, interactions);
    }

    function test_revertWhen_TargetHealthFactorMissed_fillRollsBack() external {
        protector.setHealthFactors(TRIGGER_HF, HF_ABOVE_TRIGGER);
        GPv2Trade.Data[] memory trades = _singleTrade();

        vm.expectRevert(
            abi.encodeWithSelector(IAavePositionProtector.TargetHealthFactorMissed.selector, HF_ABOVE_TRIGGER)
        );
        _fill(trades);

        assertEq(protector.quoteInputs(pairId).position.debt, INITIAL_DEBT);
        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL);
        assertEq(token0.allowance(BORROWER, address(protector)), INITIAL_COLLATERAL);
        assertEq(token1.balanceOf(BORROWER), 0);
        assertEq(token1.balanceOf(address(this)), PRINCIPAL);
        assertEq(token1.balanceOf(address(settlement)), SETTLEMENT_LIQUIDITY);
    }

    function test_revertWhen_InvalidConfig_borrowerChangesProtectionDuringSettlement() external {
        GPv2Trade.Data[] memory trades = _singleTrade();
        GPv2Interaction.Data[][3] memory interactions;
        interactions[0] = new GPv2Interaction.Data[](1);
        interactions[0][0] = GPv2Interaction.Data(address(this), 0, abi.encodeCall(this.checkRegistrationLocked, ()));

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
    function checkRegistrationLocked() external {
        IAavePositionProtector.Limits memory limits = _limits();
        vm.prank(BORROWER);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(limits, _pairs(1));

        vm.prank(BORROWER);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.cancel();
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

    function _deploy(address borrower, address market) internal returns (MockBaseAavePositionProtector) {
        return new MockBaseAavePositionProtector(
            HANDLER,
            registry,
            CoWSettlement(address(settlement)),
            IAaveFlashLender(address(this)),
            router,
            borrower,
            market
        );
    }

    function _expectFillRevert(bytes4 errorSelector) internal {
        vm.expectRevert(errorSelector);
        _fill(quotedTrades);
    }

    function _expectMissingTransfer(bytes memory transferCall) internal {
        vm.mockCall(address(token1), transferCall, abi.encode(true));
        _expectFillRevert(IAavePositionProtector.UnexpectedTokenMovement.selector);
    }

    function _quote(bytes32 appData) internal view returns (GPv2Order.Data memory order, bytes memory signature) {
        AavePositionProtectionHandler.Quote memory quote =
            AavePositionProtectionHandler.Quote(token0, token1, SELL_LIMIT, BUY_AMOUNT, pairId, ORDER_VALID_TO);
        return registry.getTradeableOrderWithSignature(
            address(protector),
            IConditionalOrder.ConditionalOrderParams(HANDLER, 0, ""),
            abi.encode(quote, abi.encodePacked(appData)),
            new bytes32[](0)
        );
    }

    function _trade(bytes32 appData) internal view returns (GPv2Trade.Data memory trade) {
        (GPv2Order.Data memory order, bytes memory signature) = _quote(appData);

        trade.buyTokenIndex = DEBT_TOKEN_INDEX;
        trade.receiver = order.receiver;
        trade.sellAmount = order.sellAmount;
        trade.buyAmount = order.buyAmount;
        trade.executedAmount = order.buyAmount;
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
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs(pairId);
        GPv2Trade.Data[] memory trades = _singleTrade();

        assertEq(inputs.position.healthFactor, healthFactor);
        assertTrue(inputs.needsProtection);
        assertEq(inputs.position.collateralBalance, INITIAL_COLLATERAL);

        _fill(trades);

        inputs = protector.quoteInputs(pairId);
        assertEq(inputs.position.debt, INITIAL_DEBT - PRINCIPAL);
        assertGe(inputs.position.healthFactor, TARGET_HF);
        assertFalse(inputs.needsProtection);
    }

    function _fill(GPv2Trade.Data[] memory trades) internal {
        GPv2Interaction.Data[][3] memory interactions;
        _fill(trades, interactions);
    }

    function _fill(GPv2Trade.Data[] memory trades, GPv2Interaction.Data[][3] memory interactions) internal {
        _fill(trades, interactions, PRINCIPAL);
    }

    function _fill(GPv2Trade.Data[] memory trades, GPv2Interaction.Data[][3] memory interactions, uint256 principal)
        internal
    {
        IERC20[] memory tokens = new IERC20[](2);
        (tokens[0], tokens[DEBT_TOKEN_INDEX]) = (token0, token1);
        uint256[] memory prices = new uint256[](2);
        (prices[0], prices[DEBT_TOKEN_INDEX]) = (COLLATERAL_CLEARING_PRICE, DEBT_CLEARING_PRICE);
        bytes memory batch = abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions));
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(principal, address(protector), address(this), address(token1));

        vm.prank(solver.addr);
        router.flashLoanAndSettle(loans, batch);
    }

    function test_isProtectionNeededChecksTokensAndExpiry() external {
        IAavePositionProtector.Limits memory limits = _limits();
        limits.expiry = uint32(block.timestamp + 1 hours);
        vm.prank(BORROWER);
        protector.setProtection(limits, _pairs(1));

        address sell = address(token0);
        address buy = address(token1);
        assertTrue(protector.isProtectionNeeded(pairId, sell, buy, limits.expiry));
        assertFalse(protector.isProtectionNeeded(pairId, address(this), buy, limits.expiry));
        assertFalse(protector.isProtectionNeeded(pairId, sell, address(this), limits.expiry));
        assertFalse(protector.isProtectionNeeded(pairId, sell, buy, uint32(block.timestamp)));
        assertFalse(protector.isProtectionNeeded(pairId, sell, buy, limits.expiry + 1));
    }

    function test_partialBuyWaitsForTriggerAndRequiresTargetOnLastFill() external {
        (GPv2Order.Data memory order,) = _quote(DEFAULT_APP_DATA);
        (GPv2Trade.Data[] memory trades, bytes memory uid) = _firstPartialFill(HF_ABOVE_TRIGGER);
        GPv2Interaction.Data[][3] memory interactions;
        assertEq(settlement.filledAmount(uid), 30);
        assertFalse(
            protector.isProtectionNeeded(pairId, address(order.sellToken), address(order.buyToken), order.validTo)
        );
        trades[0].executedAmount = 20;
        vm.expectRevert(
            abi.encodeWithSelector(IAavePositionProtector.IneligibleHealthFactor.selector, HF_ABOVE_TRIGGER)
        );
        _fill(trades, interactions, 16);

        // Once the trigger is met again, the original BUY can finish only at the target.
        protector.setHealthFactors(TRIGGER_HF, HF_ABOVE_TRIGGER);
        assertTrue(
            protector.isProtectionNeeded(pairId, address(order.sellToken), address(order.buyToken), order.validTo)
        );
        vm.expectRevert(
            abi.encodeWithSelector(IAavePositionProtector.TargetHealthFactorMissed.selector, HF_ABOVE_TRIGGER)
        );
        _fill(trades, interactions, 16);
        assertEq(settlement.filledAmount(uid), 30);
        assertEq(protector.quoteInputs(pairId).position.debt, INITIAL_DEBT - 24);
        protector.setHealthFactors(TRIGGER_HF, TARGET_HF);
        // The 25-unit debit fits the remaining budget of 35 but exceeds this fill's limit of 20.
        protector.setOraclePrices(1, 2, TOKEN_DECIMALS, TOKEN_DECIMALS);
        protector.setWithdrawalRounding(15);
        vm.expectRevert(IAavePositionProtector.InsufficientCollateralAllowance.selector);
        _fill(trades, interactions, 16);
        assertEq(settlement.filledAmount(uid), 30);
        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL - 15);
        protector.setWithdrawalRounding(0);
        _fill(trades, interactions, 16);
        assertEq(settlement.filledAmount(uid), BUY_AMOUNT);
        assertEq(token0.balanceOf(BORROWER), INITIAL_COLLATERAL - COLLATERAL_SOLD);
    }

    function test_partialBuyMustImproveHealth() external {
        GPv2Trade.Data[] memory trades = quotedTrades;
        trades[0].executedAmount = 20;
        protector.setHealthFactors(TRIGGER_HF, TRIGGER_HF);
        GPv2Interaction.Data[][3] memory interactions;
        vm.expectRevert(abi.encodeWithSelector(IAavePositionProtector.IneligibleHealthFactor.selector, TRIGGER_HF));
        _fill(trades, interactions, 16);
    }

    function test_expiredRemainderCannotFillEvenAtTrigger() external {
        (GPv2Trade.Data[] memory trades,) = _firstPartialFill(HF_ABOVE_TRIGGER);
        protector.setHealthFactors(TRIGGER_HF, TARGET_HF);
        vm.warp(ORDER_VALID_TO);
        trades[0].executedAmount = 20;
        GPv2Interaction.Data[][3] memory interactions;
        vm.expectRevert(IAavePositionProtector.InvalidOrderExpiry.selector);
        _fill(trades, interactions, 16);
    }

    function test_remainderUsesCurrentConfigAfterCancellationAndRegistration() external {
        (GPv2Trade.Data[] memory trades, bytes memory uid) = _firstPartialFill(TARGET_HF);
        IAavePositionProtector.Limits memory limits = _limits();
        trades[0].executedAmount = 20;
        GPv2Interaction.Data[][3] memory interactions;
        vm.prank(BORROWER);
        protector.cancel();
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        _fill(trades, interactions, 16);

        limits.triggerHF = TRIGGER_HF - 1;
        vm.prank(BORROWER);
        protector.setProtection(limits, _pairs(1));
        protector.setHealthFactors(TRIGGER_HF, TARGET_HF);
        vm.expectRevert(abi.encodeWithSelector(IAavePositionProtector.IneligibleHealthFactor.selector, TRIGGER_HF));
        _fill(trades, interactions, 16);
        assertEq(settlement.filledAmount(uid), 30);

        protector.setHealthFactors(limits.triggerHF, TARGET_HF);
        _fill(trades, interactions, 16);
        assertEq(settlement.filledAmount(uid), BUY_AMOUNT);
    }

    function _firstPartialFill(uint256 healthAfterFill)
        internal
        returns (GPv2Trade.Data[] memory trades, bytes memory uid)
    {
        protector.setHealthFactors(TRIGGER_HF, healthAfterFill);
        (GPv2Order.Data memory order,) = _quote(DEFAULT_APP_DATA);
        bytes32 digest = GPv2Order.hash(order, settlement.domainSeparator());
        uid = abi.encodePacked(digest, address(protector), ORDER_VALID_TO);
        trades = quotedTrades;
        trades[0].executedAmount = 30;
        GPv2Interaction.Data[][3] memory interactions;
        _fill(trades, interactions, 24);
    }
}

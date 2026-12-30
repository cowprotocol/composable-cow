// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Test} from "aave-v4/lib/forge-std/src/Test.sol";
import {IAccessManaged} from "aave-v4/src/dependencies/openzeppelin/IAccessManaged.sol";
import {IAaveFlashLender} from "../../src/vendored/IAaveFlashLender.sol";
import {CoWSettlement} from "../../src/vendored/CoWSettlement.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {IPositionManagerBase} from "aave-v4/src/position-manager/interfaces/IPositionManagerBase.sol";
import {IAaveOracle} from "aave-v4/src/spoke/interfaces/IAaveOracle.sol";
import {IPriceFeed} from "aave-v4/src/spoke/interfaces/IPriceFeed.sol";
import {IPriceOracle} from "aave-v4/src/spoke/interfaces/IPriceOracle.sol";
import {ReserveFlagsMap} from "aave-v4/src/spoke/libraries/ReserveFlagsMap.sol";
import {ISpoke, ReserveFlags} from "aave-v4/src/spoke/interfaces/ISpoke.sol";
import {IGiverPositionManager} from "aave-v4/src/position-manager/interfaces/IGiverPositionManager.sol";
import {ITakerPositionManager} from "aave-v4/src/position-manager/interfaces/ITakerPositionManager.sol";
import {
    GPv2Interaction,
    GPv2Order,
    GPv2Settlement,
    GPv2Signing,
    GPv2Trade,
    IERC20
} from "cowprotocol/contracts/GPv2Settlement.sol";
import {Loan, IFlashLoanRouter} from "../../src/vendored/IFlashLoanRouter.sol";
import {AavePositionProtectionHandler} from "../../src/types/AavePositionProtectionHandler.sol";
import {AaveV4PositionProtector} from "../../src/aave/AaveV4PositionProtector.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {IWETH} from "../helpers/IWETH.sol";
import {GPv2TradeEncoder} from "../vendored/GPv2TradeEncoder.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";

/// @dev Set ETH_RPC_URL to an Ethereum archive endpoint to run the fork suite.
contract AaveV4PositionProtectorForkTest is Test {
    struct Fill {
        /// @notice Full BUY order returned by the registered handler.
        GPv2Order.Data order;
        /// @notice ERC-1271 signature payload for the Protector and this order.
        bytes signature;
        /// @notice CoW order UID used to verify the fill in Settlement.
        bytes uid;
        uint256 spent;
        uint256 principal;
    }

    ISpoke internal constant SPOKE = ISpoke(0x94e7A5dCbE816e498b89aB752661904E2F56c485);
    IGiverPositionManager internal constant GIVER = IGiverPositionManager(0x17A54b8d6D9C68e7fa1C7112AC998EA1BA51d11e);
    ITakerPositionManager internal constant TAKER = ITakerPositionManager(0x6c044c0D3801499bCAbfAd458B70880bc518e9F7);
    IAaveFlashLender internal constant LENDER = IAaveFlashLender(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    GPv2Settlement internal constant SETTLEMENT = GPv2Settlement(payable(0x9008D19f58AAbD9eD0D60971565AA8510560ab41));
    IFlashLoanRouter internal constant ROUTER = IFlashLoanRouter(0x9da8B48441583a2b93e2eF8213aAD0EC0b392C69);
    ComposableCoW internal constant REGISTRY = ComposableCoW(0xfdaFc9d1902f4e0b84f65F49f244b32b31013b74);
    IWETH internal constant WETH = IWETH(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    IERC20 internal constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    address internal constant SOLVER = 0x95480d3f27658E73b2785D30beb0c847D78294c7;
    uint256 internal constant PRINCIPAL = 60e6;
    uint256 internal constant WETH_ID = 0;
    uint256 internal constant WSTETH_ID = 1;
    uint256 internal constant USDC_ID = 7;
    uint256 internal constant GHO_ID = 13;
    uint192 internal constant WITHDRAW_CAP = 0.037 ether;
    uint256 internal constant WETH_SOLD = 0.034 ether;
    uint256 internal constant GHO_BORROWED = 25 ether;
    uint64 internal constant TRIGGER_HF = 1.2 ether;
    uint64 internal constant TARGET_HF = 1.4 ether;
    uint64 internal constant UNREACHABLE_TARGET_HF = 2 ether;
    uint16 internal constant DISCOUNT_BPS = 200;
    uint256 internal constant SELL_LIMIT = 0.0368 ether;
    bool internal forkEnabled;
    address internal borrower;
    IConditionalOrder.ConditionalOrderParams internal orderParams;
    AaveV4PositionProtector internal protector;

    // The 5 bps premium applies to all 2,010 USDC, including the 10 USDC left after the swap.
    uint256 constant LOAN = 2_010e6;
    uint256 constant SPENT = 2_000e6;
    uint256 constant BORROWED = 2_001_005_000;
    uint256 constant FINAL_DEBT = 9_601_005_002;
    uint64 constant FINAL_HF = 1_637_646_778_860_030_203;
    // The sample trade pays 2,001.005 USDC for WETH worth about 1,702 USDC at the fork block.
    uint16 constant LEVERAGE_BPS = 1_755;
    uint256 constant BORROW_LIMIT = 21_000e6;

    address internal aUsdc;

    function setUp() public {
        uint256 forkBlock = 26_500_000; // Freeze the prices, fees and permissions used below.
        string memory rpc = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc, forkBlock);
        forkEnabled = true;

        borrower = makeAddr("debt-first V4 borrower");
        AavePositionProtectionHandler handler = new AavePositionProtectionHandler();
        orderParams = IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), "");
        protector = new AaveV4PositionProtector(
            handler, REGISTRY, CoWSettlement(address(SETTLEMENT)), LENDER, ROUTER, borrower, GIVER, TAKER
        );
    }

    modifier onFork() {
        vm.skip(!forkEnabled);
        // Open a WETH-backed USDC loan just below the protection trigger.
        _openPosition(0.0706 ether, 92e6);
        deal(address(USDC), address(SETTLEMENT), USDC.balanceOf(address(SETTLEMENT)) + 92e6);
        _;
    }

    modifier leverageFork() {
        vm.skip(!forkEnabled);
        _openPosition(10 ether, 7_600e6);
        aUsdc = IPool(address(LENDER)).getReserveAToken(address(USDC));
        deal(address(USDC), address(protector), 20e6);
        deal(address(WETH), address(protector), 0.1 ether);
        // The solver supplies WETH for this BUY.
        deal(address(WETH), address(SETTLEMENT), WETH.balanceOf(address(SETTLEMENT)) + 2 ether);
        _;
    }

    function _openPosition(uint256 wethSupply, uint256 usdcDebt) internal {
        uint256 wstEthSupply = 0.02 ether;
        IERC20 wstEth = IERC20(SPOKE.getReserve(WSTETH_ID).underlying);
        deal(address(wstEth), borrower, wstEthSupply);
        vm.deal(borrower, wethSupply);
        vm.startPrank(borrower);
        WETH.deposit{value: wethSupply}();
        WETH.approve(address(SPOKE), wethSupply);
        SPOKE.supply(WETH_ID, wethSupply, borrower);
        SPOKE.setUsingAsCollateral(WETH_ID, true, borrower);
        SPOKE.borrow(USDC_ID, usdcDebt, borrower);

        // Give the borrower a second collateral and debt outside the protected pair.
        wstEth.approve(address(SPOKE), wstEthSupply);
        SPOKE.supply(WSTETH_ID, wstEthSupply, borrower);
        SPOKE.setUsingAsCollateral(WSTETH_ID, true, borrower);
        SPOKE.borrow(GHO_ID, GHO_BORROWED, borrower);

        SPOKE.setUserPositionManager(address(GIVER), true);
        SPOKE.setUserPositionManager(address(TAKER), true);
        TAKER.approveWithdraw(address(SPOKE), WETH_ID, address(protector), WITHDRAW_CAP);
        vm.stopPrank();

        _setProtection(TARGET_HF, DISCOUNT_BPS);
    }

    function test_success_signedPairSurvivesReorderingButNotRemoval() external onFork {
        Fill memory fill = _previewFill(SELL_LIMIT);
        vm.prank(borrower);
        _setPair(WETH_ID, GHO_ID, TARGET_HF, DISCOUNT_BPS, 0);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        _settle(fill);

        IAavePositionProtector.ReservePairV4[] memory pairs = new IAavePositionProtector.ReservePairV4[](2);
        pairs[0] = IAavePositionProtector.ReservePairV4(WETH_ID, GHO_ID);
        pairs[1] = IAavePositionProtector.ReservePairV4(WETH_ID, USDC_ID);
        vm.prank(borrower);
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, 0, TARGET_HF, DISCOUNT_BPS, 0);
        address feed = IAaveOracle(SPOKE.ORACLE()).getReserveSource(GHO_ID);
        vm.mockCall(feed, abi.encodeCall(IPriceFeed.latestAnswer, ()), abi.encode(int256(0)));
        vm.expectRevert(abi.encodeWithSelector(IAaveOracle.InvalidPrice.selector, GHO_ID));
        protector.quoteInputs();
        vm.clearMockedCalls();
        IAavePositionProtector.PositionQuoteData[] memory quotes = protector.quoteInputs();
        assertEq(quotes.length, 2);
        assertGt(quotes[0].debtOraclePrice, 0);
        assertGt(quotes[1].position.collateralBalance, 0);
        _settle(fill);
        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
    }

    function test_success_rejectsEmptyOrAmbiguousPairsAndIgnoresRemappedReserve() external onFork {
        ISpoke.Reserve memory gho = SPOKE.getReserve(GHO_ID);
        vm.mockCall(address(SPOKE), abi.encodeCall(ISpoke.getReserve, (USDC_ID)), abi.encode(gho));
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);

        vm.startPrank(borrower);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(
            SPOKE, new IAavePositionProtector.ReservePairV4[](0), TRIGGER_HF, 0, TARGET_HF, DISCOUNT_BPS, 0
        );
        IAavePositionProtector.ReservePairV4[] memory pairs = new IAavePositionProtector.ReservePairV4[](2);
        pairs[0] = IAavePositionProtector.ReservePairV4(WETH_ID, GHO_ID);
        pairs[1] = IAavePositionProtector.ReservePairV4(WETH_ID, USDC_ID);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, 0, TARGET_HF, DISCOUNT_BPS, 0);
        vm.stopPrank();
        (, pairs) = protector.getConfig();
        assertEq(pairs[0].debtReserveId, USDC_ID);
    }

    function test_partialBuyUsesTheSameLoanHintForBothFills() external onFork {
        Fill memory fill = _previewFill(SELL_LIMIT);
        uint256 first = fill.order.buyAmount / 100;
        _settle(fill, first);
        assertEq(SETTLEMENT.filledAmount(fill.uid), first);
        _settle(fill, fill.order.buyAmount - first);
        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
    }

    function test_success_fillRepaysUsdcAndResuppliesUnsoldWeth() external onFork {
        IAavePositionProtector.PositionQuoteData memory quote = protector.quoteInputs()[0];
        assertGt(quote.position.collateralBalance, 0);
        assertEq(address(quote.pair.collateralToken), address(WETH));
        assertEq(address(quote.pair.debtToken), address(USDC));
        assertEq(quote.collateralDecimals, 18);
        assertEq(quote.debtDecimals, 6);
        assertEq(quote.position.allowance, WITHDRAW_CAP);
        (, IAavePositionProtector.ReservePairV4[] memory pairs) = protector.getConfig();
        assertEq(pairs[0].collateralReserveId, WETH_ID);
        assertEq(pairs[0].debtReserveId, USDC_ID);

        uint256 wstEthBefore = SPOKE.getUserSuppliedShares(WSTETH_ID, borrower);
        uint256 ghoBefore = SPOKE.getUserTotalDebt(GHO_ID, borrower);
        uint256 existingWeth = 1 ether;
        deal(address(WETH), address(protector), existingWeth);

        Fill memory fill = _previewFill(SELL_LIMIT);
        _settle(fill);

        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
        assertApproxEqAbs(
            quote.position.collateralBalance - SPOKE.getUserSuppliedAssets(WETH_ID, borrower), WETH_SOLD, 10
        );
        assertApproxEqAbs(quote.position.debt - SPOKE.getUserTotalDebt(USDC_ID, borrower), PRINCIPAL, 1);
        assertEq(SPOKE.getUserSuppliedShares(WSTETH_ID, borrower), wstEthBefore);
        assertEq(SPOKE.getUserTotalDebt(GHO_ID, borrower), ghoBefore);
        assertGe(SPOKE.getUserAccountData(borrower).healthFactor, TARGET_HF);
        assertEq(WETH.balanceOf(address(protector)), existingWeth);
        assertEq(WETH.allowance(address(protector), address(SETTLEMENT.vaultRelayer())), 0);
        assertEq(WETH.allowance(address(protector), address(GIVER)), 0);
        assertEq(USDC.allowance(address(protector), address(LENDER)), 0);

        // The same Protector can switch pairs without changing the borrower's other reserves.
        vm.prank(borrower);
        _setPair(WSTETH_ID, GHO_ID, TARGET_HF, DISCOUNT_BPS, 0);
        quote = protector.quoteInputs()[0];
        assertEq(address(quote.pair.collateralToken), SPOKE.getReserve(WSTETH_ID).underlying);
        assertEq(address(quote.pair.debtToken), SPOKE.getReserve(GHO_ID).underlying);
        (, pairs) = protector.getConfig();
        assertEq(pairs[0].collateralReserveId, WSTETH_ID);
        assertEq(pairs[0].debtReserveId, GHO_ID);
    }

    function test_success_protectsPositionThatStartsBelowLiquidationThreshold() external onFork {
        uint64 target = 1.25 ether;
        _setProtection(target, DISCOUNT_BPS);

        // A lower WETH price takes the health factor below 1.
        IPriceOracle oracle = IPriceOracle(SPOKE.ORACLE());
        uint256 price = oracle.getReservePrice(WETH_ID);
        vm.mockCall(address(oracle), abi.encodeCall(IPriceOracle.getReservePrice, (WETH_ID)), abi.encode(price * 3 / 4));
        assertLt(SPOKE.getUserAccountData(borrower).healthFactor, 1 ether);
        uint256 debtBefore = SPOKE.getUserTotalDebt(USDC_ID, borrower);

        vm.prank(borrower);
        vm.expectRevert(ISpoke.HealthFactorBelowThreshold.selector);
        SPOKE.withdraw(WETH_ID, SELL_LIMIT, borrower);

        // The same withdrawal succeeds through the router because repayment comes first.
        Fill memory fill = _previewFill(SELL_LIMIT);
        _settle(fill);

        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
        assertApproxEqAbs(debtBefore - SPOKE.getUserTotalDebt(USDC_ID, borrower), PRINCIPAL, 1);
        assertGe(SPOKE.getUserAccountData(borrower).healthFactor, target);
    }

    function test_success_unusedDebtApprovalIsRevoked() external onFork {
        Fill memory fill = _previewFill(SELL_LIMIT);
        uint256 debt = SPOKE.getUserTotalDebt(USDC_ID, borrower);
        // Giver checks the debt again at repayment and pulls one unit less than approved.
        bytes[] memory reads = new bytes[](2);
        reads[0] = abi.encode(debt);
        reads[1] = abi.encode(PRINCIPAL - 1);
        vm.mockCalls(address(SPOKE), abi.encodeCall(ISpoke.getUserTotalDebt, (USDC_ID, borrower)), reads);
        vm.expectCall(address(USDC), abi.encodeCall(IERC20.approve, (address(GIVER), 0)));

        _settle(fill);
        vm.clearMockedCalls();

        assertEq(USDC.allowance(address(protector), address(GIVER)), 0);
        assertApproxEqAbs(debt - SPOKE.getUserTotalDebt(USDC_ID, borrower), PRINCIPAL - 1, 1);
    }

    function test_revertWhen_BorrowerOnly_otherAccountRegistersProtection() external onFork {
        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        _setPair(WETH_ID, USDC_ID, TARGET_HF, DISCOUNT_BPS, 0);
    }

    function test_revertWhen_IneligibleHealthFactor_borrowerRepaysAfterQuote() external onFork {
        uint256 repayment = 10e6;
        Fill memory fill = _previewFill(SELL_LIMIT);
        vm.startPrank(borrower);
        USDC.approve(address(SPOKE), repayment);
        SPOKE.repay(USDC_ID, repayment, borrower);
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
        Fill memory fill = _previewFill(SELL_LIMIT);
        vm.prank(borrower);
        _setPair(WETH_ID, USDC_ID, TARGET_HF, DISCOUNT_BPS, fill.order.validTo - 1);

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
        Fill memory fill = _previewFill(SELL_LIMIT);
        vm.prank(borrower);
        TAKER.approveWithdraw(address(SPOKE), WETH_ID, address(protector), SELL_LIMIT - 1);
        vm.expectRevert(IAavePositionProtector.InsufficientCollateralAllowance.selector);
        _settle(fill);

        // Restore the cap, then require the oracle price for the WETH to USDC sale.
        vm.prank(borrower);
        TAKER.approveWithdraw(address(SPOKE), WETH_ID, address(protector), WITHDRAW_CAP);
        _setProtection(TARGET_HF, 0);
        fill.spent = SELL_LIMIT;
        vm.expectPartialRevert(IAavePositionProtector.PriceBelowOracleFloor.selector);
        _settle(fill);
    }

    function test_revertWhen_InsufficientCollateralAllowance_shareRoundingExceedsCap() external onFork {
        // At this block, rounding the withdrawal up to whole shares takes more than the cap.
        Fill memory fill = _previewFill(WITHDRAW_CAP);

        vm.expectRevert(IAavePositionProtector.InsufficientCollateralAllowance.selector);
        _settle(fill);
    }

    function test_success_unsoldCollateralGoesToWalletWhenReserveCannotTakeIt() external onFork {
        uint256 beforeRefund = WETH.balanceOf(borrower);
        uint256 snapshot = vm.snapshotState();
        Fill memory fill = _previewFill(SELL_LIMIT);

        _disableCollateralDeposits();
        _settle(fill);
        assertEq(WETH.balanceOf(borrower) - beforeRefund, SELL_LIMIT - WETH_SOLD);
        assertGe(SPOKE.getUserAccountData(borrower).healthFactor, TARGET_HF);

        // With the cap restored, one wei still cannot buy a supply share.
        assertTrue(vm.revertToState(snapshot));
        _setProtection(TRIGGER_HF + 1, 1000);
        fill = _previewFill(SELL_LIMIT);
        fill.spent = SELL_LIMIT - 1;
        _settle(fill);
        assertEq(WETH.balanceOf(borrower) - beforeRefund, 1);
    }

    function test_revertWhen_managerReportsWrongAmountOrRefundFails() external onFork {
        Fill memory fill = _previewFill(SELL_LIMIT);
        vm.mockCall(
            address(TAKER),
            abi.encodePacked(ITakerPositionManager.withdrawOnBehalfOf.selector),
            abi.encode(0, SELL_LIMIT - 1)
        );

        vm.expectRevert(IAavePositionProtector.UnexpectedTokenMovement.selector);
        _settle(fill);
        vm.clearMockedCalls();

        vm.mockCall(address(GIVER), abi.encodePacked(IGiverPositionManager.supplyOnBehalfOf.selector), abi.encode(0, 0));

        vm.expectRevert(IAavePositionProtector.UnexpectedTokenMovement.selector);
        _settle(fill);
        vm.clearMockedCalls();

        vm.mockCallRevert(
            address(GIVER),
            abi.encodePacked(IGiverPositionManager.supplyOnBehalfOf.selector),
            abi.encodeWithSignature("Error(string)", "unexpected resupply failure")
        );

        vm.expectPartialRevert(AaveV4PositionProtector.ResupplyFailed.selector);
        _settle(fill);
        vm.clearMockedCalls();

        _disableCollateralDeposits();
        vm.mockCall(address(WETH), abi.encodeCall(IERC20.balanceOf, (borrower)), abi.encode(0));

        vm.expectRevert(IAavePositionProtector.UnexpectedTokenMovement.selector);
        _settle(fill);
    }

    function test_revertWhen_TargetHealthFactorMissed_walletRefundLeavesTooLittleCollateral() external onFork {
        _setProtection(UNREACHABLE_TARGET_HF, DISCOUNT_BPS);
        _disableCollateralDeposits();
        uint256 balance = WETH.balanceOf(borrower);
        uint256 debt = SPOKE.getUserTotalDebt(USDC_ID, borrower);
        uint256 supplied = SPOKE.getUserSuppliedAssets(WETH_ID, borrower);

        Fill memory fill = _previewFill(SELL_LIMIT);
        vm.expectPartialRevert(IAavePositionProtector.TargetHealthFactorMissed.selector);
        _settle(fill);
        assertEq(WETH.balanceOf(borrower), balance);
        assertEq(SPOKE.getUserTotalDebt(USDC_ID, borrower), debt);
        assertEq(SPOKE.getUserSuppliedAssets(WETH_ID, borrower), supplied);
    }

    function test_success_quoteRequiresCollateralDebtAndAllowance() external onFork {
        bytes memory status = abi.encodeCall(ISpoke.getUserReserveStatus, (WETH_ID, borrower));
        vm.mockCall(address(SPOKE), status, abi.encode(false, false));
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
        vm.clearMockedCalls();

        vm.mockCall(address(SPOKE), abi.encodeCall(ISpoke.getUserTotalDebt, (USDC_ID, borrower)), abi.encode(0));
        assertEq(protector.quoteInputs()[0].position.debt, 0);
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
        vm.clearMockedCalls();

        vm.prank(borrower);
        TAKER.approveWithdraw(address(SPOKE), WETH_ID, address(protector), 0);
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
    }

    function test_revertWhen_UnsupportedPosition_managerLosesAccess() external onFork {
        address[2] memory managers = [address(GIVER), address(TAKER)];
        for (uint256 i; i < managers.length; ++i) {
            vm.mockCall(
                address(SPOKE), abi.encodeCall(ISpoke.isPositionManager, (borrower, managers[i])), abi.encode(false)
            );
            _assertManagerUnavailable();
            vm.mockCall(
                managers[i], abi.encodeCall(IPositionManagerBase.isSpokeRegistered, (address(SPOKE))), abi.encode(false)
            );
            _assertManagerUnavailable();
        }
    }

    function _assertManagerUnavailable() internal {
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        _setProtection(TARGET_HF, DISCOUNT_BPS);
        vm.clearMockedCalls();
    }

    function test_success_quoteRequiresUsableReserveAndHub() external onFork {
        uint256[2] memory ids = [WETH_ID, USDC_ID];
        for (uint256 i; i < ids.length; ++i) {
            ISpoke.Reserve memory reserve = SPOKE.getReserve(ids[i]);
            bytes memory readReserve = abi.encodeCall(ISpoke.getReserve, (ids[i]));
            reserve.flags = ReserveFlags.wrap(ReserveFlagsMap.PAUSED_MASK);
            vm.mockCall(address(SPOKE), readReserve, abi.encode(reserve));
            assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);

            reserve.flags = ReserveFlags.wrap(ReserveFlagsMap.FROZEN_MASK);
            vm.mockCall(address(SPOKE), readReserve, abi.encode(reserve));
            assertEq(protector.quoteInputs()[0].position.collateralBalance != 0, ids[i] == USDC_ID); // Frozen debt can still be repaid.
            vm.clearMockedCalls();

            IHub hub = IHub(address(reserve.hub));
            bytes memory readConfig = abi.encodeCall(IHub.getSpokeConfig, (reserve.assetId, address(SPOKE)));
            IHub.SpokeConfig memory config = hub.getSpokeConfig(reserve.assetId, address(SPOKE));
            config.active = false;
            vm.mockCall(address(hub), readConfig, abi.encode(config));
            assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
            config.active = true;
            config.halted = true;
            vm.mockCall(address(hub), readConfig, abi.encode(config));
            assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
            vm.clearMockedCalls();
        }
    }

    function test_success_quoteRequiresCollateralSharesAndPositiveSavedFactor() external onFork {
        ISpoke.UserPosition memory position = SPOKE.getUserPosition(WETH_ID, borrower);
        bytes memory readPosition = abi.encodeCall(ISpoke.getUserPosition, (WETH_ID, borrower));
        // Use a different key so that zeroing the saved factor leaves the current reserve factor intact.
        position.dynamicConfigKey = SPOKE.getReserve(WETH_ID).dynamicConfigKey + 1;
        vm.mockCall(address(SPOKE), readPosition, abi.encode(position));
        vm.mockCall(
            address(SPOKE),
            abi.encodeCall(ISpoke.getDynamicReserveConfig, (WETH_ID, position.dynamicConfigKey)),
            abi.encode(ISpoke.DynamicReserveConfig(0, 0, 0))
        );
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);

        vm.clearMockedCalls();
        position.suppliedShares = 0;
        vm.mockCall(address(SPOKE), readPosition, abi.encode(position));
        assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
    }

    function test_revertWhen_InvalidOraclePrice_eitherTokenHasNoPrice() external onFork {
        Fill memory fill = _previewFill(SELL_LIMIT);
        // Keep Aave's account-health calculation independent of the two Protector price reads.
        ISpoke.UserAccountData memory account = SPOKE.getUserAccountData(borrower);
        uint256[2] memory ids = [WETH_ID, USDC_ID];
        for (uint256 i; i < ids.length; ++i) {
            vm.mockCall(address(SPOKE), abi.encodeCall(ISpoke.getUserAccountData, (borrower)), abi.encode(account));
            vm.mockCall(SPOKE.ORACLE(), abi.encodeCall(IPriceOracle.getReservePrice, (ids[i])), abi.encode(0));
            assertEq(protector.quoteInputs()[0].position.collateralBalance, 0);
            vm.expectRevert(IAavePositionProtector.InvalidOraclePrice.selector);
            _settle(fill);
            vm.clearMockedCalls();
        }
    }

    function _disableCollateralDeposits() internal {
        ISpoke.Reserve memory reserve = SPOKE.getReserve(WETH_ID);
        IHub hub = IHub(address(reserve.hub));
        IHub.SpokeConfig memory config = hub.getSpokeConfig(reserve.assetId, address(SPOKE));
        config.addCap = 0;
        // Grant only this fixture's config update. The Hub enforces the real cap during settlement.
        vm.mockCall(
            IAccessManaged(address(hub)).authority(),
            abi.encodeWithSignature(
                "canCall(address,address,bytes4)", address(this), address(hub), IHub.updateSpokeConfig.selector
            ),
            abi.encode(true, uint32(0))
        );
        hub.updateSpokeConfig(reserve.assetId, address(SPOKE), config);
        vm.clearMockedCalls();
        assertEq(hub.getSpokeConfig(reserve.assetId, address(SPOKE)).addCap, 0);
    }

    function _setProtection(uint64 targetHF, uint16 maxOraclePriceDiscountBps) internal {
        vm.prank(borrower);
        _setPair(WETH_ID, USDC_ID, targetHF, maxOraclePriceDiscountBps, 0);
    }

    /// @dev Register one pair as the current caller.
    function _setPair(uint256 collateral, uint256 debt, uint64 target, uint16 discount, uint32 expiry) internal {
        IAavePositionProtector.ReservePairV4[] memory pairs = new IAavePositionProtector.ReservePairV4[](1);
        pairs[0] = IAavePositionProtector.ReservePairV4(collateral, debt);
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, 0, target, discount, expiry);
    }

    function _settle(Fill memory fill) internal {
        _settle(fill, fill.order.buyAmount);
    }

    function _settle(Fill memory fill, uint256 executedAmount) internal {
        IERC20[] memory tokens = new IERC20[](2);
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
        loans[0] = Loan.Data(fill.principal, address(protector), address(LENDER), address(USDC));

        vm.prank(SOLVER);
        ROUTER.flashLoanAndSettle(loans, settlement);
    }

    function _previewFill(uint256 sellLimit) internal view returns (Fill memory fill) {
        uint256 premium = PRINCIPAL * LENDER.FLASHLOAN_PREMIUM_TOTAL() / 10_000;
        bytes memory input = abi.encode(
            AavePositionProtectionHandler.Quote(
                WETH, USDC, sellLimit, PRINCIPAL + premium, keccak256("fork quote"), uint32(block.timestamp + 5 minutes)
            )
        );
        return _quote(input, PRINCIPAL, WETH_SOLD);
    }

    function _quote(bytes memory input, uint256 principal, uint256 spent) internal view returns (Fill memory fill) {
        (fill.order, fill.signature) =
            REGISTRY.getTradeableOrderWithSignature(address(protector), orderParams, input, new bytes32[](0));
        fill.uid = new bytes(56);
        GPv2Order.packOrderUidParams(
            fill.uid, GPv2Order.hash(fill.order, SETTLEMENT.domainSeparator()), address(protector), fill.order.validTo
        );
        fill.spent = spent;
        fill.principal = principal;
    }

    function test_leverage_managers() external leverageFork {
        address caller = address(protector);
        bytes32 unrelatedBefore = _unrelatedState();
        uint256 sharesBefore = SPOKE.getUserSuppliedShares(WETH_ID, borrower);
        uint256 debtBefore = _usdcDebt();
        vm.startPrank(caller);
        WETH.approve(address(GIVER), 0.1 ether);
        (uint256 added,) = GIVER.supplyOnBehalfOf(address(SPOKE), WETH_ID, 0.1 ether, borrower);
        assertGt(added, 0);
        assertEq(SPOKE.getUserSuppliedShares(WETH_ID, borrower), sharesBefore + added);
        assertEq(WETH.balanceOf(caller), 0);
        vm.expectRevert(abi.encodeWithSelector(ITakerPositionManager.InsufficientBorrowAllowance.selector, 0, BORROWED));
        TAKER.borrowOnBehalfOf(address(SPOKE), USDC_ID, BORROWED, borrower);
        vm.stopPrank();

        _approveBorrow(BORROW_LIMIT);
        vm.prank(caller);
        TAKER.borrowOnBehalfOf(address(SPOKE), USDC_ID, BORROWED, borrower);
        assertEq(USDC.balanceOf(caller), 20e6 + BORROWED);
        assertEq(WETH.allowance(caller, address(GIVER)), 0);
        assertEq(_usdcDebt() - debtBefore, BORROWED + 1);
        assertEq(BORROW_LIMIT - _borrowAllowance(), _usdcDebt() - debtBefore);
        assertEq(_unrelatedState(), unrelatedBefore);
    }

    function test_leverage_requiresFiniteConsentAboveTarget() external leverageFork {
        (, IAavePositionProtector.ReservePairV4[] memory pairs) = protector.getConfig();
        uint32 expiry = uint32(block.timestamp + 1);
        vm.startPrank(borrower);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, 5 ether, TARGET_HF, DISCOUNT_BPS, expiry);
        TAKER.approveBorrow(address(SPOKE), USDC_ID, address(protector), BORROW_LIMIT);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, 5 ether, TARGET_HF, DISCOUNT_BPS, 0);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, TARGET_HF, TARGET_HF, DISCOUNT_BPS, expiry);
        vm.stopPrank();
        assertEq(_leverageTrigger(), 0);
    }

    function test_leverage_skipsZeroRateQuote() external leverageFork {
        AavePositionProtectionHandler handler = AavePositionProtectionHandler(address(orderParams.handler));
        vm.expectCall(address(protector), abi.encodeCall(protector.quoteInputs, ()), 0);
        assertEq(handler.collateralForTarget(address(protector), 0), 0);
    }

    function test_leverage_skipsSecondCheckInsideBand() external leverageFork {
        _authorize(5 ether, 2 ether, BORROW_LIMIT);
        AavePositionProtectionHandler handler = AavePositionProtectionHandler(address(orderParams.handler));
        vm.expectCall(address(protector), abi.encodeWithSelector(protector.leveragePosition.selector), 0);
        assertEq(handler.collateralForTarget(address(protector), SPENT), 0);
    }

    function test_leverage_measuresSupplyOnce() external leverageFork {
        Fill memory fill = _standardBuy();
        vm.expectCall(address(SPOKE), abi.encodeCall(ISpoke.getUserSuppliedAssets, (WETH_ID, borrower)), 2);
        _settle(fill);
    }

    function test_leverage_healthFactorBand() external leverageFork {
        _authorize(5 ether, 2 ether, BORROW_LIMIT);
        {
            (,, uint64 low, uint64 high, uint64 target,) = protector.config();
            assertEq(low, TRIGGER_HF);
            assertEq(high, 5 ether);
            assertEq(target, 2 ether);
        }
        AavePositionProtectionHandler handler = AavePositionProtectionHandler(address(orderParams.handler));
        assertEq(handler.collateralForTarget(address(protector), SPENT), 0);

        vm.startPrank(borrower);
        SPOKE.borrow(USDC_ID, 4_400e6, borrower);
        TAKER.approveWithdraw(address(SPOKE), WETH_ID, address(protector), 5 ether);
        vm.stopPrank();
        assertLt(_hf(), TRIGGER_HF);
        uint256 wethToSell = handler.collateralForTarget(address(protector), SPENT);
        // Allow one debt share and 1 bp of WETH for rounding.
        ISpoke.Reserve memory reserve = SPOKE.getReserve(USDC_ID);
        uint256 principal = wethToSell * SPENT / 1 ether + 1 + reserve.hub.previewRestoreByShares(reserve.assetId, 1);
        uint256 repay = principal + _premium(principal);
        uint256 sellLimit = wethToSell + wethToSell / 10_000;
        deal(address(USDC), address(SETTLEMENT), USDC.balanceOf(address(SETTLEMENT)) + repay);
        bytes memory input = abi.encode(
            AavePositionProtectionHandler.Quote(
                WETH, USDC, sellLimit, repay, keccak256("fork quote"), uint32(block.timestamp + 1)
            )
        );
        _settle(_quote(input, principal, wethToSell));
        assertApproxEqAbs(_hf(), 2 ether, 1e10);
        assertEq(_borrowAllowance(), BORROW_LIMIT);

        _addCollateral(WETH_ID, 10 ether);
        assertGt(_hf(), 5 ether);
        assertEq(handler.collateralForTarget(address(protector), 0), 0);
        uint256 wethToBuy = handler.collateralForTarget(address(protector), BORROWED + 1);
        deal(address(WETH), address(SETTLEMENT), WETH.balanceOf(address(SETTLEMENT)) + wethToBuy);
        _settleBuy(_buyWeth(LOAN * wethToBuy / 1 ether, SPENT * wethToBuy / 1 ether, wethToBuy));
        assertEq(handler.collateralForTarget(address(protector), BORROWED), 0);
        assertApproxEqAbs(_hf(), 2 ether, 1e10);
    }

    function test_leverage_fullBuyAtTriggerDebtAndTarget() external leverageFork {
        assertEq(LENDER.FLASHLOAN_PREMIUM_TOTAL(), 5);
        assertEq(_premium(LOAN), 1_005_000);
        assertEq(SPENT + _premium(LOAN), BORROWED);
        assertEq(_usdcDebt(), 7_600_000_001);
        _authorize(uint64(_hf()), FINAL_HF, BORROWED + 1);
        Fill memory fill = _buyWeth(LOAN, SPENT, 1 ether);
        assertEq(_settleBuy(fill), BORROWED + 1);
        assertEq(_borrowAllowance(), 0);
        assertEq(_usdcDebt(), FINAL_DEBT);
        assertEq(_hf(), FINAL_HF);
        assertEq(SPOKE.getUserSuppliedAssets(WETH_ID, borrower), 11 ether - 2);
    }

    function testFuzz_leverage_betterPrice(uint32 improvement, bool roundUp) external leverageFork {
        uint256 principal = roundUp ? LOAN + 1 : LOAN;
        assertEq(_premium(principal), roundUp ? 1_005_001 : 1_005_000);
        _authorize(1.5 ether, TARGET_HF, BORROW_LIMIT);
        Fill memory fill = _buyWeth(principal, SPENT, 1 ether);
        uint256 snapshot = vm.snapshotState();
        uint256 regular = _settleBuy(fill);
        assertTrue(vm.revertToState(snapshot));
        fill.spent -= bound(improvement, 2, 50e6);
        assertLt(_settleBuy(fill), regular);
    }

    function test_leverage_protectionOnlyAndRevocation() external leverageFork {
        _setProtection(TARGET_HF, LEVERAGE_BPS);
        uint256 snapshot = vm.snapshotState();
        Fill memory fill = _standardBuy();
        assertTrue(vm.revertToState(snapshot));
        assertTrue(protector.isProtectionActive());
        _reject(fill, IAavePositionProtector.InvalidConfig.selector);
        _approveBorrow(BORROW_LIMIT);
        _reject(fill, IAavePositionProtector.InvalidConfig.selector);

        fill = _standardBuy();
        _approveBorrow(0);
        _reject(fill, IAavePositionProtector.InvalidConfig.selector);
    }

    function test_leverage_protectionChanges() external leverageFork {
        Fill memory fill = _standardBuy();
        _setProtection(TARGET_HF, LEVERAGE_BPS);
        _reject(fill, IAavePositionProtector.InvalidConfig.selector);

        fill = _standardBuy();
        vm.prank(borrower);
        protector.cancel();
        _reject(fill, IAavePositionProtector.InvalidConfig.selector);

        assertEq(_leverageTrigger(), 0);
        _setProtection(TARGET_HF, LEVERAGE_BPS);
        _reject(fill, IAavePositionProtector.InvalidConfig.selector);
    }

    function test_leverage_reusesFiniteAllowanceForNewOrders() external leverageFork {
        Fill memory fill = _standardBuy();
        _approveBorrow(type(uint256).max);
        _reject(fill, IAavePositionProtector.InvalidConfig.selector);
        _approveBorrow(BORROWED);
        _reject(fill, IAavePositionProtector.UnexpectedTokenMovement.selector);
        _approveBorrow(BORROW_LIMIT);
        _settleBuy(fill);
        assertGt(_borrowAllowance(), BORROWED);
        assertGt(_hf(), 1.5 ether);
        assertEq(_leverageTrigger(), 1.5 ether);
        _reject(fill, bytes("Settlement reverted"));
        _settleBuy(_buyWeth(LOAN + 1, SPENT, 1 ether));
    }

    function test_leverage_expiry() external leverageFork {
        Fill memory fill = _standardBuy();
        vm.warp(fill.order.validTo);
        // Keep the order live for one second past the original consent.
        uint256 snapshot = vm.snapshotState();
        _authorize(1.5 ether, TARGET_HF, BORROW_LIMIT);
        Fill memory live = _buyWeth(LOAN, SPENT, 1 ether);
        assertTrue(vm.revertToState(snapshot));
        assertGt(live.order.validTo, block.timestamp);
        assertFalse(protector.isProtectionActive());
        _reject(live, IAavePositionProtector.InvalidConfig.selector);
    }

    function test_leverage_missedTrigger() external leverageFork {
        uint64 trigger = uint64(_hf() + 1);
        _authorize(trigger, TARGET_HF, BORROW_LIMIT);
        uint256 snapshot = vm.snapshotState();
        _addCollateral(WETH_ID, 0.1 ether);
        Fill memory fill = _buyWeth(LOAN, SPENT, 1 ether);
        assertTrue(vm.revertToState(snapshot));
        assertEq(_hf() + 1, trigger);
        _reject(fill, abi.encodeWithSelector(IAavePositionProtector.IneligibleHealthFactor.selector, _hf()));
    }

    function test_leverage_priceIncludesPremium() external leverageFork {
        Fill memory fill = _standardBuy();
        IPriceOracle oracle = IPriceOracle(SPOKE.ORACLE());
        uint256 maxCost =
            oracle.getReservePrice(WETH_ID) * (10_000 + LEVERAGE_BPS) * 1e6 / (oracle.getReservePrice(USDC_ID) * 10_000);
        fill.spent = maxCost - _premium(LOAN) + 1;
        _reject(fill, AaveV4PositionProtector.PriceExceeded.selector);
        fill.spent -= 1;
        _settleBuy(fill);
    }

    function test_leverage_limitsByOne() external leverageFork {
        // The rounded debt increase is one unit higher than the amount borrowed.
        _authorize(1.5 ether, TARGET_HF, BORROWED);
        _approveBorrow(BORROW_LIMIT);
        _reject(_buyWeth(LOAN, SPENT, 1 ether), AaveV4PositionProtector.DebtExceeded.selector);

        _authorize(1.8 ether, FINAL_HF + 1, BORROW_LIMIT);
        _reject(
            _buyWeth(LOAN, SPENT, 1 ether),
            abi.encodeWithSelector(IAavePositionProtector.TargetHealthFactorMissed.selector, FINAL_HF)
        );
    }

    function test_leverage_eligibility() external leverageFork {
        Fill memory fill = _standardBuy();
        ISpoke.Reserve memory reserve = SPOKE.getReserve(USDC_ID);
        reserve.flags = ReserveFlags.wrap(ReserveFlags.unwrap(reserve.flags) & ~ReserveFlagsMap.BORROWABLE_MASK);
        vm.mockCall(address(SPOKE), abi.encodeCall(ISpoke.getReserve, (USDC_ID)), abi.encode(reserve));
        _reject(fill, IAavePositionProtector.UnsupportedPosition.selector);
        vm.clearMockedCalls();

        uint256 snapshot = vm.snapshotState();
        _addCollateral(WSTETH_ID, 10 ether);
        vm.prank(borrower);
        SPOKE.setUsingAsCollateral(WETH_ID, false, borrower);
        assertGt(_hf(), _leverageTrigger());
        _reject(fill, IAavePositionProtector.UnsupportedPosition.selector);
        assertTrue(vm.revertToState(snapshot));

        uint256 debt = _usdcDebt();
        deal(address(USDC), borrower, debt);
        vm.startPrank(borrower);
        USDC.approve(address(SPOKE), debt);
        SPOKE.repay(USDC_ID, debt, borrower);
        vm.stopPrank();
        assertEq(_usdcDebt(), 0);
        _reject(fill, IAavePositionProtector.UnsupportedPosition.selector);
    }

    function _addCollateral(uint256 id, uint256 amount) internal {
        IERC20 token = IERC20(SPOKE.getReserve(id).underlying);
        deal(address(token), borrower, amount);
        vm.startPrank(borrower);
        token.approve(address(SPOKE), amount);
        SPOKE.supply(id, amount, borrower);
        vm.stopPrank();
    }

    function _approveBorrow(uint256 amount) internal {
        vm.prank(borrower);
        TAKER.approveBorrow(address(SPOKE), USDC_ID, address(protector), amount);
    }

    function _authorize(uint64 trigger, uint64 target, uint256 allowance) internal {
        _approveBorrow(allowance);
        (, IAavePositionProtector.ReservePairV4[] memory pairs) = protector.getConfig();
        vm.prank(borrower);
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, trigger, target, LEVERAGE_BPS, uint32(block.timestamp + 1));
    }

    function _leverageTrigger() internal view returns (uint64 trigger) {
        (,,, trigger,,) = protector.config();
    }

    function _standardBuy() internal returns (Fill memory) {
        _authorize(1.5 ether, TARGET_HF, BORROW_LIMIT);
        return _buyWeth(LOAN, SPENT, 1 ether);
    }

    function _buyWeth(uint256 loan, uint256 spent, uint256 weth) internal view returns (Fill memory) {
        bytes memory input = abi.encode(
            AavePositionProtectionHandler.Quote(
                USDC, WETH, loan, weth, keccak256("fork quote"), uint32(block.timestamp + 1)
            )
        );
        return _quote(input, loan, spent);
    }

    function _premium(uint256 principal) internal view returns (uint256) {
        return (principal * LENDER.FLASHLOAN_PREMIUM_TOTAL() + 9_999) / 10_000;
    }

    function _usdcDebt() internal view returns (uint256) {
        return SPOKE.getUserTotalDebt(USDC_ID, borrower);
    }

    function _borrowAllowance() internal view returns (uint256) {
        return TAKER.borrowAllowance(address(SPOKE), USDC_ID, borrower, address(protector));
    }

    function _hf() internal view returns (uint256) {
        return SPOKE.getUserAccountData(borrower).healthFactor;
    }

    function _unrelatedState() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                SPOKE.getUserSuppliedShares(WSTETH_ID, borrower),
                SPOKE.getUserPosition(GHO_ID, borrower).drawnShares,
                USDC.balanceOf(borrower),
                WETH.balanceOf(borrower),
                TAKER.withdrawAllowance(address(SPOKE), WETH_ID, borrower, address(protector))
            )
        );
    }

    function _checkBalancesAndApprovals() internal view {
        address owner = address(protector);
        assertEq(USDC.balanceOf(owner), 20e6);
        assertEq(WETH.balanceOf(owner), 0.1 ether);
        assertEq(USDC.allowance(owner, address(LENDER)), 0);
        assertEq(USDC.allowance(owner, address(GIVER)), 0);
        assertEq(WETH.allowance(owner, address(SETTLEMENT.vaultRelayer())), 0);
        assertEq(USDC.allowance(owner, address(SETTLEMENT.vaultRelayer())), 0);
        assertEq(WETH.allowance(owner, address(GIVER)), 0);
        assertEq(WETH.allowance(address(GIVER), address(SPOKE)), 0);
    }

    function _settleBuy(Fill memory fill) internal returns (uint256 increase) {
        assertEq(fill.order.receiver, address(protector));
        assertEq(address(fill.order.sellToken), address(USDC));
        assertEq(address(fill.order.buyToken), address(WETH));
        assertFalse(fill.order.partiallyFillable);
        assertEq(fill.order.kind, GPv2Order.KIND_BUY);
        assertEq(fill.order.feeAmount, 0);
        uint256 debtBefore = _usdcDebt();
        uint256 allowanceBefore = _borrowAllowance();
        uint256 wethBefore = SPOKE.getUserSuppliedAssets(WETH_ID, borrower);
        uint256 poolBefore = USDC.balanceOf(aUsdc);
        uint256 settlementBefore = USDC.balanceOf(address(SETTLEMENT));
        bytes32 unrelatedBefore = _unrelatedState();

        uint256 premium = _premium(fill.principal);
        uint256 borrowed = fill.spent + premium;
        uint256 repayment = fill.principal + premium;
        vm.expectCall(
            address(TAKER),
            abi.encodeCall(ITakerPositionManager.borrowOnBehalfOf, (address(SPOKE), USDC_ID, borrowed, borrower)),
            1
        );
        vm.expectCall(address(USDC), abi.encodeCall(IERC20.transferFrom, (address(protector), aUsdc, repayment)));
        _settle(fill);

        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
        assertEq(USDC.balanceOf(address(SETTLEMENT)) - settlementBefore, fill.spent);
        assertEq(USDC.balanceOf(aUsdc) - poolBefore, premium);
        assertApproxEqAbs(SPOKE.getUserSuppliedAssets(WETH_ID, borrower) - wethBefore, fill.order.buyAmount, 2);
        increase = _usdcDebt() - debtBefore;
        assertApproxEqAbs(increase, borrowed, 1);
        assertEq(allowanceBefore - _borrowAllowance(), increase);
        assertEq(_unrelatedState(), unrelatedBefore);
        assertGt(_leverageTrigger(), 0);
        assertTrue(protector.isProtectionActive());
        assertTrue(REGISTRY.singleOrders(address(protector), REGISTRY.hash(orderParams)));
        _checkBalancesAndApprovals();
    }

    function _positionSnapshot(bytes memory uid) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                SPOKE.getUserPosition(WETH_ID, borrower),
                SPOKE.getUserPosition(USDC_ID, borrower),
                _unrelatedState(),
                _borrowAllowance(),
                _leverageTrigger(),
                SETTLEMENT.filledAmount(uid),
                USDC.balanceOf(aUsdc),
                WETH.balanceOf(address(SETTLEMENT)),
                USDC.balanceOf(address(SETTLEMENT))
            )
        );
    }

    function _reject(Fill memory fill, bytes4 reason) internal {
        _reject(fill, abi.encodePacked(reason));
    }

    function _reject(Fill memory fill, bytes memory reason) internal {
        bytes32 beforeAttempt = _positionSnapshot(fill.uid);
        vm.expectRevert(reason);
        _settle(fill);
        assertEq(_positionSnapshot(fill.uid), beforeAttempt);
        _checkBalancesAndApprovals();
    }
}

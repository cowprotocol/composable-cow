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

/// @dev Set ETH_RPC_URL to an Ethereum archive endpoint to run the fork suite.
contract AaveV4PositionProtectorForkTest is Test {
    struct Fill {
        /// @notice Full BUY order returned by the registered handler.
        GPv2Order.Data order;
        /// @notice ERC-1271 signature payload for the Protector and this order.
        bytes signature;
        /// @notice CoW order UID used to verify the fill in Settlement.
        bytes uid;
        uint256 spent; // WETH sold by the solver.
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
    bool internal partiallyFillable = true;

    modifier onFork() {
        vm.skip(!forkEnabled);
        _;
    }

    function setUp() public {
        uint256 forkBlock = 26_500_000; // Freeze the prices, fees and permissions used below.
        uint256 wethSupply = 0.0706 ether;
        uint256 usdcDebt = 92e6;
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

        // Open a WETH-backed USDC loan just below the protection trigger.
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

        // Pre-fund Settlement with USDC for the largest fill in this suite.
        deal(address(USDC), address(SETTLEMENT), USDC.balanceOf(address(SETTLEMENT)) + usdcDebt);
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
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, TARGET_HF, DISCOUNT_BPS, 0);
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
            SPOKE, new IAavePositionProtector.ReservePairV4[](0), TRIGGER_HF, TARGET_HF, DISCOUNT_BPS, 0
        );
        IAavePositionProtector.ReservePairV4[] memory pairs = new IAavePositionProtector.ReservePairV4[](2);
        pairs[0] = IAavePositionProtector.ReservePairV4(WETH_ID, GHO_ID);
        pairs[1] = IAavePositionProtector.ReservePairV4(WETH_ID, USDC_ID);
        vm.expectRevert(IAavePositionProtector.InvalidConfig.selector);
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, TARGET_HF, DISCOUNT_BPS, 0);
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

        partiallyFillable = false;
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
        protector.setProtection(SPOKE, pairs, TRIGGER_HF, target, discount, expiry);
    }

    function _settle(Fill memory fill) internal {
        _settle(fill, fill.order.buyAmount);
    }

    function _settle(Fill memory fill, uint256 executedAmount) internal {
        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = WETH;
        tokens[1] = USDC;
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
        loans[0] = Loan.Data(PRINCIPAL, address(protector), address(LENDER), address(USDC));

        vm.prank(SOLVER);
        ROUTER.flashLoanAndSettle(loans, settlement);
    }

    function _previewFill(uint256 sellLimit) internal view returns (Fill memory fill) {
        uint256 premium = PRINCIPAL * LENDER.FLASHLOAN_PREMIUM_TOTAL() / 10_000;
        uint32 validTo = uint32(block.timestamp + 5 minutes);
        bytes memory input = abi.encode(
            AavePositionProtectionHandler.Quote(
                WETH, USDC, sellLimit, PRINCIPAL + premium, keccak256("fork quote"), validTo, partiallyFillable
            )
        );
        (fill.order, fill.signature) =
            REGISTRY.getTradeableOrderWithSignature(address(protector), orderParams, input, new bytes32[](0));
        fill.uid = new bytes(56);
        GPv2Order.packOrderUidParams(
            fill.uid, GPv2Order.hash(fill.order, SETTLEMENT.domainSeparator()), address(protector), fill.order.validTo
        );
        fill.spent = WETH_SOLD;
    }
}

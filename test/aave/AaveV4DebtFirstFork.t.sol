// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Test} from "aave-v4/lib/forge-std/src/Test.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {ISpoke} from "aave-v4/src/spoke/interfaces/ISpoke.sol";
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
import {Loan, IBorrower, IERC20 as LoanToken} from "../../lib/flash-loan-router/src/library/Loan.sol";
import {IFlashLoanRouter} from "../../lib/flash-loan-router/src/interface/IFlashLoanRouter.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";
import {AaveV4PositionProtector} from "../../src/aave/AaveV4PositionProtector.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {IWETH} from "../helpers/IWETH.sol";
import {GPv2TradeEncoder} from "../vendored/GPv2TradeEncoder.sol";

interface IForkManagedHub {
    function authority() external view returns (address);
}

/// @dev Set AAVE_V4_FORK_RPC to an Ethereum archive endpoint to run the fork suite.
contract AaveV4DebtFirstForkTest is Test {
    struct Fill {
        /// @notice Full BUY order returned by the registered handler.
        GPv2Order.Data order;
        /// @notice ERC-1271 signature payload for the Protector and this order.
        bytes signature;
        /// @notice CoW order UID used to verify the fill in Settlement.
        bytes uid;
    }

    struct PortfolioFillParams {
        /// @notice Required whole-position health factor after settlement, scaled by 1e18.
        uint64 target;
        /// @notice Largest permitted collateral debit, in WETH wei.
        uint192 collateralCap;
        /// @notice USDC base units the router borrows to repay the selected debt.
        uint256 principal;
        /// @notice WETH wei sold by the solver in this fill.
        uint256 spent;
    }

    ISpoke internal constant SPOKE = ISpoke(0x94e7A5dCbE816e498b89aB752661904E2F56c485);
    IGiverPositionManager internal constant GIVER = IGiverPositionManager(0x17A54b8d6D9C68e7fa1C7112AC998EA1BA51d11e);
    ITakerPositionManager internal constant TAKER = ITakerPositionManager(0x6c044c0D3801499bCAbfAd458B70880bc518e9F7);
    IPool internal constant LENDER = IPool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    GPv2Settlement internal constant SETTLEMENT = GPv2Settlement(payable(0x9008D19f58AAbD9eD0D60971565AA8510560ab41));
    IFlashLoanRouter internal constant ROUTER = IFlashLoanRouter(0x9da8B48441583a2b93e2eF8213aAD0EC0b392C69);
    ComposableCoW internal constant REGISTRY = ComposableCoW(0xfdaFc9d1902f4e0b84f65F49f244b32b31013b74);
    IWETH internal constant WETH = IWETH(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    IERC20 internal constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    address internal constant SOLVER = 0x95480d3f27658E73b2785D30beb0c847D78294c7;
    uint256 internal constant PRINCIPAL = 60e6;
    uint256 internal constant BUY = 60_030_000;
    uint256 internal constant SELL_LIMIT = 0.0368 ether;
    bytes internal preSettlementCall;
    bool internal forkEnabled;
    address internal borrower;
    AavePositionProtection internal handler;
    AaveV4PositionProtector internal protector;

    modifier onFork() {
        vm.skip(!forkEnabled);
        _;
    }

    function setUp() public {
        string memory rpc = vm.envOr("AAVE_V4_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc, 26_499_241);
        forkEnabled = true;

        assertTrue(ROUTER.settlementAuthentication().isSolver(SOLVER));
        assertEq(SPOKE.getReserve(0).underlying, address(WETH));
        assertEq(SPOKE.getReserve(7).underlying, address(USDC));
        assertEq(LENDER.FLASHLOAN_PREMIUM_TOTAL(), 5);

        borrower = makeAddr("debt-first V4 borrower");
        handler = new AavePositionProtection();
        protector = new AaveV4PositionProtector(handler, REGISTRY, SETTLEMENT, LENDER, ROUTER, borrower, GIVER, TAKER);

        // Open a WETH-backed USDC loan just below the protection trigger.
        vm.deal(borrower, 0.0706 ether);
        vm.startPrank(borrower);
        WETH.deposit{value: 0.0706 ether}();
        WETH.approve(address(SPOKE), 0.0706 ether);
        SPOKE.supply(0, 0.0706 ether, borrower);
        SPOKE.setUsingAsCollateral(0, true, borrower);
        SPOKE.borrow(7, 92e6, borrower);

        SPOKE.setUserPositionManager(address(GIVER), true);
        SPOKE.setUserPositionManager(address(TAKER), true);
        TAKER.approveWithdraw(address(SPOKE), 0, address(protector), 0.037 ether);
        vm.stopPrank();

        // Only the solver's buy-side liquidity is supplied by the fixture.
        deal(address(USDC), address(SETTLEMENT), USDC.balanceOf(address(SETTLEMENT)) + 61e6);
    }

    function test_success_savedOrderCanFillOnceAfterReactivation() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory saved = _previewFill();
        vm.prank(borrower);
        protector.cancel();

        vm.expectRevert(IAavePositionProtector.InvalidRule.selector);

        _settle(saved, PRINCIPAL, 0.034 ether, true);

        _registerProtection(1.5 ether, 200);

        _settle(saved, PRINCIPAL, 0.034 ether, true);

        assertEq(SETTLEMENT.filledAmount(saved.uid), BUY);
        assertTrue(protector.quoteInputs().active);

        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);

        _settle(saved, PRINCIPAL, 0.034 ether, true);
    }

    function test_revertWhen_InsufficientCollateralAllowance_permissionReducedBeforeReactivation() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory saved = _previewFill();
        vm.startPrank(borrower);
        protector.cancel();
        TAKER.approveWithdraw(address(SPOKE), 0, address(protector), SELL_LIMIT - 1);
        protector.registerProtection(SPOKE, 0, 7, 1.1 ether, 1.5 ether, 200, 0);
        vm.stopPrank();

        vm.expectRevert(IAavePositionProtector.InsufficientCollateralAllowance.selector);

        _settle(saved, PRINCIPAL, 0.034 ether, true);

        assertEq(SETTLEMENT.filledAmount(saved.uid), 0);
        assertTrue(protector.quoteInputs().active);
    }

    function test_success_onlyAuthorizedOrderIsEligibleDuringSettlement() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory fill = _previewFill();
        preSettlementCall = abi.encodeCall(this.checkEligibilityDuringSettlement, (fill.signature));

        _settle(fill, PRINCIPAL, 0.034 ether, true);

        assertEq(SETTLEMENT.filledAmount(fill.uid), BUY);
    }

    function test_success_priceImprovementResuppliesUnsoldCollateral() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory fill = _previewFill();
        uint256 collateral = SPOKE.getUserSuppliedAssets(0, borrower);
        uint256 debt = SPOKE.getUserTotalDebt(7, borrower);
        assertEq(SETTLEMENT.filledAmount(fill.uid), 0);
        assertEq(WETH.balanceOf(address(protector)), 0);
        assertEq(WETH.allowance(address(protector), address(SETTLEMENT.vaultRelayer())), 0);

        _settle(fill, PRINCIPAL, 0.034 ether, true);

        assertEq(SETTLEMENT.filledAmount(fill.uid), BUY);
        assertTrue(REGISTRY.singleOrders(address(protector), REGISTRY.hash(_orderParams())));
        assertLt(SPOKE.getUserTotalDebt(7, borrower), debt);
        assertGe(SPOKE.getUserAccountData(borrower).healthFactor, 1.5 ether);
        // Share conversion can round a withdrawal and re-supply by a few wei.
        assertApproxEqAbs(collateral - SPOKE.getUserSuppliedAssets(0, borrower), 0.034 ether, 10);
        _assertBalancesAndAllowances(0);

        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);

        _settle(fill, PRINCIPAL, 0.034 ether, true);
    }

    function test_success_refundsOneWeiToWalletWhenItCannotBuyAShare() external onFork {
        _registerProtection(1.11 ether, 1000);
        ISpoke.Reserve memory reserve = SPOKE.getReserve(0);
        assertEq(reserve.hub.previewAddByAssets(reserve.assetId, 1), 0);
        uint256 beforeRefund = WETH.balanceOf(borrower);

        _settle(_previewFill(), PRINCIPAL, SELL_LIMIT - 1, true);

        assertEq(WETH.balanceOf(borrower), beforeRefund + 1);
        _assertBalancesAndAllowances(0);
    }

    function test_success_refundsWalletWhenDepositCapIsZero() external onFork {
        _registerProtection(1.5 ether, 200);
        _disableCollateralDeposits();
        assertTrue(protector.quoteInputs().canQuote);
        assertTrue(protector.quoteInputs().isTriggered);
        Fill memory fill = _previewFill();
        uint256 debt = SPOKE.getUserTotalDebt(7, borrower);
        uint256 balance = WETH.balanceOf(borrower);

        _settle(fill, PRINCIPAL, 0.034 ether, true);

        assertEq(WETH.balanceOf(borrower) - balance, SELL_LIMIT - 0.034 ether);
        assertEq(SETTLEMENT.filledAmount(fill.uid), BUY);
        assertLt(SPOKE.getUserTotalDebt(7, borrower), debt);
        assertGe(SPOKE.getUserAccountData(borrower).healthFactor, 1.5 ether);
        assertTrue(protector.quoteInputs().active);
        assertFalse(protector.quoteInputs().isTriggered);
        _assertBalancesAndAllowances(0);
    }

    function test_revertWhen_ResupplyFailed_giverRejectsDeposit() external onFork {
        _registerProtection(1.5 ether, 200);
        vm.mockCallRevert(
            address(GIVER),
            abi.encodePacked(IGiverPositionManager.supplyOnBehalfOf.selector),
            abi.encodeWithSignature("Error(string)", "unexpected resupply failure")
        );

        _assertSettlementReverts(
            _previewFill(), PRINCIPAL, 0.034 ether, true, IAavePositionProtector.ResupplyFailed.selector
        );
    }

    function test_revertWhen_TargetHealthFactorMissed_walletRefundLeavesTooLittleCollateral() external onFork {
        _registerProtection(2 ether, 200);
        _disableCollateralDeposits();
        uint256 balance = WETH.balanceOf(borrower);

        _assertSettlementReverts(
            _previewFill(), PRINCIPAL, 0.034 ether, true, IAavePositionProtector.TargetHealthFactorMissed.selector
        );
        assertEq(WETH.balanceOf(borrower), balance);
    }

    function test_success_fillPreservesExistingWeth() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory fill = _previewFill();
        uint256 existingWeth = 0.0123 ether;
        vm.deal(address(this), existingWeth);
        WETH.deposit{value: existingWeth}();
        assertTrue(WETH.transfer(address(protector), existingWeth));
        assertEq(WETH.balanceOf(address(protector)), existingWeth);

        _settle(fill, PRINCIPAL, 0.034 ether, true);

        assertEq(SETTLEMENT.filledAmount(fill.uid), BUY);
        assertEq(WETH.balanceOf(address(protector)), existingWeth);
        assertEq(WETH.allowance(address(protector), address(SETTLEMENT.vaultRelayer())), 0);
        assertEq(WETH.allowance(address(protector), address(GIVER)), 0);
    }

    function test_revertWhen_InvalidLoan_settlementOmitsTrade() external onFork {
        _registerProtection(1.5 ether, 200);

        _assertSettlementReverts(
            _previewFill(), PRINCIPAL, 0.034 ether, false, IAavePositionProtector.InvalidLoan.selector
        );
    }

    function test_success_smallerLoanStillReachesTarget() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory fill = _previewFill();

        _settle(fill, PRINCIPAL - 1, 0.034 ether, true);

        assertEq(SETTLEMENT.filledAmount(fill.uid), BUY);
        assertGe(SPOKE.getUserAccountData(borrower).healthFactor, 1.5 ether);
    }

    function test_revertWhen_InvalidLoan_settlementReportsMissingFill() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory fill = _previewFill();
        // Run the actual trade but report zero only for this UID's public getter.
        vm.mockCall(
            address(SETTLEMENT), abi.encodeWithSignature("filledAmount(bytes)", fill.uid), abi.encode(uint256(0))
        );
        vm.expectCall(
            address(GIVER),
            abi.encodeCall(IGiverPositionManager.repayOnBehalfOf, (address(SPOKE), 7, PRINCIPAL, borrower))
        );
        vm.expectCall(address(SETTLEMENT), abi.encodePacked(GPv2Settlement.settle.selector));

        _assertSettlementReverts(fill, PRINCIPAL, 0.034 ether, true, IAavePositionProtector.InvalidLoan.selector);
    }

    function test_revertWhen_settlementHasInsufficientBuyTokens() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory fill = _previewFill();
        deal(address(USDC), address(SETTLEMENT), fill.order.buyAmount - 1);

        _assertSettlementReverts(fill, PRINCIPAL, 0.034 ether, true, bytes4(keccak256("Error(string)")));
    }

    function test_success_refundsPremiumSavingsToBorrower() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory fill = _previewFill();
        // Change the real Pool fee only after ComposableCoW has returned the order and signature.
        _setLenderPremium(4);
        vm.prank(borrower);
        USDC.transfer(address(protector), 7);
        uint256 borrowerBefore = USDC.balanceOf(borrower);

        _settle(fill, PRINCIPAL, 0.034 ether, true);

        assertEq(SETTLEMENT.filledAmount(fill.uid), BUY);
        assertEq(USDC.balanceOf(borrower), borrowerBefore + 6_000);
        _assertBalancesAndAllowances(7);
    }

    function test_revertWhen_InvalidLoan_premiumIncreasesAfterQuote() external onFork {
        _registerProtection(1.5 ether, 200);
        Fill memory fill = _previewFill();
        _setLenderPremium(6);

        _assertSettlementReverts(fill, PRINCIPAL, 0.034 ether, true, IAavePositionProtector.InvalidLoan.selector);
    }

    function test_revertWhen_PriceBelowOracleFloor_salePriceIsTooLow() external onFork {
        _registerProtection(1.5 ether, 0);

        _assertSettlementReverts(
            _previewFill(), PRINCIPAL, SELL_LIMIT, true, IAavePositionProtector.PriceBelowOracleFloor.selector
        );
    }

    function test_revertWhen_TargetHealthFactorMissed_repaymentIsTooSmall() external onFork {
        _registerProtection(2 ether, 200);

        _assertSettlementReverts(
            _previewFill(), PRINCIPAL, 0.034 ether, true, IAavePositionProtector.TargetHealthFactorMissed.selector
        );
    }

    function test_success_multiAssetFillChangesOnlySelectedPair() external onFork {
        _registerMultiAssetProtection(1.4 ether);

        _assertMultiAssetSelectedPairFill(PortfolioFillParams(1.4 ether, uint192(0.037 ether), PRINCIPAL, 0.034 ether));
    }

    function test_success_multiAssetFillUsesAccountTriggerAndTarget() external onFork {
        uint192 collateralCap = uint192(0.05 ether);
        _registerMultiAssetProtection(1.7 ether, collateralCap);

        // Paying down the other debt moves the whole account above the trigger.
        uint256 snapshot = vm.snapshotState();
        IERC20 gho = IERC20(SPOKE.getReserve(13).underlying);
        vm.startPrank(borrower);
        gho.approve(address(SPOKE), 5 ether);
        SPOKE.repay(13, 5 ether, borrower);
        vm.stopPrank();
        assertGt(SPOKE.getUserAccountData(borrower).healthFactor, 1.2 ether);
        assertFalse(protector.quoteInputs().isTriggered);
        assertTrue(vm.revertToState(snapshot));

        // Provide the extra buy-side liquidity required by this larger fork fixture.
        deal(address(USDC), address(SETTLEMENT), USDC.balanceOf(address(SETTLEMENT)) + 25e6);

        _assertMultiAssetSelectedPairFill(PortfolioFillParams(1.7 ether, collateralCap, 76e6, 0.0432 ether));
    }

    function test_revertWhen_TargetHealthFactorMissed_borrowerWithdrawsAfterQuote() external onFork {
        _registerMultiAssetProtection(1.5 ether);
        _logPortfolio();
        Fill memory beforeWithdrawal = _previewFill();
        vm.prank(borrower);
        SPOKE.withdraw(0, 0.007 ether, borrower);
        _logPortfolio();

        _assertSettlementReverts(
            beforeWithdrawal, PRINCIPAL, 0.034 ether, true, IAavePositionProtector.TargetHealthFactorMissed.selector
        );
    }

    function test_success_withdrawalRefreshesOtherCollateralFactor() external onFork {
        _registerMultiAssetProtection(1.4 ether);
        uint256 hf = SPOKE.getUserAccountData(borrower).healthFactor;
        ISpoke.DynamicReserveConfig memory cfg = SPOKE.getDynamicReserveConfig(1, SPOKE.getReserve(1).dynamicConfigKey);
        cfg.collateralFactor /= 2;
        _allowConfigCall(address(SPOKE), ISpoke.addDynamicReserveConfig.selector);
        uint32 latest = SPOKE.addDynamicReserveConfig(1, cfg);
        vm.clearMockedCalls();
        assertEq(SPOKE.getUserAccountData(borrower).healthFactor, hf);
        vm.prank(borrower);
        SPOKE.withdraw(0, 1e8, borrower);
        assertEq(SPOKE.getUserPosition(1, borrower).dynamicConfigKey, latest);
        assertLt(SPOKE.getUserAccountData(borrower).healthFactor, hf);
    }

    function test_revertWhen_SpokeNotActive_secondaryDebtCannotClearStoredPremium() external onFork {
        _registerMultiAssetProtection(1.4 ether);
        // The fixture raises collateral risk. Allow both debt Hubs to record the new premium.
        uint256[2] memory debts = [uint256(7), uint256(13)];
        for (uint256 i; i < debts.length; ++i) {
            ISpoke.Reserve memory r = SPOKE.getReserve(debts[i]);
            IHub hub = IHub(address(r.hub));
            IHub.SpokeConfig memory config = hub.getSpokeConfig(r.assetId, address(SPOKE));
            config.riskPremiumThreshold = type(uint24).max;
            _allowConfigCall(address(hub), IHub.updateSpokeConfig.selector);
            hub.updateSpokeConfig(r.assetId, address(SPOKE), config);
            vm.clearMockedCalls();
        }
        _setCollateralRisk(0, 200);
        _setCollateralRisk(1, 200);
        vm.prank(borrower);
        SPOKE.updateUserRiskPremium(borrower);
        assertGt(SPOKE.getUserLastRiskPremium(borrower), 0);
        _setCollateralRisk(0, 0);
        _setCollateralRisk(1, 0);
        _deactivateSecondaryDebt();
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertTrue(inputs.active && inputs.isTriggered);
        assertTrue(inputs.canQuote);

        _assertSettlementReverts(_previewFill(), PRINCIPAL, 0.034 ether, true, IHub.SpokeNotActive.selector);
    }

    function test_success_inactiveSecondaryDebtAllowsFillOnlyWithoutPremiumChange() external onFork {
        _registerMultiAssetProtection(1.4 ether);
        _setCollateralRisk(0, 0);
        _setCollateralRisk(1, 0);
        vm.prank(borrower);
        SPOKE.updateUserRiskPremium(borrower);
        assertEq(SPOKE.getUserLastRiskPremium(borrower), 0);
        _deactivateSecondaryDebt();
        _setCollateralRisk(0, 200);
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertTrue(inputs.canQuote);

        _assertSettlementReverts(_previewFill(), PRINCIPAL, 0.034 ether, true, IHub.SpokeNotActive.selector);
        _setCollateralRisk(0, 0);
        inputs = protector.quoteInputs();
        assertTrue(inputs.canQuote);

        _settle(_previewFill(), PRINCIPAL, 0.034 ether, true);

        assertGe(SPOKE.getUserAccountData(borrower).healthFactor, 1.4 ether);
    }

    function test_revertWhen_InsufficientCollateralAllowance_multiAssetApprovalReducedAfterQuote() external onFork {
        _registerMultiAssetProtection(1.4 ether);
        Fill memory original = _previewFill();
        vm.prank(borrower);
        TAKER.approveWithdraw(address(SPOKE), 0, address(protector), 0.001 ether);

        _assertSettlementReverts(
            original, PRINCIPAL, 0.034 ether, true, IAavePositionProtector.InsufficientCollateralAllowance.selector
        );
    }

    function test_success_inactiveCollateralOrUnborrowedDebtDisablesQuotes() external onFork {
        _registerMultiAssetProtection(1.4 ether);
        vm.startPrank(borrower);
        protector.cancel();
        // The borrowed USDC can also be supplied without enabling it as collateral.
        USDC.approve(address(SPOKE), 1e6);
        SPOKE.supply(7, 1e6, borrower);
        TAKER.approveWithdraw(address(SPOKE), 7, address(protector), 1e6);
        protector.registerProtection(SPOKE, 7, 13, 1.2 ether, 1.4 ether, 200, 0);
        assertTrue(protector.quoteInputs().active);
        assertFalse(protector.quoteInputs().canQuote);
        assertFalse(protector.isOrderEligible());
        // This position owes both USDC and GHO, but has never borrowed USDT.
        protector.registerProtection(SPOKE, 0, 8, 1.2 ether, 1.4 ether, 200, 0);
        assertTrue(protector.quoteInputs().active);
        assertFalse(protector.quoteInputs().canQuote);
        assertFalse(protector.isOrderEligible());
        vm.stopPrank();
    }

    function checkEligibilityDuringSettlement(bytes calldata signature) external view {
        require(msg.sender == address(SETTLEMENT));
        require(SPOKE.getUserAccountData(borrower).healthFactor > 1.1 ether, "repayment must clear the trigger");
        require(protector.isOrderEligible(), "handler must remain eligible during the fill");
        GPv2Order.Data memory order = abi.decode(signature, (GPv2Order.Data));
        bytes32 digest = GPv2Order.hash(order, SETTLEMENT.domainSeparator());
        require(
            protector.isValidSignature(digest, signature) == protector.isValidSignature.selector, "authorized order"
        );

        ++order.validTo;
        bytes32 otherDigest = GPv2Order.hash(order, SETTLEMENT.domainSeparator());
        (bool valid, bytes memory reason) =
            address(protector).staticcall(abi.encodeCall(protector.isValidSignature, (otherDigest, signature)));
        require(!valid && bytes4(reason) == IAavePositionProtector.InvalidLoan.selector, "wrong digest");
    }

    function _disableCollateralDeposits() internal {
        ISpoke.Reserve memory reserve = SPOKE.getReserve(0);
        IHub hub = IHub(address(reserve.hub));
        IHub.SpokeConfig memory config = hub.getSpokeConfig(reserve.assetId, address(SPOKE));
        config.addCap = 0;
        // Grant only this fixture's config update. The Hub enforces the real cap during settlement.
        _allowConfigCall(address(hub), IHub.updateSpokeConfig.selector);
        hub.updateSpokeConfig(reserve.assetId, address(SPOKE), config);
        vm.clearMockedCalls();
        assertEq(hub.getSpokeConfig(reserve.assetId, address(SPOKE)).addCap, 0);
    }

    function _setLenderPremium(uint128 bps) internal {
        address configurator = LENDER.ADDRESSES_PROVIDER().getPoolConfigurator();
        vm.prank(configurator);
        LENDER.updateFlashloanPremium(bps);
        assertEq(LENDER.FLASHLOAN_PREMIUM_TOTAL(), bps);
    }

    function _registerProtection(uint64 target, uint16 discount) internal {
        vm.prank(borrower);
        protector.registerProtection(SPOKE, 0, 7, 1.1 ether, target, discount, 0);
        uint256 initialHF = SPOKE.getUserAccountData(borrower).healthFactor;
        assertGt(initialHF, 1 ether);
        assertLe(initialHF, 1.1 ether);
    }

    function _registerMultiAssetProtection(uint64 target) internal {
        _registerMultiAssetProtection(target, uint192(0.037 ether));
    }

    function _registerMultiAssetProtection(uint64 target, uint192 collateralCap) internal {
        IERC20 wstETH = IERC20(SPOKE.getReserve(1).underlying);
        assertEq(address(wstETH), 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0);
        assertEq(SPOKE.getReserve(13).underlying, 0x40D16FC0246aD3160Ccc09B8D0D3A2cD28aE6C2f);
        deal(address(wstETH), borrower, 0.02 ether);
        vm.startPrank(borrower);
        wstETH.approve(address(SPOKE), 0.02 ether);
        SPOKE.supply(1, 0.02 ether, borrower);
        SPOKE.setUsingAsCollateral(1, true, borrower);
        SPOKE.borrow(13, 25 ether, borrower);
        TAKER.approveWithdraw(address(SPOKE), 0, address(protector), collateralCap);
        protector.registerProtection(SPOKE, 0, 7, 1.2 ether, target, 200, 0);
        vm.stopPrank();
        ISpoke.UserAccountData memory account = SPOKE.getUserAccountData(borrower);
        assertEq(account.activeCollateralCount, 2);
        assertEq(account.borrowCount, 2);
        assertLe(account.healthFactor, 1.2 ether);
        assertTrue(protector.quoteInputs().canQuote);
    }

    function _logPortfolio() internal {
        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertTrue(inputs.canQuote && inputs.isTriggered);
        emit log_named_bytes("quoteInputs", abi.encode(inputs));
        emit log_named_address("Protector", address(protector));
        emit log_named_uint("Quote timestamp", block.timestamp);
    }

    function _assertMultiAssetSelectedPairFill(PortfolioFillParams memory params) internal {
        _logPortfolio();
        uint256 weth = SPOKE.getUserSuppliedAssets(0, borrower);
        emit log_named_uint("Initial Spoke health factor (wad)", SPOKE.getUserAccountData(borrower).healthFactor);
        uint256 usdc = SPOKE.getUserTotalDebt(7, borrower);
        uint256 wstETH = SPOKE.getUserSuppliedShares(1, borrower);
        uint256 gho = SPOKE.getUserTotalDebt(13, borrower);
        address lenderCash = LENDER.getReserveAToken(address(USDC));
        uint256 cash = USDC.balanceOf(lenderCash);

        // An external quote can be replayed against the same portfolio.
        bytes memory input = vm.envOr("SC608_FORK_QUOTE", bytes(""));
        Fill memory fill =
            input.length == 0 ? _previewFill(params.principal, params.collateralCap) : _previewQuotedFill(input);
        uint256 principal = input.length == 0 ? params.principal : vm.envUint("SC608_FORK_PRINCIPAL");
        uint256 spent = input.length == 0 ? params.spent : fill.order.sellAmount;

        _settle(fill, principal, spent, true);

        // Only the selected collateral and debt may change.
        uint256 debit = weth - SPOKE.getUserSuppliedAssets(0, borrower);
        uint256 repaid = usdc - SPOKE.getUserTotalDebt(7, borrower);
        uint256 finalHF = SPOKE.getUserAccountData(borrower).healthFactor;
        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
        assertEq(SPOKE.getUserSuppliedShares(1, borrower), wstETH);
        assertEq(SPOKE.getUserTotalDebt(13, borrower), gho);
        assertEq(IERC20(SPOKE.getReserve(1).underlying).balanceOf(borrower), 0);
        assertEq(IERC20(SPOKE.getReserve(13).underlying).balanceOf(borrower), 25 ether);
        assertApproxEqAbs(debit, spent, 10);
        assertLe(debit, params.collateralCap);
        assertApproxEqAbs(repaid, principal, 3);
        assertGe(finalHF, params.target);
        assertEq(USDC.balanceOf(lenderCash) - cash, fill.order.buyAmount - principal);
        emit log_named_uint("WETH debited (wei)", debit);
        emit log_named_uint("WETH sold (wei)", spent);
        emit log_named_uint("USDC bought (base units)", fill.order.buyAmount);
        emit log_named_bytes("Filled UID", fill.uid);
        emit log_named_uint("USDC debt repaid (base units)", repaid);
        emit log_named_uint("USDC lender premium (base units)", USDC.balanceOf(lenderCash) - cash);
        emit log_named_uint("Final Spoke health factor (wad)", finalHF);
        _assertBalancesAndAllowances(0);
    }

    function _allowConfigCall(address target, bytes4 selector) internal {
        vm.mockCall(
            IForkManagedHub(target).authority(),
            abi.encodeWithSignature("canCall(address,address,bytes4)", address(this), target, selector),
            abi.encode(true, uint32(0))
        );
    }

    function _setCollateralRisk(uint256 id, uint24 risk) internal {
        ISpoke.ReserveConfig memory config = SPOKE.getReserveConfig(id);
        config.collateralRisk = risk;
        _allowConfigCall(address(SPOKE), ISpoke.updateReserveConfig.selector);
        SPOKE.updateReserveConfig(id, config);
        vm.clearMockedCalls();
    }

    function _deactivateSecondaryDebt() internal {
        ISpoke.Reserve memory gho = SPOKE.getReserve(13);
        IHub hub = IHub(address(gho.hub));
        IHub.SpokeConfig memory config = hub.getSpokeConfig(gho.assetId, address(SPOKE));
        config.active = false;
        _allowConfigCall(address(hub), IHub.updateSpokeConfig.selector);
        hub.updateSpokeConfig(gho.assetId, address(SPOKE), config);
        vm.clearMockedCalls();
    }

    function _settle(Fill memory fill, uint256 principal, uint256 spent, bool includeTrade) internal {
        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = WETH;
        tokens[1] = USDC;
        uint256[] memory prices = new uint256[](2);
        prices[0] = fill.order.buyAmount;
        prices[1] = spent;
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](includeTrade ? 1 : 0);
        if (includeTrade) {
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
                executedAmount: order.buyAmount,
                signature: abi.encodePacked(address(protector), fill.signature)
            });
        }

        GPv2Interaction.Data[][3] memory interactions;
        if (preSettlementCall.length != 0) {
            interactions[0] = new GPv2Interaction.Data[](1);
            interactions[0][0] = GPv2Interaction.Data(address(this), 0, preSettlementCall);
        }
        bytes memory settlement = abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions));
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(principal, IBorrower(address(protector)), address(LENDER), LoanToken(address(USDC)));

        vm.prank(SOLVER);
        ROUTER.flashLoanAndSettle(loans, settlement);
    }

    function _assertSettlementReverts(
        Fill memory fill,
        uint256 principal,
        uint256 spent,
        bool includeTrade,
        bytes4 selector
    ) internal {
        uint256 collateral = SPOKE.getUserSuppliedAssets(0, borrower);
        uint256 debt = SPOKE.getUserTotalDebt(7, borrower);
        uint256 allowance = TAKER.withdrawAllowance(address(SPOKE), 0, borrower, address(protector));
        uint256 settlementBalance = USDC.balanceOf(address(SETTLEMENT));

        if (selector == bytes4(keccak256("Error(string)"))) {
            vm.expectRevert(abi.encodeWithSignature("Error(string)", "Settlement reverted"));
        } else {
            vm.expectPartialRevert(selector);
        }

        _settle(fill, principal, spent, includeTrade);

        // Read the actual GPv2 fill record after removing any getter override installed by the test.
        vm.clearMockedCalls();
        assertTrue(REGISTRY.singleOrders(address(protector), REGISTRY.hash(_orderParams())));
        assertEq(SETTLEMENT.filledAmount(fill.uid), 0);
        assertEq(SPOKE.getUserSuppliedAssets(0, borrower), collateral);
        assertEq(SPOKE.getUserTotalDebt(7, borrower), debt);
        assertEq(TAKER.withdrawAllowance(address(SPOKE), 0, borrower, address(protector)), allowance);
        assertEq(USDC.balanceOf(address(SETTLEMENT)), settlementBalance);
        _assertBalancesAndAllowances(0);
    }

    function _assertBalancesAndAllowances(uint256 existingUsdc) internal {
        assertEq(WETH.allowance(address(protector), address(SETTLEMENT.vaultRelayer())), 0);
        assertEq(USDC.allowance(address(protector), address(GIVER)), 0);
        assertEq(USDC.allowance(address(protector), address(LENDER)), 0);
        assertEq(WETH.allowance(address(protector), address(GIVER)), 0);
        assertEq(WETH.balanceOf(address(protector)), 0);
        assertEq(USDC.balanceOf(address(protector)), existingUsdc);
    }

    function _orderParams() internal view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), "");
    }

    function _previewFill() internal view returns (Fill memory fill) {
        return _previewFill(PRINCIPAL, SELL_LIMIT);
    }

    function _previewFill(uint256 principal, uint256 sellLimit) internal view returns (Fill memory fill) {
        string memory adapter = Strings.toHexString(address(protector));
        string memory appData = string.concat(
            '{"metadata":{"flashloan":{"liquidityProvider":"',
            Strings.toHexString(address(LENDER)),
            '","protocolAdapter":"',
            adapter,
            '","receiver":"',
            adapter,
            '","token":"',
            Strings.toHexString(address(USDC)),
            '","amount":"',
            Strings.toString(principal),
            '"}},"version":"1.15.0"}'
        );
        uint256 buyAmount = principal + (principal * LENDER.FLASHLOAN_PREMIUM_TOTAL() + 9_999) / 10_000;
        bytes memory input = abi.encode(
            AavePositionProtection.Quote(
                IERC20(WETH),
                IERC20(USDC),
                sellLimit,
                buyAmount,
                keccak256(bytes(appData)),
                uint32(block.timestamp + 300)
            )
        );
        return _previewQuotedFill(input);
    }

    function _previewQuotedFill(bytes memory input) internal view returns (Fill memory fill) {
        (fill.order, fill.signature) =
            REGISTRY.getTradeableOrderWithSignature(address(protector), _orderParams(), input, new bytes32[](0));
        require(fill.order.kind == GPv2Order.KIND_BUY && !fill.order.partiallyFillable, "expected a full BUY");
        fill.uid = new bytes(56);
        GPv2Order.packOrderUidParams(
            fill.uid, GPv2Order.hash(fill.order, SETTLEMENT.domainSeparator()), address(protector), fill.order.validTo
        );
    }
}

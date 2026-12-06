// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {ERC20Mock} from "@openzeppelin/contracts/mocks/ERC20Mock.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IPoolAddressesProvider} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProvider.sol";
import {IPoolAddressesProviderRegistry} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProviderRegistry.sol";
import {IPriceOracleGetter} from "aave-v3-origin/contracts/interfaces/IPriceOracleGetter.sol";
import {DataTypes} from "aave-v3-origin/contracts/protocol/libraries/types/DataTypes.sol";
import {Errors} from "aave-v3-origin/contracts/protocol/libraries/helpers/Errors.sol";
import {ReserveConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";
import {PercentageMath} from "aave-v3-origin/contracts/protocol/libraries/math/PercentageMath.sol";
import {GPv2AllowListAuthentication} from "cowprotocol/contracts/GPv2AllowListAuthentication.sol";
import {GPv2Settlement, GPv2Interaction, IERC20} from "cowprotocol/contracts/GPv2Settlement.sol";
import {GPv2Order, GPv2Trade, GPv2Signing} from "cowprotocol/contracts/GPv2Settlement.sol";

import {FlashLoanRouter, Loan} from "../../lib/flash-loan-router/src/FlashLoanRouter.sol";
import {ICowSettlement, IBorrower} from "../../lib/flash-loan-router/src/interface/IBorrower.sol";
import {IERC20 as RouterToken} from "../../lib/flash-loan-router/src/vendored/IERC20.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";
import {AaveV3PositionProtector} from "../../src/aave/AaveV3PositionProtector.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {CoWProtocol} from "../helpers/CoWProtocol.t.sol";
import {GPv2TradeEncoder} from "../vendored/GPv2TradeEncoder.sol";

contract RoundedAToken is ERC20Mock {
    bool private roundUp;

    function scaledBalanceOf(address account) external view returns (uint256) {
        return balanceOf(account);
    }

    function roundTransfersUp() external {
        roundUp = true;
    }

    function _transfer(address from, address to, uint256 value) internal override {
        super._transfer(from, to, value);
        if (roundUp) _burn(from, 1);
    }
}

/// @dev Run loan and repayment transfers and calculate health factor from the resulting balances.
contract PoolFixture {
    uint256 public constant LIQUIDATION_THRESHOLD = 8_800;
    ERC20Mock internal immutable weth;
    ERC20Mock internal immutable usdc;
    RoundedAToken public immutable aWeth = new RoundedAToken();
    ERC20Mock public immutable debt = new ERC20Mock();
    uint128 public FLASHLOAN_PREMIUM_TOTAL;
    bool internal supplyCapReached;

    constructor(ERC20Mock weth_, ERC20Mock usdc_) {
        weth = weth_;
        usdc = usdc_;
    }

    function getUserAccountData(address owner) public view returns (uint256[6] memory data) {
        uint256 outstanding = debt.balanceOf(owner);
        uint256 weightedPrice = PercentageMath.percentMulCeil(2_000e6, LIQUIDATION_THRESHOLD);
        data[5] = outstanding == 0 ? type(uint256).max : aWeth.balanceOf(owner) * weightedPrice / outstanding;
    }

    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata data, uint16) external {
        uint256 premium = PercentageMath.percentMulCeil(amount, FLASHLOAN_PREMIUM_TOTAL);
        require(asset == address(usdc) && usdc.transfer(receiver, amount), "loan transfer");
        require(
            AaveV3PositionProtector(receiver).executeOperation(asset, amount, premium, msg.sender, data), "callback"
        );
        require(usdc.transferFrom(receiver, address(this), amount + premium), "loan repayment");
    }

    function repay(address asset, uint256 amount, uint256 rateMode, address owner) external returns (uint256) {
        require(asset == address(usdc) && rateMode == uint256(DataTypes.InterestRateMode.VARIABLE), "wrong loan");
        require(usdc.transferFrom(msg.sender, address(this), amount), "debt repayment");
        debt.burn(owner, amount);
        return amount;
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        require(asset == address(weth), "wrong collateral");
        aWeth.burn(msg.sender, amount);
        require(weth.transfer(to, amount), "collateral withdrawal");
        return amount;
    }

    function supply(address asset, uint256 amount, address owner, uint16) external {
        if (supplyCapReached) revert Errors.SupplyCapExceeded();
        require(asset == address(weth), "wrong collateral");
        require(weth.transferFrom(msg.sender, address(this), amount), "collateral refund");
        aWeth.mint(owner, amount);
    }
}

contract AaveV3PositionProtectorTest is CoWProtocol, PoolFixture(new ERC20Mock(), new ERC20Mock()) {
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;

    uint256 private constant WETH_SALE = 0.025 ether;
    uint128 private constant PREMIUM_BPS = 5;
    uint256 private constant COLLATERAL = 0.0625 ether;
    uint256 private constant APPROVAL = 0.0275 ether;
    uint256 private constant DEBT = 100e6;
    uint256 private constant PROCEEDS = 50e6;
    uint256 private constant USDC_LOAN = 50e6;
    uint64 private constant TRIGGER = 1.1e18;
    uint64 private constant TARGET = 1.2e18;
    string private constant APP_DATA_SUFFIX = '}},"version":"1.15.0"}';

    struct Trade {
        GPv2Order.Data order;
        bytes signature;
    }

    address private immutable borrower = makeAddr("borrower");
    PoolFixture private immutable market = PoolFixture(address(this));
    IPoolAddressesProviderRegistry private immutable providers = IPoolAddressesProviderRegistry(address(this));
    ComposableCoW private registry;
    FlashLoanRouter private router;
    AaveV3PositionProtector private protector;
    AavePositionProtection private immutable handler = new AavePositionProtection();
    uint32 private orderExpiry;

    function setUp() public override {
        super.setUp();
        router = new FlashLoanRouter(ICowSettlement(address(settlement)));
        registry = new ComposableCoW(address(settlement));
        protector = _deploy(borrower);
        GPv2AllowListAuthentication auth = GPv2AllowListAuthentication(address(settlement.authenticator()));
        vm.prank(admin.addr);
        auth.addSolver(address(router));

        weth.mint(address(this), 1 ether);
        usdc.mint(address(this), 1_000e6);
        usdc.mint(address(settlement), 1_000e6);
        orderExpiry = uint32(block.timestamp + 5 minutes);
        _open(market, protector);
        _mockMarket(market);
        _register(market, protector, TARGET);
    }

    function test_onlyBorrowerCanEnableOrCancel() external {
        IAavePositionProtector.PositionProtectionConfig memory config = protector.quoteInputs().config;
        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        protector.cancel();
        vm.prank(borrower);
        protector.cancel();
        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        protector.registerProtection(config);
        assertFalse(protector.quoteInputs().active);
    }

    function test_enableRejectsNoncanonicalPool() external {
        IAavePositionProtector.PositionProtectionConfig memory config = protector.quoteInputs().config;
        vm.prank(borrower);
        protector.cancel();
        _mockMarketCall(address(this), IPoolAddressesProvider.getPool.selector, uint160(address(1)));
        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        vm.prank(borrower);
        protector.registerProtection(config);
    }

    function test_explicitCapStillAppliesAfterIncreasingATokenAllowance() external {
        IAavePositionProtector.PositionProtectionConfig memory config = protector.quoteInputs().config;
        vm.startPrank(borrower);
        protector.cancel();
        protector.registerProtection(config, uint192(WETH_SALE), orderExpiry);
        aWeth.approve(address(protector), type(uint256).max);
        vm.stopPrank();

        assertEq(protector.quoteInputs().allowance, WETH_SALE);
        assertEq(protector.quoteInputs().expiry, orderExpiry);
        aWeth.roundTransfersUp();
        _assertFailedFill(
            _quote(protector, PROCEEDS),
            PROCEEDS,
            abi.encodeWithSelector(IAavePositionProtector.CollateralCapExceeded.selector)
        );
    }

    function test_fill_RejectsUnapprovedSellTokenBeforeBorrowing() external {
        _assertUnapprovedPair(IERC20(makeAddr("unapprovedCollateral")), IERC20(address(usdc)));
    }

    function test_fill_RejectsUnapprovedBuyTokenBeforeBorrowing() external {
        _assertUnapprovedPair(IERC20(address(weth)), IERC20(makeAddr("unapprovedDebt")));
    }

    function _assertUnapprovedPair(IERC20 sellToken, IERC20 buyToken) private {
        Trade memory trade = _quote(protector, PROCEEDS);
        (, ComposableCoW.PayloadStruct memory payload) =
            abi.decode(trade.signature, (GPv2Order.Data, ComposableCoW.PayloadStruct));
        AavePositionProtection.Quote memory quote = abi.decode(payload.offchainInput, (AavePositionProtection.Quote));
        quote.sellToken = sellToken;
        quote.buyToken = buyToken;
        payload.offchainInput = abi.encode(quote);
        trade.order.sellToken = sellToken;
        trade.order.buyToken = buyToken;
        trade.signature = abi.encode(trade.order, payload);

        _assertFailedFill(trade, PROCEEDS, abi.encodeWithSelector(IAavePositionProtector.InvalidRule.selector));
    }

    function test_fill_RequiresSingleCollateralSingleDebtAndNoEMode() external {
        Trade memory trade = _quote(protector, PROCEEDS);
        _mockMarketCall(address(market), IPool.getUserEMode.selector, 1);
        _assertUnsupportedPosition(trade);

        _mockMarketCall(address(market), IPool.getUserEMode.selector, 0);
        // Reserve 2 is additional enabled collateral, then additional debt.
        _mockMarketCall(address(market), IPool.getUserConfiguration.selector, 6 | (2 << 4));
        _assertUnsupportedPosition(trade);
        _mockMarketCall(address(market), IPool.getUserConfiguration.selector, 6 | (1 << 4));
        _assertUnsupportedPosition(trade);
    }

    function _assertUnsupportedPosition(Trade memory trade) private {
        assertFalse(protector.quoteInputs().canQuote);
        vm.expectRevert();
        _fill(trade, PROCEEDS);
        _assertRolledBack(trade);
    }

    function test_quoteInputs_WaitForQuoteAndUsableReserves() external {
        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "repayment quote required"));
        _quote(protector, 0);
        _assertUnavailable(true, false, false, true);
        _assertUnavailable(true, true, true, true);
        _mockReserve(market, true, true, false, true);
        _assertUnavailable(false, false, false, false);
        _assertUnavailable(false, true, true, false);
        _assertUnavailable(false, true, false, false);
        _mockReserve(market, false, true, false, true);

        _mockMarketCall(address(market), IPool.getReserveNormalizedIncome.selector, 1.5e27);
        IAavePositionProtector.PositionQuoteData memory ready = protector.quoteInputs();
        assertTrue(ready.canQuote);
        assertEq(ready.flashLender, address(this));
        assertEq(ready.collateralDebitBuffer, 2);
    }

    function test_fill_RepaysAtTriggerAndUsesRuleOnce() external {
        Trade memory trade = _quote(protector, PROCEEDS);
        assertEq(getUserAccountData(borrower)[5], TRIGGER);
        assertEq(protector.quoteInputs().collateralFactorBps, LIQUIDATION_THRESHOLD);

        _fill(trade, PROCEEDS);
        assertEq(trade.order.kind, GPv2Order.KIND_BUY);
        assertFalse(trade.order.partiallyFillable);
        assertEq(settlement.filledAmount(_uid(trade.order)), PROCEEDS);
        assertEq(debt.balanceOf(borrower), DEBT - USDC_LOAN);
        assertEq(aWeth.balanceOf(borrower), COLLATERAL - WETH_SALE);
        assertEq(aWeth.allowance(borrower, address(protector)), APPROVAL - WETH_SALE);
        assertGe(getUserAccountData(borrower)[5], TARGET);
        assertFalse(protector.quoteInputs().active);
        assertEq(weth.allowance(address(protector), address(this)), 0);
        assertEq(usdc.allowance(address(protector), address(this)), 0);
        assertEq(weth.allowance(address(protector), relayer), 0);
        vm.expectRevert();
        _fill(trade, PROCEEDS);
    }

    function test_fill_RepaysOnlyTheBorrowerSelectedByTheOrder() external {
        address second = makeAddr("second borrower");
        AaveV3PositionProtector secondProtector = _deploy(second);
        _open(market, secondProtector);
        _register(market, secondProtector, TARGET);
        Trade memory secondTrade = _quote(secondProtector, PROCEEDS);
        _fill(secondTrade, PROCEEDS);
        assertEq(debt.balanceOf(borrower), DEBT);
        assertEq(debt.balanceOf(second), DEBT - USDC_LOAN);
    }

    function test_switchesPoolsAtTheSameProtectorAddress() external {
        PoolFixture nextMarket = new PoolFixture(weth, usdc);
        _mockMarket(nextMarket);
        _open(nextMarket, protector);
        weth.mint(address(nextMarket), 1 ether);

        vm.prank(borrower);
        protector.cancel();
        _register(nextMarket, protector, TARGET);
        IAavePositionProtector.PositionQuoteData memory quote = protector.quoteInputs();
        assertTrue(quote.canQuote);
        assertEq(quote.config.market, address(nextMarket));
        assertEq(quote.flashLender, address(this));

        _fill(_quote(protector, PROCEEDS), PROCEEDS);
        assertEq(debt.balanceOf(borrower), DEBT);
        assertEq(nextMarket.debt().balanceOf(borrower), DEBT - USDC_LOAN);
    }

    function test_fill_ChargesPremiumAndRefundsSurplusWithoutSpendingExistingBalances() external {
        FLASHLOAN_PREMIUM_TOTAL = PREMIUM_BPS;
        weth.mint(address(protector), 1 ether);
        usdc.mint(address(protector), 3e6);
        aWeth.mint(address(protector), 2 ether);

        assertEq(protector.quoteInputs().flashLoanFeeBps, PREMIUM_BPS);
        uint256 repayment = USDC_LOAN + PercentageMath.percentMulCeil(USDC_LOAN, PREMIUM_BPS);
        uint256 buyAmount = repayment + 1e6;
        // Twice the signed limit price buys the debt tokens with half the WETH.
        _fill(_quote(protector, buyAmount), 2 * buyAmount);
        assertEq(aWeth.balanceOf(borrower), COLLATERAL - WETH_SALE / 2);
        assertEq(debt.balanceOf(borrower), DEBT - USDC_LOAN);
        assertEq(usdc.balanceOf(borrower), buyAmount - repayment);
        assertEq(weth.balanceOf(address(protector)), 1 ether);
        assertEq(usdc.balanceOf(address(protector)), 3e6);
        assertEq(aWeth.balanceOf(address(protector)), 2 ether);
        assertEq(weth.allowance(address(protector), address(market)), 0);
        assertEq(weth.allowance(address(protector), relayer), 0);
    }

    function test_fill_RoundsPriceFloorUpAfterCollateralDebit() external {
        FLASHLOAN_PREMIUM_TOTAL = PREMIUM_BPS;
        aWeth.roundTransfersUp();
        uint256 floor = 48_500_001;
        Trade memory trade = _quote(protector, floor - 1, 48e6);
        vm.expectRevert(abi.encodeWithSelector(IAavePositionProtector.PriceBelowOracleFloor.selector, floor - 1, floor));
        _fill(trade, floor - 1, 48e6);
        _assertRolledBack(trade);
        _fill(_quote(protector, floor, 48e6), floor, 48e6);
    }

    function test_fill_ReturnsUnusedWethToBorrowerWhenSupplyCapBlocksRefund() external {
        supplyCapReached = true;
        // 47 USDC clears the 24.25 USDC floor on the actual sale. The gross withdrawal's floor is 48.5 USDC.
        uint256 buyAmount = 47e6;
        Trade memory trade = _quote(protector, buyAmount, buyAmount);
        _fill(trade, 2 * buyAmount, buyAmount);
        assertEq(settlement.filledAmount(_uid(trade.order)), buyAmount);
        assertEq(debt.balanceOf(borrower), DEBT - buyAmount);
        assertEq(aWeth.balanceOf(borrower), COLLATERAL - WETH_SALE);
        assertEq(weth.balanceOf(borrower), WETH_SALE / 2);
        assertGe(getUserAccountData(borrower)[5], TARGET);
        assertEq(weth.allowance(address(protector), address(market)), 0);
    }

    function test_fill_ActualPremiumExceedsSignedBuyAmount() external {
        Trade memory trade = _quote(protector, USDC_LOAN);
        FLASHLOAN_PREMIUM_TOTAL = PREMIUM_BPS;
        _assertFailedFill(trade, USDC_LOAN, abi.encodeWithSelector(IAavePositionProtector.InvalidLoan.selector));
    }

    function test_fill_RevertsWithoutFlashLoanContext() external {
        Trade memory trade = _quote(protector, PROCEEDS);
        bytes memory data = _settlementCall(trade, PROCEEDS);
        vm.prank(solver.addr);
        (bool ok, bytes memory reason) = address(settlement).call(data);
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSelector(IAavePositionProtector.InvalidLoan.selector));
        _assertRolledBack(trade);
    }

    function test_savedOrderCanFillOnceAfterProtectionIsEnabledAgain() external {
        Trade memory trade = _quote(protector, PROCEEDS);
        vm.prank(borrower);
        protector.cancel();
        assertFalse(protector.quoteInputs().active);

        vm.expectRevert(IAavePositionProtector.InvalidRule.selector);
        _fill(trade, PROCEEDS);
        _register(market, protector, TARGET);
        _fill(trade, PROCEEDS);
        assertEq(debt.balanceOf(borrower), DEBT - USDC_LOAN);
        vm.prank(borrower);
        aWeth.approve(address(protector), APPROVAL);
        _register(market, protector, TARGET);
        // Keep the new position eligible to test rejection of the already filled UID.
        vm.mockCall(
            address(market), abi.encodeCall(IPool.getUserAccountData, (borrower)), abi.encode(0, 0, 0, 0, 0, TRIGGER)
        );
        vm.expectRevert(IAavePositionProtector.InvalidLoan.selector);
        _fill(trade, PROCEEDS);
    }

    function test_expiry_InvalidatesOnlyTheOrder() external {
        Trade memory trade = _quote(protector, PROCEEDS);
        vm.warp(orderExpiry + 1);
        assertTrue(protector.quoteInputs().active);
        vm.expectRevert();
        _fill(trade, PROCEEDS);
        _assertRolledBack(trade);

        orderExpiry = uint32(block.timestamp + 5 minutes);
        _fill(_quote(protector, PROCEEDS), PROCEEDS);
        assertFalse(protector.quoteInputs().active);
    }

    function test_fill_RevertsRevokedAllowance() external {
        Trade memory trade = _quote(protector, PROCEEDS);
        vm.prank(borrower);
        aWeth.approve(address(protector), 0);
        assertTrue(protector.quoteInputs().active);
        assertFalse(protector.quoteInputs().canQuote);
        _assertFailedFill(
            trade, PROCEEDS, abi.encodeWithSelector(IAavePositionProtector.InsufficientCollateralAllowance.selector)
        );
    }

    function testFuzz_fill_RollsBackCollateralAboveAllowance(bool roundUp) external {
        Trade memory trade = _quote(protector, PROCEEDS);
        vm.prank(borrower);
        aWeth.approve(address(protector), roundUp ? WETH_SALE : WETH_SALE - 1);
        if (roundUp) aWeth.roundTransfersUp();
        _assertFailedFill(
            trade, PROCEEDS, abi.encodeWithSelector(IAavePositionProtector.InsufficientCollateralAllowance.selector)
        );
    }

    function testFuzz_fill_RollsBackWhenResultInvalid(bool shortReceipt) external {
        bytes memory reason;
        if (shortReceipt) {
            vm.mockCall(address(market), abi.encodeWithSelector(IPool.withdraw.selector), abi.encode(0));
            reason = abi.encodeWithSelector(IAavePositionProtector.UnexpectedTokenMovement.selector);
        } else {
            vm.prank(borrower);
            protector.cancel();
            _register(market, protector, 1.4e18);
            reason = abi.encodeWithSelector(IAavePositionProtector.TargetHealthFactorMissed.selector, 1.32e18);
        }
        _assertFailedFill(_quote(protector, PROCEEDS), PROCEEDS, reason);
    }

    function _deploy(address owner) private returns (AaveV3PositionProtector) {
        return new AaveV3PositionProtector(handler, registry, IPool(address(this)), router, owner, providers);
    }

    function _open(PoolFixture pool, AaveV3PositionProtector ownerProtector) private {
        address owner = ownerProtector.borrower();
        RoundedAToken aToken = pool.aWeth();
        aToken.mint(owner, COLLATERAL);
        pool.debt().mint(owner, DEBT);
        vm.prank(owner);
        aToken.approve(address(ownerProtector), APPROVAL);
    }

    function _mockMarket(PoolFixture pool) private {
        _mockReserve(pool, true, true, false, false);
        _mockReserve(pool, false, true, false, address(pool) == address(this));
        address marketAddress = address(pool);
        _mockMarketCall(marketAddress, IPool.ADDRESSES_PROVIDER.selector, uint160(marketAddress));
        _mockMarketCall(marketAddress, IPoolAddressesProvider.getPool.selector, uint160(marketAddress));
        _mockMarketCall(marketAddress, IPoolAddressesProvider.getPriceOracle.selector, uint160(address(this)));
        vm.mockCall(
            address(providers),
            abi.encodeCall(IPoolAddressesProviderRegistry.getAddressesProviderIdByAddress, (marketAddress)),
            abi.encode(1)
        );
        vm.mockCall(marketAddress, abi.encodeCall(IPool.getReserveAToken, (address(weth))), abi.encode(pool.aWeth()));
        vm.mockCall(
            marketAddress, abi.encodeCall(IPool.getReserveVariableDebtToken, (address(usdc))), abi.encode(pool.debt())
        );
        // WETH (reserve 0) is collateral. USDC (reserve 1) is borrowed.
        _mockMarketCall(marketAddress, IPool.getUserConfiguration.selector, 6);
        _mockMarketCall(marketAddress, IPool.getUserEMode.selector, 0);
        _mockMarketCall(marketAddress, IPool.getReserveNormalizedIncome.selector, 1e27);
        vm.mockCall(
            address(this), abi.encodeCall(IPriceOracleGetter.getAssetPrice, (address(weth))), abi.encode(2_000e8)
        );
        vm.mockCall(address(this), abi.encodeCall(IPriceOracleGetter.getAssetPrice, (address(usdc))), abi.encode(1e8));
        vm.mockCall(address(usdc), abi.encodeWithSelector(IERC20Metadata.decimals.selector), abi.encode(uint8(6)));
    }

    function _mockReserve(PoolFixture pool, bool collateral, bool active, bool paused, bool flashEnabled) private {
        DataTypes.ReserveDataLegacy memory reserve;
        reserve.configuration.setActive(active);
        reserve.configuration.setPaused(paused);
        reserve.configuration.setFlashLoanEnabled(flashEnabled);
        reserve.configuration.setLiquidationThreshold(collateral ? LIQUIDATION_THRESHOLD : 0);
        reserve.id = collateral ? 0 : 1;
        reserve.aTokenAddress = collateral ? address(pool.aWeth()) : address(0);
        reserve.variableDebtTokenAddress = collateral ? address(0) : address(pool.debt());
        address asset = address(collateral ? weth : usdc);
        vm.mockCall(address(pool), abi.encodeCall(IPool.getReserveData, (asset)), abi.encode(reserve));
        vm.mockCall(address(pool), abi.encodeCall(IPool.getConfiguration, (asset)), abi.encode(reserve.configuration));
    }

    function _mockMarketCall(address target, bytes4 selector, uint256 result) private {
        vm.mockCall(target, abi.encodeWithSelector(selector), abi.encode(result));
    }

    function _assertUnavailable(bool collateral, bool active, bool paused, bool flashEnabled) private {
        _mockReserve(market, collateral, active, paused, flashEnabled);
        assertFalse(protector.quoteInputs().canQuote);
    }

    function _register(PoolFixture pool, AaveV3PositionProtector ownerProtector, uint64 target) private {
        IAavePositionProtector.PositionProtectionConfig memory config = IAavePositionProtector.PositionProtectionConfig({
            market: address(pool),
            collateralToken: weth,
            triggerHF: TRIGGER,
            debtToken: usdc,
            targetHF: target,
            maxOraclePriceDiscountBps: 300
        });
        vm.prank(ownerProtector.borrower());
        ownerProtector.registerProtection(config);
    }

    function _quote(AaveV3PositionProtector owner, uint256 proceeds) private view returns (Trade memory trade) {
        return _quote(owner, proceeds, USDC_LOAN);
    }

    function _quote(AaveV3PositionProtector owner, uint256 proceeds, uint256 principal)
        private
        view
        returns (Trade memory trade)
    {
        bytes memory data = proceeds == 0
            ? bytes("")
            : abi.encode(
                AavePositionProtection.Quote(
                    IERC20(address(weth)),
                    IERC20(address(usdc)),
                    WETH_SALE,
                    proceeds,
                    APP_DATA_SUFFIX,
                    orderExpiry,
                    principal
                )
            );
        IConditionalOrder.ConditionalOrderParams memory params =
            IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), "");
        (trade.order, trade.signature) =
            registry.getTradeableOrderWithSignature(address(owner), params, data, new bytes32[](0));
    }

    function _fill(Trade memory trade, uint256 proceeds) private {
        _fill(trade, proceeds, USDC_LOAN);
    }

    function _fill(Trade memory trade, uint256 proceeds, uint256 loanAmount) private {
        bytes memory data = _settlementCall(trade, proceeds);
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(loanAmount, IBorrower(trade.order.receiver), address(this), RouterToken(address(usdc)));
        vm.prank(solver.addr);
        router.flashLoanAndSettle(loans, data);
    }

    function _settlementCall(Trade memory trade, uint256 proceeds) private pure returns (bytes memory) {
        GPv2Order.Data memory order = trade.order;
        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = order.sellToken;
        tokens[1] = order.buyToken;
        uint256[] memory prices = new uint256[](2);
        prices[0] = proceeds;
        prices[1] = order.sellAmount;
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0] = GPv2Trade.Data({
            sellTokenIndex: 0,
            buyTokenIndex: 1,
            receiver: order.receiver,
            sellAmount: order.sellAmount,
            buyAmount: order.buyAmount,
            validTo: order.validTo,
            appData: order.appData,
            feeAmount: order.feeAmount,
            flags: GPv2TradeEncoder.encodeFlags(order, GPv2Signing.Scheme.Eip1271),
            executedAmount: order.buyAmount,
            signature: abi.encodePacked(order.receiver, trade.signature)
        });
        GPv2Interaction.Data[][3] memory interactions;
        return abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions));
    }

    function _uid(GPv2Order.Data memory order) private view returns (bytes memory uid) {
        uid = abi.encodePacked(GPv2Order.hash(order, settlement.domainSeparator()), order.receiver, order.validTo);
    }

    function _assertRolledBack(Trade memory trade) private {
        assertEq(settlement.filledAmount(_uid(trade.order)), 0);
        assertEq(debt.balanceOf(borrower), DEBT);
        assertEq(aWeth.balanceOf(borrower), COLLATERAL);
        assertTrue(protector.quoteInputs().active);
    }

    function _assertFailedFill(Trade memory trade, uint256 proceeds, bytes memory reason) private {
        vm.expectRevert(reason);
        _fill(trade, proceeds);
        _assertRolledBack(trade);
    }
}

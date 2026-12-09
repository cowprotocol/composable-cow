// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {GPv2Trade} from "cowprotocol/contracts/libraries/GPv2Trade.sol";
import {GPv2Signing} from "cowprotocol/contracts/mixins/GPv2Signing.sol";
import {GPv2Order} from "cowprotocol/contracts/libraries/GPv2Order.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {ReserveConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";
import {DataTypes} from "aave-v3-origin/contracts/protocol/libraries/types/DataTypes.sol";
import {IHub} from "aave-v4/src/hub/interfaces/IHub.sol";
import {IGiverPositionManager} from "aave-v4/src/position-manager/interfaces/IGiverPositionManager.sol";
import {IPositionManagerBase} from "aave-v4/src/position-manager/interfaces/IPositionManagerBase.sol";
import {ITakerPositionManager} from "aave-v4/src/position-manager/interfaces/ITakerPositionManager.sol";
import {IPriceOracle} from "aave-v4/src/spoke/interfaces/IPriceOracle.sol";
import {ISpoke, IHubBase, ReserveFlags} from "aave-v4/src/spoke/interfaces/ISpoke.sol";
import {ReserveFlagsMap} from "aave-v4/src/spoke/libraries/ReserveFlagsMap.sol";

import {ICowSettlement, FlashLoanRouter} from "../../lib/flash-loan-router/src/FlashLoanRouter.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";
import {AaveV4PositionProtector} from "../../src/aave/AaveV4PositionProtector.sol";
import {AaveV4PositionProtectorFactory} from "../../src/aave/AaveV4PositionProtectorFactory.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {CoWProtocol} from "../helpers/CoWProtocol.t.sol";

contract AaveV4PositionProtectorTest is CoWProtocol {
    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;

    uint256 internal constant COLLATERAL = 0;
    uint256 internal constant DEBT = 1;
    uint256 internal constant OTHER_DEBT = 2;
    uint64 internal constant TRIGGER_HF = 1.1e18;
    uint64 internal constant TARGET_HF = 1.5e18;
    uint16 internal constant MAX_ORACLE_PRICE_DISCOUNT_BPS = 200;
    AavePositionProtection internal handler;
    FlashLoanRouter internal router;
    address internal borrower;
    address internal spoke;
    address internal hub;
    address internal giver;
    address internal taker;
    address internal lender;
    AaveV4PositionProtector internal protector;
    address internal predictedProtector;
    AaveV4PositionProtectorFactory internal factory;
    AaveV4PositionProtectorFactory.Dependencies internal deps;

    function setUp() public override {
        super.setUp();
        borrower = makeAddr("borrower");
        spoke = _mockAddress("spoke");
        giver = _mockAddress("giver");
        taker = _mockAddress("taker");
        lender = _mockAddress("lender");
        hub = _mockAddress("hub");

        _mockSpoke(spoke);
        _mockReserve(spoke, COLLATERAL, makeAddr("collateral"), 18, 2000e8);
        _mockReserve(spoke, DEBT, makeAddr("debt"), 6, 1e8);

        handler = new AavePositionProtection();
        ComposableCoW registry = new ComposableCoW(address(settlement));
        router = new FlashLoanRouter(ICowSettlement(address(settlement)));
        factory = new AaveV4PositionProtectorFactory();
        deps = AaveV4PositionProtectorFactory.Dependencies(
            handler,
            registry,
            settlement,
            IPool(lender),
            router,
            IGiverPositionManager(giver),
            ITakerPositionManager(taker)
        );
        predictedProtector = factory.predict(borrower, deps);
        vm.prank(borrower);
        protector = factory.deploy(deps);

        vm.mockCall(lender, abi.encodeCall(IPool.FLASHLOAN_PREMIUM_TOTAL, ()), abi.encode(5));
        _mockPositionAndRegister(spoke, COLLATERAL, DEBT, 1 ether, 1500e6);
    }

    function test_fuzz_success_factoryPredictsDistinctProtectorsAndReusesDeployments(address other) external {
        vm.assume(other != borrower && other != address(0));
        vm.prank(borrower);
        assertEq(address(factory.deploy(deps)), address(protector));

        address predicted = factory.predict(other, deps);
        assertTrue(predicted != address(protector));
        assertEq(predicted.code.length, 0);

        vm.prank(other);
        AaveV4PositionProtector second = factory.deploy(deps);

        assertEq(address(second), predicted);
        assertEq(second.borrower(), other);
        assertEq(factory.predict(borrower, deps), address(protector));
    }

    function test_success_newDependenciesDeployAnotherProtectorForSameBorrower() external {
        AaveV4PositionProtectorFactory.Dependencies memory updated = deps;
        updated.router = new FlashLoanRouter(ICowSettlement(address(settlement)));
        address predicted = factory.predict(borrower, updated);
        assertTrue(predicted != address(protector));
        vm.startPrank(borrower);
        assertEq(address(factory.deploy(updated)), predicted);
        assertEq(address(factory.deploy(updated)), predicted);
        assertEq(address(factory.deploy(deps)), address(protector));
        vm.stopPrank();
    }

    function test_success_changingSpokeAndPairUpdatesActiveProtector() external {
        assertEq(address(protector), predictedProtector);
        assertEq(protector.borrower(), borrower);
        vm.warp(block.timestamp + 1 days);
        IAavePositionProtector.PositionQuoteData memory oldInputs = protector.quoteInputs();
        assertTrue(oldInputs.canQuote);
        assertEq(oldInputs.config.market, spoke);

        // Replace the active rule with a pair on another Spoke.
        address nextSpoke = _mockAddress("second spoke");
        _mockSpoke(nextSpoke);
        _mockReserve(nextSpoke, DEBT, makeAddr("debt"), 6, 1e8);
        _mockReserve(nextSpoke, OTHER_DEBT, makeAddr("other debt"), 8, 2e8);
        _mockPositionAndRegister(nextSpoke, DEBT, OTHER_DEBT, 2000e6, 750e8);

        assertEq(address(protector), predictedProtector);

        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertTrue(inputs.active);
        assertTrue(inputs.canQuote);
        assertEq(protector.collateralReserveId(), DEBT);
        assertEq(protector.debtReserveId(), OTHER_DEBT);
        assertEq(inputs.config.market, nextSpoke);
        assertEq(address(inputs.config.collateralToken), makeAddr("debt"));
        assertEq(address(inputs.config.debtToken), makeAddr("other debt"));
        assertEq(inputs.flashLender, lender);
        assertEq(inputs.flashLoanFeeBps, 5);
        assertEq(inputs.position.debt, 750e8);
        assertEq(inputs.position.collateralBalance, 2000e6);
        assertEq(inputs.position.allowance, 200e6);
        assertEq(inputs.position.collateralDebitBuffer, 2);
        assertEq(inputs.collateralOraclePrice, 1e8);
        assertEq(inputs.debtOraclePrice, 2e8);
        assertEq(inputs.collateralDecimals, 6);
        assertEq(inputs.debtDecimals, 8);
    }

    function test_success_registryOffersOrderOnlyInsideAccountTriggerRange() external {
        vm.startPrank(borrower);
        protector.cancel();
        protector.registerProtection(ISpoke(spoke), COLLATERAL, DEBT, 1.2e18, 1.7e18, MAX_ORACLE_PRICE_DISCOUNT_BPS, 0);
        vm.stopPrank();
        ComposableCoW registry = protector.composableCoW();
        IConditionalOrder.ConditionalOrderParams memory params =
            IConditionalOrder.ConditionalOrderParams(handler, 0, "");
        bytes memory quote = abi.encode(
            AavePositionProtection.Quote(
                IERC20(makeAddr("collateral")),
                IERC20(makeAddr("debt")),
                0.01 ether,
                1e6,
                keccak256("app data"),
                uint32(block.timestamp + 5 minutes)
            )
        );
        ISpoke.UserAccountData memory account = ISpoke(spoke).getUserAccountData(borrower);
        bytes memory readAccount = abi.encodeCall(ISpoke.getUserAccountData, (borrower));
        account.healthFactor = 1.21e18;
        vm.mockCall(spoke, readAccount, abi.encode(account));

        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "position ineligible"));
        registry.getTradeableOrderWithSignature(address(protector), params, quote, new bytes32[](0));

        account.healthFactor = 1.2e18;
        vm.mockCall(spoke, readAccount, abi.encode(account));
        (GPv2Order.Data memory order,) =
            registry.getTradeableOrderWithSignature(address(protector), params, quote, new bytes32[](0));
        assertEq(order.receiver, address(protector));

        account.healthFactor = 1e18;
        vm.mockCall(spoke, readAccount, abi.encode(account));

        vm.expectRevert(abi.encodeWithSelector(IConditionalOrder.PollTryNextBlock.selector, "position ineligible"));
        registry.getTradeableOrderWithSignature(address(protector), params, quote, new bytes32[](0));
    }

    function test_revertWhen_IneligibleHealthFactor_accountRecoversAfterQuote() external {
        assertTrue(protector.quoteInputs().isTriggered);
        assertTrue(protector.quoteInputs().canQuote);
        bytes memory data = _settlementCallbackData(uint32(block.timestamp + 5 minutes));

        ISpoke.UserAccountData memory account = ISpoke(spoke).getUserAccountData(borrower);
        account.healthFactor = uint256(TRIGGER_HF) + 1;
        vm.mockCall(spoke, abi.encodeCall(ISpoke.getUserAccountData, (borrower)), abi.encode(account));

        assertFalse(protector.quoteInputs().isTriggered);
        assertFalse(protector.quoteInputs().canQuote);

        vm.expectRevert(
            abi.encodeWithSelector(IAavePositionProtector.IneligibleHealthFactor.selector, account.healthFactor)
        );
        _startLoan(data);
    }

    function test_revertWhen_InvalidOrderExpiry_orderExpiresNow() external {
        bytes memory data = _settlementCallbackData(uint32(block.timestamp));

        vm.expectRevert(IAavePositionProtector.InvalidOrderExpiry.selector);
        _startLoan(data);
    }

    function test_revertWhen_InvalidOrderExpiry_orderOutlivesRule() external {
        uint32 expiry = uint32(block.timestamp + 5 minutes);
        vm.startPrank(borrower);
        protector.cancel();
        protector.registerProtection(
            ISpoke(spoke), COLLATERAL, DEBT, TRIGGER_HF, TARGET_HF, MAX_ORACLE_PRICE_DISCOUNT_BPS, expiry
        );
        vm.stopPrank();
        bytes memory data = _settlementCallbackData(expiry + 1);

        vm.expectRevert(IAavePositionProtector.InvalidOrderExpiry.selector);
        _startLoan(data);
    }

    function test_revertWhen_BorrowerOnly_otherCallerCancelsOrRegisters() external {
        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        protector.cancel();

        vm.prank(borrower);
        protector.cancel();

        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        _registerReserves(spoke, COLLATERAL, DEBT);
    }

    function test_success_configRegistrationUpdatesPolicyOnlyForSelectedReserves() external {
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        settings.targetHF += 1;

        vm.expectRevert(IAavePositionProtector.BorrowerOnly.selector);
        protector.registerProtection(settings);

        vm.startPrank(borrower);
        protector.registerProtection(settings);
        assertEq(protector.quoteInputs().config.targetHF, settings.targetHF);
        vm.mockCall(spoke, abi.encodeCall(ISpoke.isPositionManager, (borrower, giver)), abi.encode(false));

        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        protector.registerProtection(settings);
        vm.mockCall(spoke, abi.encodeCall(ISpoke.isPositionManager, (borrower, giver)), abi.encode(true));
        settings.debtToken = settings.collateralToken;

        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        protector.registerProtection(settings);
        vm.stopPrank();
    }

    function test_fuzz_success_quoteReportsCurrentWithdrawalAllowance(uint256 allowance) external {
        _setWithdrawalAllowance(allowance);

        assertEq(protector.quoteInputs().position.allowance, allowance);
    }

    function test_success_borrowerCanCancelAtExpiry() external {
        IAavePositionProtector.PositionProtectionConfig memory settings = protector.quoteInputs().config;
        settings.expiry = uint32(block.timestamp + 1 hours);
        vm.startPrank(borrower);
        protector.registerProtection(settings);
        vm.warp(settings.expiry);
        protector.cancel();

        vm.expectRevert(IAavePositionProtector.InvalidRule.selector);
        protector.cancel();
        vm.stopPrank();
    }

    function test_success_expiredRuleCanBeReplaced() external {
        vm.startPrank(borrower);
        protector.cancel();
        uint32 expiry = uint32(block.timestamp + 2 hours);
        protector.registerProtection(
            ISpoke(spoke), COLLATERAL, DEBT, TRIGGER_HF, TARGET_HF, MAX_ORACLE_PRICE_DISCOUNT_BPS, expiry
        );
        vm.stopPrank();
        assertEq(protector.quoteInputs().position.allowance, 0.1 ether);
        assertEq(protector.quoteInputs().config.expiry, expiry);
        vm.warp(expiry + 1);
        assertFalse(protector.quoteInputs().active);
        vm.prank(borrower);
        _registerReserves(spoke, COLLATERAL, DEBT);
        assertTrue(protector.quoteInputs().active);
    }

    function test_success_borrowerCanApproveWithdrawalAfterRegistration() external {
        vm.startPrank(borrower);
        protector.cancel();
        _setWithdrawalAllowance(0);
        vm.mockCall(spoke, abi.encodeCall(ISpoke.isPositionManager, (borrower, taker)), abi.encode(false));

        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        _registerReserves(spoke, COLLATERAL, DEBT);
        vm.mockCall(spoke, abi.encodeCall(ISpoke.isPositionManager, (borrower, taker)), abi.encode(true));
        _registerReserves(spoke, COLLATERAL, DEBT);
        vm.stopPrank();
        assertTrue(protector.quoteInputs().active);
        assertFalse(protector.isOrderEligible());
        _setWithdrawalAllowance(0.01 ether);
        assertTrue(protector.quoteInputs().canQuote);
        assertTrue(protector.isOrderEligible());
    }

    function test_revertWhen_UnsupportedPosition_spokeIsUnregistered() external {
        vm.prank(borrower);
        protector.cancel();
        vm.mockCall(taker, abi.encodeCall(IPositionManagerBase.isSpokeRegistered, (spoke)), abi.encode(false));

        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        vm.prank(borrower);
        _registerReserves(spoke, COLLATERAL, DEBT);
    }

    function test_revertWhen_UnsupportedPosition_reservesShareUnderlying() external {
        _mockReserve(spoke, OTHER_DEBT, makeAddr("collateral"), 18, 2000e8);

        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        vm.prank(borrower);
        _registerReserves(spoke, COLLATERAL, OTHER_DEBT);
        assertEq(address(protector.quoteInputs().config.debtToken), makeAddr("debt"));
    }

    function test_revertWhen_UnsupportedPosition_collateralIsUnlisted() external {
        vm.prank(borrower);
        protector.cancel();
        _mockReserve(spoke, OTHER_DEBT, address(0), 18, 0);

        vm.expectRevert(IAavePositionProtector.UnsupportedPosition.selector);
        vm.prank(borrower);
        _registerReserves(spoke, OTHER_DEBT, DEBT);
    }

    function test_fuzz_success_quoteDisabledWhenManagerLosesAccess(bool useGiver, bool revokeBorrowerApproval)
        external
    {
        address manager = useGiver ? giver : taker;
        if (revokeBorrowerApproval) {
            vm.mockCall(spoke, abi.encodeCall(ISpoke.isPositionManager, (borrower, manager)), abi.encode(false));
        } else {
            vm.mockCall(manager, abi.encodeCall(IPositionManagerBase.isSpokeRegistered, (spoke)), abi.encode(false));
        }

        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertTrue(inputs.active);
        assertFalse(inputs.canQuote);
    }

    function test_success_quoteDisabledWhenSavedCollateralFactorIsZero() external {
        // The borrower's supply still uses a different config from the current reserve.
        ISpoke.UserPosition memory position;
        position.suppliedShares = 1 ether;
        position.dynamicConfigKey = 1;
        vm.mockCall(spoke, abi.encodeCall(ISpoke.getUserPosition, (COLLATERAL, borrower)), abi.encode(position));
        vm.mockCall(
            spoke,
            abi.encodeCall(ISpoke.getDynamicReserveConfig, (COLLATERAL, 1)),
            abi.encode(ISpoke.DynamicReserveConfig(0, 0, 0))
        );

        IAavePositionProtector.PositionQuoteData memory inputs = protector.quoteInputs();
        assertTrue(inputs.active);
        assertFalse(inputs.canQuote);
    }

    function test_success_frozenDebtAllowsQuotesButFrozenCollateralDisablesThem() external {
        _setReserveFlag(DEBT, ReserveFlagsMap.FROZEN_MASK);
        assertTrue(protector.quoteInputs().canQuote);
        _setReserveFlag(COLLATERAL, ReserveFlagsMap.FROZEN_MASK);
        assertFalse(protector.quoteInputs().canQuote);
    }

    function test_fuzz_success_quoteRequiresAvailableFlashLoan(bool active, bool paused, bool flashEnabled) external {
        DataTypes.ReserveConfigurationMap memory reserve;
        reserve.setActive(active);
        reserve.setPaused(paused);
        reserve.setFlashLoanEnabled(flashEnabled);
        vm.mockCall(lender, abi.encodeCall(IPool.getConfiguration, (makeAddr("debt"))), abi.encode(reserve));

        assertEq(protector.quoteInputs().canQuote, active && !paused && flashEnabled);
    }

    function test_fuzz_success_pausedReserveBlocksQuote(bool debtSide) external {
        _setReserveFlag(debtSide ? DEBT : COLLATERAL, ReserveFlagsMap.PAUSED_MASK);
        assertFalse(protector.quoteInputs().canQuote);
    }

    function test_fuzz_success_inactiveOrHaltedHubReserveBlocksQuote(bool debtSide, bool halted) external {
        uint256 id = debtSide ? DEBT : COLLATERAL;
        IHub.SpokeConfig memory cfg = IHub(hub).getSpokeConfig(id, spoke);
        cfg.active = halted;
        cfg.halted = halted;
        vm.mockCall(hub, abi.encodeCall(IHub.getSpokeConfig, (id, spoke)), abi.encode(cfg));
        assertFalse(protector.quoteInputs().canQuote);
    }

    function test_success_zeroDepositCapsAllowRepaymentAndWithdrawal() external {
        vm.mockCall(
            hub,
            abi.encodeCall(IHub.getSpokeConfig, (COLLATERAL, spoke)),
            abi.encode(IHub.SpokeConfig(1, 0, 0, true, false))
        );
        vm.mockCall(
            hub, abi.encodeCall(IHub.getSpokeConfig, (DEBT, spoke)), abi.encode(IHub.SpokeConfig(0, 0, 0, true, false))
        );
        assertTrue(protector.quoteInputs().canQuote);
        vm.mockCall(
            hub,
            abi.encodeCall(IHub.getSpokeConfig, (COLLATERAL, spoke)),
            abi.encode(IHub.SpokeConfig(0, 0, 0, true, false))
        );
        assertTrue(protector.quoteInputs().canQuote);
    }

    function _mockPositionAndRegister(
        address market,
        uint256 sellReserve,
        uint256 buyReserve,
        uint256 supplied,
        uint256 borrowed
    ) internal {
        ISpoke.Reserve memory collateral = ISpoke(market).getReserve(sellReserve);
        uint256 allowance = supplied / 10;

        ISpoke.UserAccountData memory account;
        account.healthFactor = TRIGGER_HF;
        account.activeCollateralCount = 1;
        account.borrowCount = 1;
        ISpoke.UserPosition memory position;
        position.suppliedShares = uint120(supplied);
        vm.mockCall(market, abi.encodeCall(ISpoke.getUserAccountData, (borrower)), abi.encode(account));
        vm.mockCall(
            market, abi.encodeCall(ISpoke.getUserReserveStatus, (sellReserve, borrower)), abi.encode(true, false)
        );
        vm.mockCall(
            market, abi.encodeCall(ISpoke.getUserReserveStatus, (buyReserve, borrower)), abi.encode(false, true)
        );
        vm.mockCall(market, abi.encodeCall(ISpoke.getUserPosition, (sellReserve, borrower)), abi.encode(position));
        vm.mockCall(market, abi.encodeCall(ISpoke.getUserTotalDebt, (buyReserve, borrower)), abi.encode(borrowed));
        vm.mockCall(market, abi.encodeCall(ISpoke.getUserSuppliedAssets, (sellReserve, borrower)), abi.encode(supplied));

        // Both managers are enabled, but only Taker has a withdrawal cap.
        vm.mockCall(market, abi.encodeCall(ISpoke.isPositionManager, (borrower, giver)), abi.encode(true));
        vm.mockCall(market, abi.encodeCall(ISpoke.isPositionManager, (borrower, taker)), abi.encode(true));
        vm.mockCall(
            taker,
            abi.encodeCall(ITakerPositionManager.withdrawAllowance, (market, sellReserve, borrower, address(protector))),
            abi.encode(allowance)
        );

        DataTypes.ReserveConfigurationMap memory configuration;
        configuration.setActive(true);
        configuration.setFlashLoanEnabled(true);
        address debtAsset = ISpoke(market).getReserve(buyReserve).underlying;
        vm.mockCall(lender, abi.encodeCall(IPool.getConfiguration, (debtAsset)), abi.encode(configuration));
        vm.mockCall(
            address(collateral.hub), abi.encodeCall(IHubBase.previewAddByShares, (collateral.assetId, 1)), abi.encode(2)
        );

        vm.prank(borrower);
        _registerReserves(market, sellReserve, buyReserve);
    }

    function _registerReserves(address market, uint256 sellReserve, uint256 buyReserve) internal {
        protector.registerProtection(
            ISpoke(market), sellReserve, buyReserve, TRIGGER_HF, TARGET_HF, MAX_ORACLE_PRICE_DISCOUNT_BPS, 0
        );
    }

    function _settlementCallbackData(uint32 validTo) internal returns (bytes memory) {
        bytes memory input = abi.encode(
            AavePositionProtection.Quote(
                IERC20(makeAddr("collateral")),
                IERC20(makeAddr("debt")),
                0.01 ether,
                1e6,
                keccak256("app data"),
                validTo
            )
        );
        (, bytes memory signature) = protector.composableCoW().getTradeableOrderWithSignature(
            address(protector), IConditionalOrder.ConditionalOrderParams(handler, 0, ""), input, new bytes32[](0)
        );

        // The router callback includes the signed trade the Protector must find.
        GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](1);
        trades[0].flags = uint256(GPv2Signing.Scheme.Eip1271) << 5;
        trades[0].signature = abi.encodePacked(address(protector), signature);
        return abi.encodePacked(uint256(0), ICowSettlement.settle.selector, abi.encode(uint256(0), uint256(0), trades));
    }

    function _startLoan(bytes memory data) internal {
        address debtToken = makeAddr("debt");
        vm.prank(address(router));
        protector.flashLoanAndCallBack(lender, debtToken, 1e6, data);
    }

    function _setWithdrawalAllowance(uint256 amount) internal {
        vm.mockCall(
            taker,
            abi.encodeCall(ITakerPositionManager.withdrawAllowance, (spoke, COLLATERAL, borrower, address(protector))),
            abi.encode(amount)
        );
    }

    function _setReserveFlag(uint256 id, uint8 flag) internal {
        ISpoke.Reserve memory reserve = ISpoke(spoke).getReserve(id);
        reserve.flags = ReserveFlags.wrap(ReserveFlags.unwrap(reserve.flags) | flag);
        vm.mockCall(spoke, abi.encodeCall(ISpoke.getReserve, (id)), abi.encode(reserve));
    }

    function _mockAddress(string memory label) internal returns (address target) {
        target = makeAddr(label);
        vm.etch(target, hex"00");
    }

    function _mockSpoke(address market) internal {
        vm.mockCall(giver, abi.encodeCall(IPositionManagerBase.isSpokeRegistered, (market)), abi.encode(true));
        vm.mockCall(taker, abi.encodeCall(IPositionManagerBase.isSpokeRegistered, (market)), abi.encode(true));
        vm.mockCall(market, abi.encodeCall(ISpoke.ORACLE, ()), abi.encode(market));
    }

    function _mockReserve(address market, uint256 id, address asset, uint8 decimals, uint256 price) internal {
        ISpoke.Reserve memory reserve;
        reserve.underlying = asset;
        reserve.hub = IHubBase(hub);
        reserve.assetId = uint16(id);
        reserve.decimals = decimals;
        vm.mockCall(market, abi.encodeCall(ISpoke.getReserve, (id)), abi.encode(reserve));
        vm.mockCall(
            market,
            abi.encodeCall(ISpoke.getDynamicReserveConfig, (id, 0)),
            abi.encode(ISpoke.DynamicReserveConfig(8250, 0, 0))
        );
        vm.mockCall(market, abi.encodeCall(IPriceOracle.getReservePrice, (id)), abi.encode(price));
        vm.mockCall(
            hub,
            abi.encodeCall(IHub.getSpokeConfig, (id, market)),
            abi.encode(IHub.SpokeConfig(type(uint40).max, 0, 0, true, false))
        );
    }
}

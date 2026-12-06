// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20 as CowToken} from "cowprotocol/contracts/interfaces/IERC20.sol";
import {IWETH} from "aave-v3-origin/contracts/helpers/interfaces/IWETH.sol";
import {IPool, DataTypes} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IPoolAddressesProviderRegistry} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProviderRegistry.sol";
import {IPriceOracleGetter} from "aave-v3-origin/contracts/interfaces/IPriceOracleGetter.sol";
import {ReserveConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";
import {UserConfiguration} from "aave-v3-origin/contracts/protocol/libraries/configuration/UserConfiguration.sol";
import {
    GPv2Interaction,
    GPv2Order,
    GPv2Settlement,
    GPv2Signing,
    GPv2Trade,
    IERC20 as SettlementToken
} from "cowprotocol/contracts/GPv2Settlement.sol";
import {Loan, IBorrower, IERC20 as LoanToken} from "../../lib/flash-loan-router/src/library/Loan.sol";
import {IFlashLoanRouter} from "../../lib/flash-loan-router/src/interface/IFlashLoanRouter.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";
import {AaveV3PositionProtector} from "../../src/aave/AaveV3PositionProtector.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {GPv2TradeEncoder} from "../vendored/GPv2TradeEncoder.sol";

interface IV3ForkCheats {
    function skip(bool skipTest) external;
    function expectPartialRevert(bytes4 selector) external;
}

/// @dev Set AAVE_V3_FORK_RPC to an archive endpoint to exercise the Ethereum V3 Core Pool.
abstract contract AaveV3DebtFirstFixture is Test {
    using UserConfiguration for DataTypes.UserConfigurationMap;

    using ReserveConfiguration for DataTypes.ReserveConfigurationMap;

    struct Fill {
        /// @notice Full BUY order returned by the registered handler.
        GPv2Order.Data order;
        /// @notice ERC-1271 signature payload for the Protector and this order.
        bytes signature;
        /// @notice CoW order UID used to verify the fill in Settlement.
        bytes uid;
    }

    GPv2Settlement internal constant SETTLEMENT = GPv2Settlement(payable(0x9008D19f58AAbD9eD0D60971565AA8510560ab41));
    IFlashLoanRouter internal constant ROUTER = IFlashLoanRouter(0x9da8B48441583a2b93e2eF8213aAD0EC0b392C69);
    ComposableCoW internal constant REGISTRY = ComposableCoW(0xfdaFc9d1902f4e0b84f65F49f244b32b31013b74);
    uint256 internal constant VARIABLE = uint256(DataTypes.InterestRateMode.VARIABLE);
    IPool internal POOL = IPool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    IPoolAddressesProviderRegistry internal PROVIDERS =
        IPoolAddressesProviderRegistry(0xbaA999AC55EAce41CcAE355c77809e68Bb345170);
    IERC20 internal WETH = IERC20(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    IERC20 internal USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    address internal SOLVER = 0x95480d3f27658E73b2785D30beb0c847D78294c7;
    uint256 internal DEBT = 92e6;
    uint256 internal PRINCIPAL = 60e6;
    AavePositionProtection internal handler;
    AaveV3PositionProtector internal protector;
    IERC20 internal aWeth;
    IERC20 internal variableUsdc;
    address internal borrower;
    uint256 internal buy;
    uint256 internal fairSell;
    uint256 internal sellLimit;
    uint192 internal cap;
    bool internal forkEnabled;
    uint64 internal trigger = 1.1 ether;
    uint64 internal targetHF = 1.5 ether;
    uint256 internal initialHF = 1.095 ether;
    uint256 internal maxSupply;
    uint32 internal ruleLifetime = 1 hours;

    modifier onFork() {
        IV3ForkCheats(address(vm)).skip(!forkEnabled);
        _;
    }

    function test_V3FullBuyRedeemsAuthorizedATokens() external onFork {
        Fill memory fill = _preview(targetHF);
        uint256 collateralBefore = aWeth.balanceOf(borrower);
        uint256 debtBefore = variableUsdc.balanceOf(borrower);
        uint256 allowanceBefore = aWeth.allowance(borrower, address(protector));
        uint256 spent = fairSell * 98 / 100;
        assertTrue(protector.quoteInputs().canQuote);
        _assertNoResidue();
        assertEq(SETTLEMENT.filledAmount(fill.uid), 0);

        vm.expectCall(address(POOL), abi.encodeCall(IPool.repay, (address(USDC), PRINCIPAL, VARIABLE, borrower)));
        vm.expectCall(address(aWeth), abi.encodeCall(IERC20.transferFrom, (borrower, address(protector), sellLimit)));
        vm.expectCall(address(POOL), abi.encodeCall(IPool.withdraw, (address(WETH), sellLimit, address(protector))));
        _settle(fill, spent);

        assertEq(SETTLEMENT.filledAmount(fill.uid), buy);
        assertApproxEqAbs(debtBefore - variableUsdc.balanceOf(borrower), PRINCIPAL, 2);
        assertApproxEqAbs(collateralBefore - aWeth.balanceOf(borrower), spent, 10);
        assertLe(allowanceBefore - aWeth.allowance(borrower, address(protector)), cap);
        assertGe(_healthFactor(), targetHF);
        emit log_named_decimal_uint("Opening debt (USDC)", debtBefore, 6);
        emit log_named_decimal_uint("Repaid (USDC)", PRINCIPAL, 6);
        emit log_named_decimal_uint("Sale cap (WETH)", cap, 18);
        emit log_named_decimal_uint("Final HF", _healthFactor(), 18);
        assertFalse(REGISTRY.singleOrders(address(protector), REGISTRY.hash(_params())));
        _assertNoResidue();
    }

    function setUp() public {
        if (!_selectFork()) return;
        forkEnabled = true;
        assertTrue(ROUTER.settlementAuthentication().isSolver(SOLVER));
        if (borrower == address(0)) borrower = makeAddr("debt-first V3 borrower");
        handler = new AavePositionProtection();
        protector = new AaveV3PositionProtector(handler, REGISTRY, POOL, ROUTER, borrower, PROVIDERS);
        aWeth = IERC20(POOL.getReserveAToken(address(WETH)));
        variableUsdc = IERC20(POOL.getReserveVariableDebtToken(address(USDC)));
        IPriceOracleGetter oracle = IPriceOracleGetter(POOL.ADDRESSES_PROVIDER().getPriceOracle());
        uint256 wethPrice = oracle.getAssetPrice(address(WETH));
        uint256 usdcPrice = oracle.getAssetPrice(address(USDC));
        uint256 threshold = POOL.getConfiguration(address(WETH)).getLiquidationThreshold();
        if (maxSupply != 0) {
            DEBT = maxSupply * wethPrice * threshold * 1e6 / (usdcPrice * 10_000 * initialHF);
            PRINCIPAL = DEBT / 4;
        }
        buy = PRINCIPAL + (PRINCIPAL * POOL.FLASHLOAN_PREMIUM_TOTAL() + 5000) / 10_000;
        fairSell = buy * usdcPrice * 1e18 / (1e6 * wethPrice);
        sellLimit = fairSell * 104 / 100;
        cap = uint192(sellLimit + 10);
        uint256 supply =
            maxSupply == 0 ? DEBT * usdcPrice * 10_000 * initialHF / (1e6 * wethPrice * threshold) : maxSupply;

        vm.deal(borrower, supply);
        vm.startPrank(borrower);
        IWETH(address(WETH)).deposit{value: supply}();
        WETH.approve(address(POOL), supply);
        POOL.supply(address(WETH), supply, borrower, 0);
        POOL.borrow(address(USDC), DEBT, VARIABLE, 0, borrower);
        aWeth.approve(address(protector), cap);
        vm.stopPrank();
        assertEq(POOL.getUserEMode(borrower), 0);
        DataTypes.UserConfigurationMap memory config = POOL.getUserConfiguration(borrower);
        assertTrue(config.isUsingAsCollateralOne() && config.isBorrowingOne());
        assertApproxEqAbs(_healthFactor(), initialHF, 0.001 ether);
        // The local test acts as the solver's liquidity source. All protocol calls use deployed contracts.
        deal(address(USDC), address(SETTLEMENT), USDC.balanceOf(address(SETTLEMENT)) + buy);
    }

    function _selectFork() internal virtual returns (bool);

    function _preview(uint64 target) internal returns (Fill memory fill) {
        IAavePositionProtector.PositionProtectionConfig memory settings =
            IAavePositionProtector.PositionProtectionConfig(address(POOL), WETH, trigger, USDC, target, 200);
        vm.prank(borrower);
        protector.registerProtection(settings, cap, uint32(block.timestamp + ruleLifetime));
        string memory adapter = Strings.toHexString(address(protector));
        string memory appData = string.concat(
            '{"metadata":{"flashloan":{"liquidityProvider":"',
            Strings.toHexString(address(POOL)),
            '","protocolAdapter":"',
            adapter,
            '","receiver":"',
            adapter,
            '","token":"',
            Strings.toHexString(address(USDC)),
            '","amount":"',
            Strings.toString(PRINCIPAL),
            '"}},"version":"1.15.0"}'
        );
        bytes memory quote = abi.encode(
            AavePositionProtection.Quote(
                CowToken(address(WETH)),
                CowToken(address(USDC)),
                sellLimit,
                buy,
                keccak256(bytes(appData)),
                uint32(block.timestamp + 300)
            )
        );
        (fill.order, fill.signature) =
            REGISTRY.getTradeableOrderWithSignature(address(protector), _params(), quote, new bytes32[](0));
        assertEq(fill.order.kind, GPv2Order.KIND_BUY);
        assertFalse(fill.order.partiallyFillable);
        fill.uid = new bytes(56);
        GPv2Order.packOrderUidParams(
            fill.uid, GPv2Order.hash(fill.order, SETTLEMENT.domainSeparator()), address(protector), fill.order.validTo
        );
    }

    function _settle(Fill memory fill, uint256 spent) internal {
        GPv2Order.Data memory order = fill.order;
        SettlementToken[] memory tokens = new SettlementToken[](2);
        tokens[0] = order.sellToken;
        tokens[1] = order.buyToken;
        uint256[] memory prices = new uint256[](2);
        prices[0] = order.buyAmount;
        prices[1] = spent;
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
            signature: abi.encodePacked(address(protector), fill.signature)
        });
        GPv2Interaction.Data[][3] memory interactions;
        Loan.Data[] memory loans = new Loan.Data[](1);
        loans[0] = Loan.Data(PRINCIPAL, IBorrower(address(protector)), address(POOL), LoanToken(address(USDC)));
        vm.prank(SOLVER);
        ROUTER.flashLoanAndSettle(loans, abi.encodeCall(GPv2Settlement.settle, (tokens, prices, trades, interactions)));
    }

    function _assertRollback(Fill memory fill, uint256 spent, bytes4 selector) internal {
        uint256 collateralBefore = aWeth.balanceOf(borrower);
        uint256 debtBefore = variableUsdc.balanceOf(borrower);
        uint256 settlementBefore = USDC.balanceOf(address(SETTLEMENT));
        uint256 allowanceBefore = aWeth.allowance(borrower, address(protector));
        if (selector == bytes4(keccak256("Error(string)"))) {
            vm.expectRevert(abi.encodeWithSignature("Error(string)", "Settlement reverted"));
        } else {
            IV3ForkCheats(address(vm)).expectPartialRevert(selector);
        }
        _settle(fill, spent);
        vm.clearMockedCalls();
        assertEq(aWeth.balanceOf(borrower), collateralBefore);
        assertEq(variableUsdc.balanceOf(borrower), debtBefore);
        assertEq(aWeth.allowance(borrower, address(protector)), allowanceBefore);
        assertEq(USDC.balanceOf(address(SETTLEMENT)), settlementBefore);
        assertEq(SETTLEMENT.filledAmount(fill.uid), 0);
        assertTrue(REGISTRY.singleOrders(address(protector), REGISTRY.hash(_params())));
        _assertNoResidue();
    }

    function _assertNoResidue() internal {
        assertEq(aWeth.balanceOf(address(protector)), 0);
        assertEq(WETH.balanceOf(address(protector)), 0);
        assertEq(USDC.balanceOf(address(protector)), 0);
        assertEq(WETH.allowance(address(protector), address(SETTLEMENT.vaultRelayer())), 0);
        assertEq(WETH.allowance(address(protector), address(POOL)), 0);
        assertEq(USDC.allowance(address(protector), address(POOL)), 0);
    }

    function _healthFactor() internal view returns (uint256 hf) {
        (,,,,, hf) = POOL.getUserAccountData(borrower);
    }

    function _params() internal view returns (IConditionalOrder.ConditionalOrderParams memory) {
        return IConditionalOrder.ConditionalOrderParams(handler, bytes32(0), "");
    }
}

contract AaveV3DebtFirstForkTest is AaveV3DebtFirstFixture {
    function test_V3MissingFillAfterSettlementRollsBack() external onFork {
        Fill memory fill = _preview(1.5 ether);
        // Make only the UID getter return zero while the actual trade and transfers still execute.
        vm.mockCall(
            address(SETTLEMENT), abi.encodeWithSignature("filledAmount(bytes)", fill.uid), abi.encode(uint256(0))
        );
        vm.expectCall(address(SETTLEMENT), abi.encodePacked(GPv2Settlement.settle.selector));
        _assertRollback(fill, fairSell, IAavePositionProtector.InvalidLoan.selector);
    }

    function test_V3ShortSettlementPayoutRollsBack() external onFork {
        Fill memory fill = _preview(1.5 ether);
        deal(address(USDC), address(SETTLEMENT), buy - 1);
        vm.expectCall(address(POOL), abi.encodeCall(IPool.repay, (address(USDC), PRINCIPAL, VARIABLE, borrower)));
        vm.expectCall(address(POOL), abi.encodeCall(IPool.withdraw, (address(WETH), sellLimit, address(protector))));
        _assertRollback(fill, fairSell, bytes4(keccak256("Error(string)")));
    }

    function test_V3OracleFloorMissRollsBack() external onFork {
        _assertRollback(_preview(1.5 ether), sellLimit, IAavePositionProtector.PriceBelowOracleFloor.selector);
    }

    function test_V3TargetMissRollsBack() external onFork {
        _assertRollback(_preview(2 ether), fairSell, IAavePositionProtector.TargetHealthFactorMissed.selector);
    }

    function test_V3UncoveredPremiumRollsBack() external onFork {
        Fill memory fill = _preview(1.5 ether);
        uint128 higherPremium = POOL.FLASHLOAN_PREMIUM_TOTAL() + 1;
        vm.prank(POOL.ADDRESSES_PROVIDER().getPoolConfigurator());
        POOL.updateFlashloanPremium(higherPremium);
        _assertRollback(fill, fairSell, IAavePositionProtector.InvalidLoan.selector);
    }

    function _selectFork() internal override returns (bool) {
        string memory rpc = vm.envOr("AAVE_V3_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) return false;
        vm.createSelectFork(rpc, 26_499_241);
        assertEq(block.chainid, 1);
        return true;
    }
}

contract AaveV3BaseForkTest is AaveV3DebtFirstFixture {
    function _selectFork() internal override returns (bool) {
        string memory rpc = vm.envOr("AAVE_V3_BASE_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) return false;
        vm.createSelectFork(rpc, 65_569_638);
        assertEq(block.chainid, 8453);
        POOL = IPool(0xA238Dd80C259a72e81d7e4664a9801593F98d1c5);
        PROVIDERS = IPoolAddressesProviderRegistry(0x2f6571d3Eb9a4e350C68C36bCD2afe39530078E2);
        WETH = IERC20(0x4200000000000000000000000000000000000006);
        USDC = IERC20(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        SOLVER = 0xb222da0155640eB2f604164d4a3684139dcC1f95;
        borrower = vm.envOr("AAVE_BASE_TEST_BORROWER", makeAddr("Base test borrower"));
        maxSupply = 0.03 ether;
        initialHF = 1.8 ether;
        trigger = 1.85 ether;
        targetHF = 2 ether;
        ruleLifetime = 20 minutes;
        return true;
    }
}

// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {AaveV4ForkFixture} from "./AaveV4PositionProtector.fork.t.sol";
import {IAavePositionProtector} from "../../src/aave/interfaces/IAavePositionProtector.sol";
import {GPv2Order, IERC20} from "cowprotocol/contracts/GPv2Settlement.sol";

interface IPoolReserves {
    function getReserveAToken(address asset) external view returns (address);
}

/// Run with node test/aave/watchtowerFork.cjs. Each batch of reads starts from the same position.
contract WatchtowerV4ForkTest is AaveV4ForkFixture {
    uint64 internal target;
    uint192 internal cap;

    function setUp() public {
        if (!vm.envExists("WATCHTOWER_TARGET")) return;
        _setUpFork(vm.envString("AAVE_V4_FORK_RPC"), 26_499_241);
        target = uint64(vm.envUint("WATCHTOWER_TARGET"));
        cap = target == 1.7 ether ? uint192(0.05 ether) : WITHDRAW_CAP;
        vm.prank(borrower);
        TAKER.approveWithdraw(address(SPOKE), WETH_ID, address(protector), cap);
        _registerProtection(target, DISCOUNT_BPS);
        if (vm.envOr("WATCHTOWER_WITHDRAW", false)) _withdraw();
        assertEq(SPOKE.getUserAccountData(borrower).activeCollateralCount, 2);
        assertEq(SPOKE.getUserAccountData(borrower).borrowCount, 2);
        assertTrue(protector.quoteInputs().needsProtection);
    }

    function test_watchtowerOrder() external onFork {
        bytes memory calls = vm.envOr("WATCHTOWER_CALLS", bytes(""));
        if (calls.length != 0) return _read(calls);
        bytes memory quote = vm.envOr("WATCHTOWER_QUOTE", bytes(""));
        if (quote.length == 0) {
            emit log_named_address("Protector", address(protector));
            emit log_named_address("Handler", address(orderParams.handler));
            emit log_named_address("Registry", address(REGISTRY));
            emit log_named_address("Settlement", address(SETTLEMENT));
            emit log_named_bytes32("Codehash", address(protector).codehash);
            emit log_named_uint("Quote timestamp", block.timestamp);
            emit log_named_uint("Block", block.number);
            return;
        }
        Fill memory fill = _orderFromQuote(quote);
        assertEq(fill.order.kind, GPv2Order.KIND_BUY);
        assertFalse(fill.order.partiallyFillable);
        emit log_named_bytes("Order UID", fill.uid);
        fill.spent = fill.order.sellAmount;
        uint256 principal = vm.envUint("WATCHTOWER_PRINCIPAL");
        if (vm.envOr("WATCHTOWER_STALE", false)) {
            _withdraw();
            _assertRejected(fill, principal, IAavePositionProtector.TargetHealthFactorMissed.selector);
        } else if (vm.envOr("WATCHTOWER_LOWER_CAP", false)) {
            vm.prank(borrower);
            TAKER.approveWithdraw(address(SPOKE), WETH_ID, address(protector), uint192(fill.spent - 1));
            _assertRejected(fill, principal, IAavePositionProtector.InsufficientCollateralAllowance.selector);
        } else {
            _checkFill(fill, principal);
        }
    }

    function _read(bytes memory request) private {
        (address[] memory targets, bytes[] memory calls) = abi.decode(request, (address[], bytes[]));
        for (uint256 i; i < calls.length; ++i) {
            // Empty calldata represents the provider's getCode request.
            if (calls[i].length == 0) {
                emit log_named_bytes("Reply", targets[i].code);
                continue;
            }
            (bool ok, bytes memory reply) = targets[i].staticcall(calls[i]);
            if (!ok) {
                assembly {
                    revert(add(reply, 32), mload(reply))
                }
            }
            emit log_named_bytes("Reply", reply);
        }
    }

    function _withdraw() private {
        vm.prank(borrower);
        SPOKE.withdraw(WETH_ID, 0.007 ether, borrower);
    }

    function _assertRejected(Fill memory fill, uint256 principal, bytes4 reason) private {
        uint256 collateral = SPOKE.getUserSuppliedAssets(WETH_ID, borrower);
        uint256 debt = SPOKE.getUserTotalDebt(USDC_ID, borrower);
        uint256 allowance = TAKER.withdrawAllowance(address(SPOKE), WETH_ID, borrower, address(protector));
        uint256 settlementBalance = USDC.balanceOf(address(SETTLEMENT));

        vm.expectPartialRevert(reason);
        _settle(fill, principal);
        assertTrue(REGISTRY.singleOrders(address(protector), REGISTRY.hash(orderParams)));
        assertEq(SETTLEMENT.filledAmount(fill.uid), 0);
        assertEq(SPOKE.getUserSuppliedAssets(WETH_ID, borrower), collateral);
        assertEq(SPOKE.getUserTotalDebt(USDC_ID, borrower), debt);
        assertEq(TAKER.withdrawAllowance(address(SPOKE), WETH_ID, borrower, address(protector)), allowance);
        assertEq(USDC.balanceOf(address(SETTLEMENT)), settlementBalance);
        _assertBalancesAndAllowances();
        emit log_named_bytes("Reverted", abi.encodePacked(reason));
    }

    function _checkFill(Fill memory fill, uint256 principal) private {
        address lenderCash = IPoolReserves(address(LENDER)).getReserveAToken(address(USDC));
        uint256 cash = USDC.balanceOf(lenderCash);
        uint256 weth = SPOKE.getUserSuppliedAssets(WETH_ID, borrower);
        emit log_named_uint("Initial Spoke health factor (wad)", SPOKE.getUserAccountData(borrower).healthFactor);
        uint256 usdc = SPOKE.getUserTotalDebt(USDC_ID, borrower);
        uint256 wstETH = SPOKE.getUserSuppliedShares(WSTETH_ID, borrower);
        uint256 gho = SPOKE.getUserTotalDebt(GHO_ID, borrower);

        uint256 spent = fill.spent;
        _settle(fill, principal);
        uint256 debit = weth - SPOKE.getUserSuppliedAssets(WETH_ID, borrower);
        uint256 repaid = usdc - SPOKE.getUserTotalDebt(USDC_ID, borrower);
        uint256 finalHF = SPOKE.getUserAccountData(borrower).healthFactor;
        assertEq(SETTLEMENT.filledAmount(fill.uid), fill.order.buyAmount);
        assertEq(SPOKE.getUserSuppliedShares(WSTETH_ID, borrower), wstETH);
        assertEq(SPOKE.getUserTotalDebt(GHO_ID, borrower), gho);
        assertEq(IERC20(SPOKE.getReserve(WSTETH_ID).underlying).balanceOf(borrower), 0);
        assertEq(IERC20(SPOKE.getReserve(GHO_ID).underlying).balanceOf(borrower), 25 ether);
        assertApproxEqAbs(debit, spent, 10);
        assertLe(debit, cap);
        assertApproxEqAbs(repaid, principal, 3);
        assertGe(finalHF, target);
        assertEq(USDC.balanceOf(lenderCash) - cash, fill.order.buyAmount - principal);
        emit log_named_uint("WETH debited (wei)", debit);
        emit log_named_uint("WETH sold (wei)", spent);
        emit log_named_uint("USDC bought (base units)", fill.order.buyAmount);
        emit log_named_uint("USDC debt repaid (base units)", repaid);
        emit log_named_uint("USDC lender premium (base units)", USDC.balanceOf(lenderCash) - cash);
        emit log_named_uint("Final Spoke health factor (wad)", finalHF);
        _assertBalancesAndAllowances();
    }

    function _assertBalancesAndAllowances() private view {
        assertEq(WETH.allowance(address(protector), address(SETTLEMENT.vaultRelayer())), 0);
        assertEq(USDC.allowance(address(protector), address(GIVER)), 0);
        assertEq(USDC.allowance(address(protector), address(LENDER)), 0);
        assertEq(WETH.allowance(address(protector), address(GIVER)), 0);
        assertEq(WETH.balanceOf(address(protector)), 0);
        assertEq(USDC.balanceOf(address(protector)), 0);
    }
}

# Test Aave repayments locally

Set `ETH_RPC_URL` or `RPC_URL_1` to an Ethereum archive endpoint. From the contracts repo, run

```sh
python3 test/aave/integration/fork.py
```

The runner builds your local Solidity changes and downloads [Watchtower #263](https://github.com/cowprotocol/watch-tower/pull/263) and [Services #5493](https://github.com/cowprotocol/services/pull/5493) at pinned commits. It takes a few minutes. Add `--quick` to skip Rust and the Autopilot filters.

You'll need Python 3.9+, Git, Forge and Anvil, Node 24, Yarn 1 and stable Rust with Cargo. The runner uses Ethereum block 26,500,000. All trades run on Anvil with a simulated Orderbook and solver. No auction runs and you don't need a wallet key.

## What to look for

On both V3 and V4, the borrower starts with 0.100 WETH and 100.000 USDC in debt. The trigger is 1.200 and the target is 2.000.

| Action | Health factor | Expected behavior |
|---|---:|---|
| Register protection | 1.430 | Watchtower waits. |
| Withdraw 0.020 WETH | 1.144 | Watchtower submits one BUY. The test Orderbook drops the reply on purpose. |
| Fill 8.004 USDC and restart Watchtower | 1.170 | Watchtower finds the fill on chain and keeps the same order ID. |
| Fill the remainder | 2.046 | Watchtower clears the order and sends no replacement. |

The log rounds amounts to three decimals. The test checks the original amounts. An allowance error is expected when the test revokes permission before the second fill.

The V4 cases also check an exact 20.000 USDC repayment that finishes below target, a portfolio with wstETH and GHO, and a BUY priced from a SELL estimate. Withdrawing another 0.007 WETH after signing should block settlement and make a fresh quote return `PAIR_UNREACHABLE`.

The run ends with `All 7 scenarios complete.` A failed check stops the run and returns a nonzero exit code.

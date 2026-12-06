// Build Watchtower with yarn build, then run node test/aave/watchtowerFork.cjs here.
// Set AAVE_V4_FORK_RPC to an Ethereum archive endpoint and WATCHTOWER_DIR to the
// built checkout if it is outside the default sibling directory ../watch-tower.
const assert = require("node:assert/strict");
const path = require("node:path");
const { execFileSync } = require("node:child_process");
const { createRequire } = require("node:module");
const contractsDir = path.resolve(__dirname, "../..");
const watchtower = createRequire(
  path.resolve(
    process.env.WATCHTOWER_DIR || path.join(contractsDir, "../watch-tower"),
    "package.json"
  )
);
const { ethers } = watchtower("ethers");
const { setGlobalAdapter } = watchtower("@cowprotocol/cow-sdk");
const { EthersV5Adapter } = watchtower("@cowprotocol/sdk-ethers-v5-adapter");
const { quoteAaveProtection, encodeProtectionQuote } = watchtower(
  "./dist/src/domain/aave/quote"
);
const abi = new ethers.utils.Interface(
  watchtower("./abi/AavePositionProtector.json")
);
const fixtureFee = 30_000_000_000_000n;

function fork(test, input = "") {
  assert(process.env.AAVE_V4_FORK_RPC, "AAVE_V4_FORK_RPC is required");
  const env = { ...process.env };
  delete env.SC608_FORK_QUOTE;
  if (input) env.SC608_FORK_QUOTE = input;
  const output = execFileSync(
    "forge",
    [
      "test",
      "--offline",
      "--match-contract",
      "AaveV4DebtFirstForkTest",
      "--match-test",
      test,
      "-vv",
    ],
    {
      cwd: contractsDir,
      env,
      encoding: "utf8",
    }
  );
  assert(output.includes("[PASS] " + test + "()"), test + " did not run");
  return output;
}

function snapshots(output) {
  return Array.from(
    output.matchAll(
      /quoteInputsV4: (0x[0-9a-f]+)\s+Protector: (0x\w+)\s+Quote timestamp: (\d+)/g
    ),
    ([, result, protector, timestamp]) => {
      const v = abi.decodeFunctionResult("quoteInputsV4", result);
      return {
        protector,
        validTo: Number(timestamp) + 300,
        inputs: Object.assign({}, v.inputs, {
          portfolio: {
            otherAdjustedCollateral: v.otherAdjustedCollateral.toBigInt(),
            otherDebt: v.otherDebt.toBigInt(),
            debtRoundingBuffer: v.debtRoundingBuffer.toBigInt(),
            collateralLiquidity: v.collateralLiquidity.toBigInt(),
            triggered: v.triggered,
            borrower: v.positionOwner,
          },
        }),
      };
    }
  );
}

// Quote locally at the pinned Aave oracle rate, plus a fixed fee. Settlement uses the contracts on the fork.
async function price(
  { protector, validTo, inputs },
  forceSellFallback = false
) {
  const weth =
    inputs.debtOraclePrice.toBigInt() *
    10n ** BigInt(inputs.collateralDecimals);
  const usdc =
    inputs.collateralOraclePrice.toBigInt() *
    10n ** BigInt(inputs.debtDecimals);
  const sides = [];
  const api = {
    async getQuote(request) {
      sides.push(request.kind);
      let buy, sell;
      if (request.kind === "buy") {
        if (forceSellFallback) throw new Error("NoLiquidity");
        buy = BigInt(request.buyAmountAfterFee);
        sell = (buy * weth + usdc - 1n) / usdc;
      } else {
        assert.equal(request.kind, "sell");
        sell = BigInt(request.sellAmountBeforeFee) - fixtureFee;
        buy = (sell * usdc) / weth;
      }
      return {
        id: 1,
        from: protector,
        quote: {
          ...request,
          buyAmount: buy.toString(),
          sellAmount: sell.toString(),
          feeAmount: fixtureFee.toString(),
        },
      };
    },
  };
  const quote = await quoteAaveProtection(api, protector, validTo, inputs);
  if (forceSellFallback) {
    assert.deepEqual(sides, ["buy", "sell"]);
    assert.equal(quote.quoteId, undefined);
  }
  return quote;
}

async function verifyFill(
  fillTest,
  trigger,
  target,
  forceSellFallback = false
) {
  const [position] = snapshots(fork(fillTest));
  const triggerHF = ethers.utils.parseEther(trigger).toBigInt();
  const targetHF = ethers.utils.parseEther(target).toBigInt();
  assert.equal(position.inputs.config.triggerHF.toBigInt(), triggerHF);
  assert.equal(position.inputs.config.targetHF.toBigInt(), targetHF);
  assert(position.inputs.portfolio.triggered);

  const quote = await price(position, forceSellFallback);
  assert.equal(quote.ok, true, quote.reason);
  assert(quote.projectedHealthFactor >= targetHF);
  assert.equal(quote.order.kind, "buy");
  assert.equal(quote.order.partiallyFillable, false);
  const input = encodeProtectionQuote({
    ...quote.order,
    appDataSuffix: quote.appDataSuffix,
    loanPrincipal: quote.loanPrincipal,
  });
  const fill = fork(fillTest, input);
  const measurements = Object.fromEntries(
    [
      ...fill.matchAll(
        /^  (.+? \((?:wei|base units|wad)\)|Filled UID): (\w+)$/gm
      ),
    ].map(([, k, v]) => [k, v])
  );
  assert.equal(measurements["WETH sold (wei)"], quote.order.sellAmount);
  assert.equal(measurements["USDC bought (base units)"], quote.order.buyAmount);
  assert(
    BigInt(measurements["Initial Spoke health factor (wad)"]) <= triggerHF
  );
  assert(
    BigInt(measurements["WETH debited (wei)"]) <=
      position.inputs.allowance.toBigInt()
  );
  assert(
    BigInt(measurements["Final Spoke health factor (wad)"]) >=
      quote.projectedHealthFactor
  );
  return {
    triggerHealthFactorWad: String(triggerHF),
    targetHealthFactorWad: String(targetHF),
    flashPrincipalUsdcBaseUnits: quote.loanPrincipal,
    projectedHealthFactorWad: String(quote.projectedHealthFactor),
    ...measurements,
  };
}

async function main() {
  setGlobalAdapter(
    new EthersV5Adapter({
      provider: new ethers.providers.StaticJsonRpcProvider(undefined, 1),
    })
  );
  const fill = await verifyFill(
    "test_MultiAssetSelectedPairFill",
    "1.2",
    "1.4"
  );
  const higherTarget = await verifyFill(
    "test_MultiAssetTrigger120Target170",
    "1.2",
    "1.7"
  );
  const sellFallback = await verifyFill(
    "test_MultiAssetTrigger120Target170",
    "1.2",
    "1.7",
    true
  );
  const [before, after] = snapshots(
    fork("test_MultiAssetWithdrawalAfterQuote")
  );
  assert.equal((await price(before)).ok, true);
  const afterWithdrawal = await price(after);
  assert.equal(afterWithdrawal.code, "PAIR_UNREACHABLE");
  console.log(
    JSON.stringify(
      {
        forkBlock: 26499241,
        simulatedSolverFeeWei: String(fixtureFee),
        pair: "WETH → USDC",
        untouched: ["wstETH supplied shares", "GHO debt"],
        ...fill,
        higherTarget,
        sellFallback,
        afterWithdrawal: afterWithdrawal.reason,
      },
      null,
      2
    )
  );
}
main().catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});

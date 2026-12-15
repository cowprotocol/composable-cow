// Build Watchtower with yarn build. Set WATCHTOWER_DIR to that checkout and
// AAVE_V4_FORK_RPC to an Ethereum archive endpoint, then run node test/aave/watchtowerFork.cjs.
const assert = require("node:assert/strict");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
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

const { quoteAaveProtection } = watchtower("./dist/src/domain/aave/quote");
const { prepareAaveOrder, encodeProtectionQuote } = watchtower(
  "./dist/src/domain/aave/preview"
);
const { validSignature } = watchtower("./dist/src/domain/aave/savedOrder");
const { readAaveQuoteInputs } = watchtower("./dist/src/domain/aave/market");
const { AaveVersion } = watchtower("./dist/src/domain/aave/types");
const { AavePositionProtector__factory, ComposableCoW__factory } =
  watchtower("./dist/src/types");
const { computeOrderUid } = watchtower("@cowprotocol/contracts");
const fixtureFee = 30_000_000_000_000n;
const block = 26499241;
const coder = ethers.utils.defaultAbiCoder;

function fork(fixture, data = {}) {
  assert(process.env.AAVE_V4_FORK_RPC, "AAVE_V4_FORK_RPC is required");
  const env = { ...process.env };
  for (const key of Object.keys(env))
    if (key.startsWith("WATCHTOWER_")) delete env[key];
  Object.assign(env, fixture, data);
  const result = spawnSync(
    "forge",
    [
      "test",
      "--root",
      ".",
      "--offline",
      "--match-test",
      "test_watchtowerOrder",
      "-vv",
    ],
    {
      cwd: contractsDir,
      env,
      encoding: "utf8",
      maxBuffer: 4 * 1024 * 1024,
    }
  );
  assert(
    result.status === 0 &&
      result.stdout.includes("[PASS] test_watchtowerOrder()"),
    "Fork failure: " +
      (result.error?.message ||
        result.stdout?.match(/^.*(?:FAIL|Error).*$/m)?.[0] ||
        "check Forge and the archive RPC")
  );
  return result.stdout;
}

// Every batch repeats the same setup on the pinned block. Forge executes the actual contract calls.
function providerFor(fixture) {
  const provider = new ethers.providers.StaticJsonRpcProvider(undefined, 1);
  const calls = [];
  function flush() {
    const batch = calls.splice(0);
    try {
      const encoded = coder.encode(
        ["address[]", "bytes[]"],
        [batch.map((b) => b.to), batch.map((b) => b.data)]
      );
      const output = fork(fixture, { WATCHTOWER_CALLS: encoded });
      const replies = Array.from(
        output.matchAll(/Reply: (0x[0-9a-f]+)/gi),
        (x) => x[1]
      );
      assert.equal(replies.length, batch.length);
      batch.forEach(({ resolve }, i) => resolve(replies[i]));
    } catch (error) {
      batch.forEach(({ reject }) => reject(error));
    }
  }
  provider.call = async (tx, blockTag) => {
    assert.equal(Number(await blockTag), block);
    const { to, data } = await ethers.utils.resolveProperties(tx);
    return new Promise((resolve, reject) => {
      calls.push({ to, data, resolve, reject });
      if (calls.length === 1) setImmediate(flush);
    });
  };
  provider.getCode = (to, blockTag) =>
    provider.call({ to, data: "0x" }, blockTag);
  return provider;
}

async function positionAt(target, withdraw = false) {
  const fixture = {
    WATCHTOWER_TARGET: ethers.utils.parseEther(target).toString(),
    WATCHTOWER_WITHDRAW: String(withdraw),
  };
  const output = fork(fixture);
  const logs = Object.fromEntries(
    [...output.matchAll(/^  (.+?): (\w+)$/gm)].map(([, k, v]) => [k, v])
  );
  assert.equal(Number(logs.Block), block);
  const provider = providerFor(fixture);
  const contract = AavePositionProtector__factory.connect(
    logs.Protector,
    provider
  );
  const registry = ComposableCoW__factory.connect(logs.Registry, provider);
  const deployment = { version: AaveVersion.V4, codeHash: logs.Codehash };
  const inputs = await readAaveQuoteInputs(
    contract,
    block,
    deployment,
    Date.now() + 90_000
  );
  assert(
    inputs.portfolio.otherDebt > 0n &&
      inputs.portfolio.otherAdjustedCollateral > 0n
  );
  return {
    fixture,
    protector: logs.Protector,
    inputs,
    contract,
    registry,
    handler: logs.Handler,
    settlement: logs.Settlement,
    validTo: Number(logs["Quote timestamp"]) + 300,
  };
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

async function verifyFill(target, forceSellFallback = false) {
  console.error(
    "Checking target",
    target,
    forceSellFallback ? "via SELL" : "via BUY"
  );
  const position = await positionAt(target);
  const triggerHF = ethers.utils.parseEther("1.2").toBigInt();
  const targetHF = ethers.utils.parseEther(target).toBigInt();
  assert.equal(position.inputs.config.triggerHF.toBigInt(), triggerHF);
  assert.equal(position.inputs.config.targetHF.toBigInt(), targetHF);
  assert(position.inputs.needsProtection);

  const quote = await price(position, forceSellFallback);
  assert.equal(quote.ok, true, quote.reason);
  assert(quote.projectedHealthFactor >= targetHF);
  assert.equal(quote.order.kind, "buy");

  // The handler signs a full BUY even when the quote allows partial fills.
  const { registry, contract, handler, protector, settlement, fixture } =
    position;
  const params = {
    handler,
    salt: ethers.constants.HashZero,
    staticInput: "0x",
  };
  const prepared = await prepareAaveOrder(
    registry,
    protector,
    params,
    quote,
    block,
    Date.now() + 30_000
  );
  assert.equal(prepared.ok, true, prepared.reason);
  assert.equal(prepared.order.partiallyFillable, false);
  const domain = {
    name: "Gnosis Protocol",
    version: "v2",
    chainId: 1,
    verifyingContract: settlement,
  };
  const uid = computeOrderUid(domain, prepared.order, protector);
  assert(
    await validSignature(
      contract,
      uid,
      prepared.payload.signature,
      block,
      Date.now() + 30_000
    )
  );
  const input = encodeProtectionQuote(quote.order);
  const loan = JSON.parse(prepared.payload.appData).metadata.flashloan;
  assert.equal(loan.amount, quote.principal.toString());
  const order = {
    WATCHTOWER_QUOTE: input,
    WATCHTOWER_PRINCIPAL: loan.amount,
  };
  if (target === "1.4" || target === "1.5") {
    const stale = target === "1.5";
    const change = stale
      ? { WATCHTOWER_STALE: "true" }
      : { WATCHTOWER_LOWER_CAP: "true" };
    const rejected = fork(fixture, { ...order, ...change });
    assert.equal(rejected.match(/Order UID: (0x[0-9a-f]+)/i)?.[1], uid);
    assert.match(rejected, /Reverted: 0x[0-9a-f]{8}/i);
    if (stale) return;
  }
  const fill = fork(fixture, order);
  const measurements = Object.fromEntries(
    [
      ...fill.matchAll(
        /^  (.+? \((?:wei|base units|wad)\)|Order UID): (\w+)$/gm
      ),
    ].map(([, k, v]) => [k, v])
  );
  assert.equal(measurements["Order UID"], uid);
  assert.equal(measurements["WETH sold (wei)"], quote.order.sellAmount);
  assert.equal(measurements["USDC bought (base units)"], quote.order.buyAmount);
  assert(
    BigInt(measurements["Initial Spoke health factor (wad)"]) <= triggerHF
  );
  assert(
    BigInt(measurements["WETH debited (wei)"]) <=
      position.inputs.position.allowance.toBigInt()
  );
  assert(
    BigInt(measurements["Final Spoke health factor (wad)"]) >=
      quote.projectedHealthFactor
  );
  return {
    triggerHealthFactorWad: String(triggerHF),
    targetHealthFactorWad: String(targetHF),
    flashPrincipalUsdcBaseUnits: loan.amount,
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
  const fill = await verifyFill("1.4");
  const higherTarget = await verifyFill("1.7");
  const sellFallback = await verifyFill("1.7", true);

  console.error("Checking the withdrawal and stale order");
  await verifyFill("1.5");
  const after = await positionAt("1.5", true);
  const afterWithdrawal = await price(after);
  assert.equal(afterWithdrawal.code, "PAIR_UNREACHABLE");
  console.log(
    JSON.stringify(
      {
        forkBlock: block,
        reducedAllowance: "Order reverted",
        staleOrder: "Order reverted",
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
  const rpc = process.env.AAVE_V4_FORK_RPC;
  console.error(rpc ? error.message.split(rpc).join("[RPC]") : error.message);
  process.exitCode = 1;
});

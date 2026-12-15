const assert = require("node:assert/strict");
const path = require("node:path");
const { execFileSync } = require("node:child_process");
const { createRequire } = require("node:module");
const { setImmediate } = require("node:timers/promises");

const root = path.resolve(__dirname, "../..");
const watch = createRequire(path.resolve(
  process.env.WATCHTOWER_DIR || path.join(root, "../watch-tower"), "package.json"
));
const { ethers } = watch("ethers");
const { setGlobalAdapter } = watch("@cowprotocol/cow-sdk");
const { EthersV5Adapter } = watch("@cowprotocol/sdk-ethers-v5-adapter");
const { computeOrderUid } = watch("@cowprotocol/contracts");
const { AavePositionProtector__factory, ComposableCoW__factory } = watch("./dist/src/types");
const { selectAaveRepayment } = watch("./dist/src/domain/aave/poller");
const { prepareAaveOrder } = watch("./dist/src/domain/aave/preview");
const { validSignature } = watch("./dist/src/domain/aave/savedOrder");
const { readAavePairs } = watch("./dist/src/domain/aave/market");
const { response } = watch("./dist/src/domain/aave/fixtures/orderbook");
const { ceilDiv } = watch("./dist/src/domain/aave/math");

function fork(version, data = {}) {
  assert(process.env.ETH_RPC_URL, "ETH_RPC_URL is required");
  const env = { ...process.env };
  delete env.WATCHTOWER_CALLS;
  delete env.WATCHTOWER_SIGNATURE;
  const output = execFileSync("forge", [
    "test", "--root", ".", "--offline", "--threads", "1", "-vv",
    "--match-contract", "^AaveV" + version + "PositionProtectorForkTest$",
    "--match-test", "test_watchtowerOrder",
  ], { cwd: root, env: { ...env, ...data }, encoding: "utf8", stdio: "pipe" });
  assert.match(output, /\[PASS\] test_watchtowerOrder\(\)/);
  const values = Object.fromEntries(
    Array.from(output.matchAll(/^  (\w+): (\w+)$/gm), ([, name, value]) => [name, value])
  );
  return { values, replies: Array.from(output.matchAll(/Reply: (0x[0-9a-f]+)/gi), m => m[1]) };
}

// Each batch of calls runs on the same pinned Forge setup.
function providerFor(version, block) {
  const provider = new ethers.providers.StaticJsonRpcProvider(undefined, 1);
  const pending = [];
  let replies;
  function flush() {
    const batch = pending.splice(0);
    const calls = ethers.utils.defaultAbiCoder.encode(
      ["address[]", "bytes[]"], [batch.map(b => b.to), batch.map(b => b.data)]
    );
    const result = fork(version, { WATCHTOWER_CALLS: calls });
    if (result.values.VerificationGas) provider.verificationGas = Number(result.values.VerificationGas);
    assert.equal(result.replies.length, batch.length);
    return result.replies;
  }
  provider.call = async (tx, tag) => {
    assert.equal(Number(await tag), block);
    const index = pending.push(await ethers.utils.resolveProperties(tx)) - 1;
    if (!index) replies = setImmediate().then(flush);
    return (await replies)[index];
  };
  provider.getCode = (to, tag) => provider.call({ to, data: "0x" }, tag);
  return provider;
}

async function run(version) {
  const { values: setup } = fork(version);
  const block = Number(setup.Block);
  assert.equal(block, 26500000);
  const provider = providerFor(version, block);
  setGlobalAdapter(new EthersV5Adapter({ provider }));
  const owner = setup.Protector;
  const protector = AavePositionProtector__factory.connect(owner, provider);
  const registry = ComposableCoW__factory.connect(setup.Registry, provider);
  const deadline = Date.now() + 300_000;
  const deployment = { version, codeHash: setup.Codehash };
  const pairs = await readAavePairs(protector, block, deployment, deadline);
  assert.equal(pairs.pairIds.length, 3);

  // Warm the portfolio before the quote timeout. A Forge process starts for every RPC batch.
  await pairs.read(pairs.pairIds[0]);
  const inputs = await pairs.read(pairs.pairIds[1]);
  const totals = inputs.v3Totals ?? inputs.portfolio;
  assert(totals.otherDebt > 0n && totals.otherAdjustedCollateral > 0n);
  let gasLimit;
  const api = {
    async getQuote(request) {
      assert.equal(request.kind, "buy");
      gasLimit = request.verificationGasLimit;
      const buyAmount = request.buyAmountAfterFee;
      const usdc = BigInt(buyAmount) * inputs.debtOraclePrice.toBigInt() * 10n ** 12n;
      const sellAmount = ceilDiv(usdc, inputs.collateralOraclePrice.toBigInt()).toString();
      return response(request, { buyAmount, sellAmount, feeAmount: "30000000000000" });
    },
  };
  const result = await selectAaveRepayment(api, owner, Number(setup.Timestamp) + 300, pairs, deadline);
  assert(result.ok, result.reason);
  assert.equal(result.inputs.pairId, pairs.pairIds[1]);
  const params = { handler: setup.Handler, salt: ethers.constants.HashZero, staticInput: "0x" };
  const prepared = await prepareAaveOrder(registry, owner, params, result.quote, block, deadline);
  assert(prepared.ok, prepared.reason);
  const domain = { name: "Gnosis Protocol", version: "v2", chainId: 1, verifyingContract: setup.Settlement };
  const uid = computeOrderUid(domain, prepared.order, owner);
  const { appData, signature } = prepared.payload;
  assert(await validSignature(protector, uid, signature, block, deadline));
  assert(provider.verificationGas <= gasLimit);
  const principal = JSON.parse(appData).metadata.flashloan.amount;
  assert.equal(principal, result.quote.principal.toString());
  const { values: fill } = fork(version, {
    WATCHTOWER_SIGNATURE: signature, WATCHTOWER_UID: uid, WATCHTOWER_PRINCIPAL: principal,
  });
  assert(BigInt(fill.Health) >= inputs.config.targetHF.toBigInt());
  console.log({ version, block, uid, principal, verificationGas: provider.verificationGas, ...fill });
}

run(3).then(() => run(4)).catch(error => {
  console.error(error.message.replace(/https?:\/\/\S+/g, "[RPC]"));
  process.exitCode = 1;
});

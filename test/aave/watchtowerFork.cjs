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

const { selectAaveRepayment } = watchtower("./dist/src/domain/aave/poller");
const { prepareAaveOrder } = watchtower("./dist/src/domain/aave/preview");
const { validSignature } = watchtower("./dist/src/domain/aave/savedOrder");
const { readAavePairs } = watchtower("./dist/src/domain/aave/market");
const { AavePositionProtector__factory, ComposableCoW__factory } =
  watchtower("./dist/src/types");
const { computeOrderUid } = watchtower("@cowprotocol/contracts");
const fixtureFee = 30_000_000_000_000n;
const block = 26500000;
const coder = ethers.utils.defaultAbiCoder;

function fork(version, data = {}) {
  assert(process.env.ETH_RPC_URL, "ETH_RPC_URL is required");
  const env = { ...process.env };
  for (const key of Object.keys(env))
    if (key.startsWith("WATCHTOWER_")) delete env[key];
  Object.assign(env, data);
  const result = spawnSync(
    "forge",
    [
      "test",
      "--root",
      ".",
      "--offline",
      "--threads",
      "1",
      "--match-contract",
      `^AaveV${version}PositionProtectorForkTest$`,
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
function providerFor(version) {
  const provider = new ethers.providers.StaticJsonRpcProvider(undefined, 1);
  const calls = [];
  function flush() {
    const batch = calls.splice(0);
    try {
      const encoded = coder.encode(
        ["address[]", "bytes[]"],
        [batch.map((b) => b.to), batch.map((b) => b.data)]
      );
      const output = fork(version, { WATCHTOWER_CALLS: encoded });
      if (logs(output).VerificationGas)
        provider.verificationGas = Number(logs(output).VerificationGas);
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

function logs(text) {
  return Object.fromEntries(
    [...text.matchAll(/^  (\w+): (\w+)$/gm)].map(([, name, value]) => [
      name,
      value,
    ])
  );
}

async function run(version) {
  const setup = logs(fork(version));
  assert.equal(Number(setup.Block), block);
  const provider = providerFor(version);
  setGlobalAdapter(new EthersV5Adapter({ provider }));
  const owner = setup.Protector;
  const protector = AavePositionProtector__factory.connect(owner, provider);
  const deployment = { version, codeHash: setup.Codehash };
  const deadline = Date.now() + 300_000;
  const pairs = await readAavePairs(protector, block, deployment, deadline);
  assert.equal(pairs.pairIds.length, 3);

  // Starting Forge per batch takes longer than a live RPC. Cache the first available portfolio before pricing.
  for (const id of pairs.pairIds) {
    if ((await pairs.read(id)).limits) break;
  }

  // Simulate a BUY quote at the pinned oracle price with a fixed WETH fee.
  let verificationGasLimit;
  const api = {
    async getQuote(request) {
      assert.equal(request.kind, "buy");
      verificationGasLimit = request.verificationGasLimit;
      const buy = BigInt(request.buyAmountAfterFee);
      const sell =
        (buy * BigInt(setup.USDC) * 10n ** 12n + BigInt(setup.WETH) - 1n) /
        BigInt(setup.WETH);
      return {
        id: 1,
        from: owner,
        quote: {
          ...request,
          buyAmount: buy.toString(),
          sellAmount: sell.toString(),
          feeAmount: fixtureFee.toString(),
        },
      };
    },
  };
  const result = await selectAaveRepayment(
    api,
    owner,
    Number(setup.Timestamp) + 300,
    pairs,
    deadline
  );
  assert(result.ok, result.reason);
  const { inputs, quote } = result;
  assert.equal(inputs.pairId, pairs.pairIds[1]);
  const totals = inputs.v3Totals ?? inputs.portfolio;
  assert(totals.otherDebt > 0n && totals.otherAdjustedCollateral > 0n);
  const registry = ComposableCoW__factory.connect(setup.Registry, provider);
  const params = {
    handler: setup.Handler,
    salt: ethers.constants.HashZero,
    staticInput: "0x",
  };
  const prepared = await prepareAaveOrder(
    registry,
    owner,
    params,
    quote,
    block,
    deadline
  );
  assert(prepared.ok, prepared.reason);
  const domain = {
    name: "Gnosis Protocol",
    version: "v2",
    chainId: 1,
    verifyingContract: setup.Settlement,
  };
  const uid = computeOrderUid(domain, prepared.order, owner);
  const { appData, signature } = prepared.payload;
  assert(await validSignature(protector, uid, signature, block, deadline));
  assert(provider.verificationGas <= verificationGasLimit);
  const loan = JSON.parse(appData).metadata.flashloan;
  assert.equal(loan.amount, quote.principal.toString());
  const fill = logs(
    fork(version, {
      WATCHTOWER_SIGNATURE: signature,
      WATCHTOWER_UID: uid,
      WATCHTOWER_PRINCIPAL: loan.amount,
    })
  );
  assert(BigInt(fill.Health) >= inputs.config.targetHF.toBigInt());
  console.log({
    version,
    block,
    uid,
    principal: loan.amount,
    verificationGas: provider.verificationGas,
    ...fill,
  });
}

run(3)
  .then(() => run(4))
  .catch((error) => {
    console.error(error.message.replace(/https?:\/\/\S+/g, "[RPC]"));
    process.exitCode = 1;
  });

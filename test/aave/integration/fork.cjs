// Run via fork.py. This process owns a disposable loopback chain and its test Orderbook.
const assert = require("node:assert/strict");
const { spawn, execFileSync } = require("node:child_process");
const http = require("node:http");
const fs = require("node:fs");
const path = require("node:path");
const load = require("node:module").createRequire(path.resolve("watch-tower/package.json"));
const { ethers } = load("ethers");
const { computeOrderUid } = load("@cowprotocol/contracts");
const { Level } = load("level");
const { ChainContext } = load("./dist/src/services/chain");
const { initLogging } = load("./dist/src/utils");
const { parseEther, id, keccak256, hexConcat } = ethers.utils;
const block = 26_500_000;
const upstream = process.env.ETH_RPC_URL || process.env.RPC_URL_1;
const gas = { gasLimit: 9_000_000 };
const quick = process.argv[2] === "--quick";
const trigger = parseEther("1.2");
const rate = 589000000n; // WETH wei per micro-USDC, including the local quote fee.
const A = {
  spoke: "0x94e7A5dCbE816e498b89aB752661904E2F56c485",
  giver: "0x17A54b8d6D9C68e7fa1C7112AC998EA1BA51d11e",
  taker: "0x6c044c0D3801499bCAbfAd458B70880bc518e9F7",
  lender: "0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2",
  providers: "0xbaA999AC55EAce41CcAE355c77809e68Bb345170",
  settlement: "0x9008D19f58AAbD9eD0D60971565AA8510560ab41",
  router: "0x9da8B48441583a2b93e2eF8213aAD0EC0b392C69",
  registry: "0xfdaFc9d1902f4e0b84f65F49f244b32b31013b74",
  weth: "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2",
  usdc: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
  solver: "0x95480d3f27658E73b2785D30beb0c847D78294c7",
};
const servers = [];
let anvil, db;

// Round only the display. Transactions and assertions use integer base units.
function fixed(value, decimals = 18) {
  const scale = 10n ** BigInt(decimals);
  const rounded = (BigInt(value.toString()) * 1000n + scale / 2n) / scale;
  return String(rounded / 1000n) + "." + String(rounded % 1000n).padStart(3, "0");
}
const usdc = value => fixed(value, 6);
const line = message => console.log("  " + message);
const stage = message => console.log("\n" + message);

function showPosition(label, { weth, debt, hf }) {
  line(label + "  |  " + fixed(weth) + " WETH  |  debt " + usdc(debt) + " USDC  |  HF " + fixed(hf));
}

function asset(name) {
  // Foundry adds profile suffixes when both compiler profiles build the same interface.
  const stem = path.resolve(__dirname, "../../../out", name + ".sol", name);
  const file = [".json", ".aave.json", ".default.json"].map(s => stem + s).find(f => fs.existsSync(f));
  assert(file, "Missing Forge artifact for " + name);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

async function listen(respond) {
  const server = http.createServer(async (req, res) => {
    try {
      let body = "";
      for await (const chunk of req) body += chunk;
      const reply = await respond(req, body && JSON.parse(body), res);
      if (!res.destroyed && !res.writableEnded) {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(reply));
      }
    } catch (e) {
      console.error("Local request failed:", e.message.slice(0, 180));
      res.writeHead(500).end();
    }
  });
  await new Promise((ok, fail) => server.once("error", fail).listen(0, "127.0.0.1", ok));
  servers.push(server);
  return "http://127.0.0.1:" + server.address().port;
}

async function startFork() {
  assert(upstream, "Set ETH_RPC_URL or RPC_URL_1 to an Ethereum archive endpoint");
  // The upstream URL stays out of argv. Only chain reads may leave the machine.
  const allowed = new Set(["eth_chainId", "eth_blockNumber", "eth_getBlockByNumber",
    "eth_getBlockByHash", "eth_getStorageAt", "eth_getCode", "eth_getBalance",
    "eth_getTransactionCount", "eth_getProof", "eth_getAccount", "eth_getBlockReceipts",
    "eth_getTransactionReceipt", "eth_getTransactionByHash", "net_version", "eth_gasPrice"]);
  const archive = await listen(async (_, input) => {
    if (input.method === "eth_getAccountInfo")
      return { jsonrpc: "2.0", id: input.id, error: { code: -32601, message: "Use standard reads" } };
    for (const call of [input].flat()) assert(allowed.has(call.method), "Unexpected upstream RPC " + call.method);
    const response = await fetch(upstream, { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify(input), signal: AbortSignal.timeout(25000) });
    assert(response.ok, "Ethereum archive returned HTTP " + response.status);
    return response.json();
  });
  anvil = spawn("anvil", ["--host", "127.0.0.1", "--port", "0", "--accounts", "0",
    "--fork-url", archive, "--fork-block-number", String(block)], {
    env: { PATH: process.env.PATH, HOME: process.env.HOME, NO_COLOR: "1" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  const url = await new Promise((ok, fail) => {
    let output = "";
    const timer = setTimeout(() => fail(Error("Anvil startup timed out. " + output.slice(-350))), 60000);
    function read(chunk) {
      output = (output + chunk).slice(-2000);
      const match = output.match(/Listening on (127\.0\.0\.1:\d+)/);
      if (match) { clearTimeout(timer); ok("http://" + match[1]); }
    }
    anvil.stdout.on("data", read);
    anvil.stderr.on("data", read);
    anvil.once("error", fail);
    anvil.once("exit", () => { clearTimeout(timer); fail(Error("Anvil exited. " + output.slice(-350))); });
  });
  const provider = new ethers.providers.StaticJsonRpcProvider(url);
  assert.match(await provider.send("web3_clientVersion", []), /anvil/i);
  assert.equal((await provider.getNetwork()).chainId, 1);
  assert.equal(await provider.getBlockNumber(), block);
  await provider.send("anvil_setBlockTimestampInterval", [1]);
  line("Anvil on localhost, chain 1, Ethereum block " + block + ", 1 second per block");
  line("Simulated Orderbook and solver. No auction or live transactions.");
  line("ComposableCoW " + A.registry);
  line("FlashLoanRouter " + A.router);
  line("GPv2Settlement " + A.settlement);
  line("Aave V3 flash lender " + A.lender);
  line("WETH " + A.weth + " (18 decimals)");
  line("USDC " + A.usdc + " (6 decimals)");
  return url;
}

async function mine(pending) {
  const tx = await pending;
  const receipt = await tx.wait();
  assert(receipt && receipt.status === 1, "Local transaction failed");
  return receipt;
}

// V3 and V4 share the same repayment flow. Only account setup and market reads differ.
async function openPosition(p, { version, portfolio, target, cap }) {
  const wallet = ethers.Wallet.createRandom().connect(p);
  const user = wallet.address;
  const at = (name, address) => new ethers.Contract(address, asset(name).abi, wallet);
  async function deploy(name, ...args) {
    const { abi, bytecode } = asset(name);
    const contract = await new ethers.ContractFactory(abi, bytecode.object, wallet).deploy(...args, gas);
    return contract.deployed();
  }
  await p.send("anvil_setBalance", [user, parseEther("5").toHexString()]);
  const handler = await deploy("AavePositionProtectionHandler");
  const weth = at("IWETH", A.weth);
  const token = at("IERC20", A.usdc);
  const pool = at("IPool", A.lender);
  const settlement = at("GPv2Settlement", A.settlement);
  const args = [handler.address, A.registry, A.settlement, A.lender, A.router, user];
  const supply = parseEther(portfolio ? "0.0706" : "0.100");
  const debt = portfolio ? 92_000_000 : 100_000_000;
  await mine(weth.deposit({ value: supply, ...gas }));
  line("Borrower " + user + "  |  handler " + handler.address);
  line("Supply " + fixed(supply) + " WETH and borrow " + usdc(debt) + " USDC");
  let protector, position, approve, withdraw, register, price;
  if (version === 3) {
    protector = await deploy("AaveV3PositionProtector", ...args, A.providers);
    const collateral = at("IERC20", await pool.getReserveAToken(A.weth));
    const variableDebt = at("IERC20", await pool.getReserveVariableDebtToken(A.usdc));
    const provider = at("IPoolAddressesProvider", await pool.ADDRESSES_PROVIDER());
    const oracle = at("IPriceOracleGetter", await provider.getPriceOracle());
    price = (await oracle.getAssetPrice(A.weth)).mul(parseEther("1")).div(await oracle.getAssetPrice(A.usdc));
    await mine(weth.approve(A.lender, supply, gas));
    await mine(pool.supply(A.weth, supply, user, 0, gas));
    await mine(pool.borrow(A.usdc, debt, 2, 0, user, gas));
    position = async () => ({
      hf: (await pool.getUserAccountData(user)).healthFactor,
      weth: await collateral.balanceOf(user), debt: await variableDebt.balanceOf(user),
    });
    approve = value => mine(collateral.approve(protector.address, value, gas));
    withdraw = value => mine(pool.withdraw(A.weth, value, user, gas));
    register = () => mine(protector.setProtection([A.lender, 0, trigger, target, 200], [[A.weth, A.usdc]], gas));
  } else {
    protector = await deploy("AaveV4PositionProtector", ...args, A.giver, A.taker);
    const spoke = at("ISpoke", A.spoke);
    const taker = at("ITakerPositionManager", A.taker);
    const oracle = at("IPriceOracle", await spoke.ORACLE());
    price = (await oracle.getReservePrice(0)).mul(parseEther("1")).div(await oracle.getReservePrice(7));
    async function deposit(reserve, asset, value) {
      await mine(asset.approve(A.spoke, value, gas));
      await mine(spoke.supply(reserve, value, user, gas));
      await mine(spoke.setUsingAsCollateral(reserve, true, user, gas));
    }
    await deposit(0, weth, supply);
    await mine(spoke.borrow(7, debt, user, gas));
    if (portfolio) {
      const wsteth = at("IERC20", (await spoke.getReserve(1)).underlying);
      await mine(wallet.sendTransaction({ to: wsteth.address, value: parseEther("0.05"), ...gas }));
      await deposit(1, wsteth, parseEther("0.02"));
      await mine(spoke.borrow(13, parseEther("25"), user, gas));
      line("Also supply 0.020 wstETH and borrow 25.000 GHO");
    }
    for (const manager of [A.giver, A.taker]) await mine(spoke.setUserPositionManager(manager, true, gas));
    position = async () => ({
      hf: (await spoke.getUserAccountData(user)).healthFactor,
      weth: await spoke.getUserSuppliedAssets(0, user), debt: await spoke.getUserTotalDebt(7, user),
      wsteth: await spoke.getUserSuppliedShares(1, user), gho: (await spoke.getUserPosition(13, user)).drawnShares,
    });
    approve = value => mine(taker.approveWithdraw(A.spoke, 0, protector.address, value, gas));
    withdraw = value => mine(spoke.withdraw(0, value, user, gas));
    register = () => mine(protector.setProtection(A.spoke, [[0, 7]], trigger, target, 200, 0, gas));
  }
  line("Protector " + protector.address + "  |  market " + (version === 3 ? A.lender : A.spoke));
  line("Oracle " + fixed(price) + " USDC per WETH  |  supplied WETH worth " +
    fixed(price.mul(supply).div(parseEther("1"))) + " USDC");
  line("Trigger " + fixed(trigger) + "  |  target " + fixed(target) + "  |  allowance " + fixed(cap) +
    " WETH  |  200 bps max discount  |  no expiry");
  await approve(cap);
  await mine(token.transfer(A.settlement, 90_000_000, gas));
  line("Prefund Settlement with 90.000 USDC for the simulated solver. Loan premium 5 bps.");
  await p.send("anvil_impersonateAccount", [A.solver]);
  await p.send("anvil_setBalance", [A.solver, parseEther("5").toHexString()]);
  const router = at("IFlashLoanRouter", A.router).connect(p.getSigner(A.solver));
  return { p, handler, protector, version, position, register, approve, withdraw, settlement, router, weth, token };
}

// Exercise Watchtower's HTTP client locally. For the fallback case only, decline
// the BUY quote. Watchtower must use a SELL estimate and still submit a BUY.
async function orderbook({ portfolio, fallback }) {
  const book = { quotes: [], posts: 0, lookups: 0 };
  book.url = await listen(async (req, data, res) => {
    if (req.url.endsWith("/quote") && req.method === "POST") {
      book.quotes.push(data.kind);
      if (fallback && data.kind === "buy") {
        line("No BUY liquidity. Watchtower must try a SELL estimate.");
        res.writeHead(404, { "content-type": "application/json" });
        return res.end(JSON.stringify({ errorType: "NoLiquidity", description: "Test SELL fallback" }));
      }
      const buy = data.kind === "buy";
      const gross = buy ? BigInt(data.buyAmountAfterFee) * rate : BigInt(data.sellAmountBeforeFee);
      const buyAmount = String(gross / rate);
      line(data.kind.toUpperCase() + " quote  |  " + fixed(gross) + " WETH for " + usdc(buyAmount) + " USDC");
      return { id: book.quotes.length, verified: true, expiration: new Date(data.validTo * 1000).toISOString(),
        quote: { ...data, buyAmount, sellAmount: String(gross - 1000n), feeAmount: "1000" } };
    }
    if (req.url.endsWith("/orders") && req.method === "POST") {
      book.posts++;
      const domain = { name: "Gnosis Protocol", version: "v2", chainId: 1, verifyingContract: A.settlement };
      assert.equal(id(data.appData), data.appDataHash);
      book.uid = computeOrderUid(domain, { ...data, appData: data.appDataHash }, data.from);
      book.order = data;
      line("Received signed BUY " + book.uid);
      if (portfolio) return book.uid;
      line("Dropping the response to test recovery");
      res.destroy();
      return;
    }
    book.lookups++;
    throw Error("Unexpected Orderbook request " + req.url);
  });
  return book;
}

async function watch(f, book, { portfolio, exact }) {
  const { p, handler, protector } = f;
  const owner = protector.address;
  const deployment = {
    version: f.version, codeHash: keccak256(await p.getCode(owner)), partiallyFillable: !portfolio,
  };
  if (exact) deployment.repayment = {
    market: A.spoke, collateralToken: A.weth, debtToken: A.usdc, debtDecimals: 6,
    collateralReserveId: "0", debtReserveId: "7", requestedPrincipal: "20000000",
  };
  const options = {
    name: "local-fork", rpc: p.connection.url, orderBookApi: book.url,
    deploymentBlock: (await p.getBlock("latest")).number, oneShot: true, dryRun: false,
    filterPolicy: { defaultAction: "ACCEPT" }, owners: [owner],
    aaveProtectionHandler: handler.address, aaveDeployments: { [owner]: deployment },
  };
  let context, registry;
  const restart = async (fresh = false) => {
    if (db) {
      await db.close();
      delete ChainContext.chains[1];
    }
    if (!registry || fresh) registry = fs.mkdtempSync("registry-");
    db = new Level(registry, { valueEncoding: "json" });
    context = await ChainContext.init(options, { getDB: () => db });
    assert.equal(context.contract.address.toLowerCase(), A.registry.toLowerCase());
  };
  await restart();
  const rule = () => [...(context.registry.ownerOrders.get(owner) || [])][0];
  const poll = async () => {
    // Keep order expiration on historical chain time while allowing timeouts to advance.
    const now = Date.now;
    const tip = await p.getBlock("latest");
    line("Watchtower polling block " + tip.number);
    const delta = now() - tip.timestamp * 1000;
    Date.now = () => now() - delta;
    try { await context.warmUp(true); } finally { Date.now = now; }
    assert.equal(context.registry.numOrders, 1, "Expected one indexed registration");
    assert(rule(), "Registration has the wrong owner");
    return rule().aave?.attempt;
  };
  return { restart, poll, rule };
}

// Exercise the real Services balance and dust filters with this POST and fork state.
async function checkFilters(f, book) {
  if (quick) return;
  const filled = (await f.settlement.filledAmount(book.uid)).toNumber();
  const balance = (await f.weth.balanceOf(f.protector.address)).toNumber();
  const input = JSON.stringify({ order: book.order, uid: book.uid, filled, balance, settlement: A.settlement });
  const output = execFileSync(process.argv[2], ["--exact", "solvable_orders::watchtower_fork_order"], {
    input, encoding: "utf8", timeout: 30000,
  });
  assert.match(output, /1 passed; 0 failed/);
  const decision = filled === Number(book.order.buyAmount) ? "removed the completed order" : "kept the order";
  line("Autopilot filters " + decision + "  |  filled " + usdc(filled) + " of " +
    usdc(book.order.buyAmount) + " USDC  |  Protector balance " + fixed(balance) + " WETH");
}

// Every partial fill carries the full principal hint. The Protector limits the loan per trade.
function batch(f, order, executed) {
  const loan = JSON.parse(order.appData).metadata.flashloan;
  assert.equal(loan.protocolAdapter.toLowerCase(), f.protector.address.toLowerCase());
  assert.equal(loan.receiver.toLowerCase(), f.protector.address.toLowerCase());
  assert.equal(loan.token.toLowerCase(), A.usdc.toLowerCase());
  assert.equal(loan.liquidityProvider.toLowerCase(), A.lender.toLowerCase());
  const trade = {
    sellTokenIndex: 0, buyTokenIndex: 1, receiver: order.receiver,
    sellAmount: order.sellAmount, buyAmount: order.buyAmount, validTo: order.validTo,
    appData: order.appDataHash, feeAmount: 0,
    flags: 0x40 | 0x01 | (order.partiallyFillable ? 0x02 : 0), // ERC-1271 BUY
    executedAmount: executed, signature: hexConcat([order.from, order.signature]),
  };
  // Settle at the quoted rate. The signed limit includes extra wei for share rounding.
  const prices = [1, String(rate)];
  const data = f.settlement.interface.encodeFunctionData("settle", [
    [order.sellToken, order.buyToken], prices, [trade], [[], [], []],
  ]);
  return [[[loan.amount, loan.receiver, loan.liquidityProvider, loan.token]], data];
}

function event(receipt, contract, name) {
  const log = receipt.logs.find(l => l.address === contract.address && l.topics[0] === contract.interface.getEventTopic(name));
  assert(log, "Missing " + name);
  return contract.interface.parseLog(log).args;
}

async function settle(f, book, executed) {
  const { settlement, router, protector, token, weth } = f;
  const before = await f.position();
  const filled = await settlement.filledAmount(book.uid);
  const args = batch(f, book.order, executed);
  const receipt = await mine(router.flashLoanAndSettle(...args, gas));
  const trade = event(receipt, settlement, "Trade");
  const loan = event(receipt, new ethers.Contract(A.lender, asset("IPool").abi), "FlashLoan");
  assert.equal(loan.target, protector.address);
  assert.equal(loan.asset, A.usdc);
  assert(loan.amount.add(loan.premium).eq(executed));
  assert(loan.premium.eq(loan.amount.add(1999).div(2000)), "Expected a 5 bps premium rounded up");
  assert.equal(trade.orderUid, book.uid);
  assert(trade.buyAmount.eq(executed));
  assert(trade.sellAmount.mul(book.order.buyAmount).lte(trade.buyAmount.mul(book.order.sellAmount)));
  assert((await settlement.filledAmount(book.uid)).eq(filled.add(executed)));
  const after = await f.position();
  assert(after.debt.lt(before.debt) && after.hf.gt(before.hf));
  assert(before.debt.sub(after.debt).sub(loan.amount).abs().lte(10), "Wrong USDC repayment");
  assert((await token.balanceOf(protector.address)).isZero());
  assert((await weth.balanceOf(protector.address)).isZero());
  assert((await token.allowance(protector.address, A.lender)).isZero());
  line("Settlement " + receipt.transactionHash);
  line("Sold " + fixed(trade.sellAmount) + " WETH for " + usdc(executed) + " USDC  |  debt repaid " +
    usdc(loan.amount) + "  |  premium " + usdc(loan.premium));
  showPosition("After fill", after);
  return after;
}

async function rejectFill(f, book, amount, error) {
  const filled = await f.settlement.filledAmount(book.uid);
  await assert.rejects(f.router.callStatic.flashLoanAndSettle(...batch(f, book.order, amount), gas),
    e => e.code === "CALL_EXCEPTION" && e.data?.startsWith(f.protector.interface.getSighash(error)));
  assert((await f.settlement.filledAmount(book.uid)).eq(filled));
  line("Expected rejection  |  " + error);
}

async function partial(f, book, watcher, target, exact) {
  const { p } = f;
  const initial = await f.position();
  showPosition("Registered", initial);
  assert(initial.hf.gt(trigger));
  assert(initial.debt.sub(100_000_000).abs().lte(10));
  assert.equal(await watcher.poll(), undefined);
  assert.equal(book.quotes.length, 0);
  assert.equal(book.posts, 0);
  line("Healthy position. No quote. Withdrawing 0.020 WETH.");
  const tx = await f.withdraw(parseEther("0.020"));
  line("Withdrawal " + tx.transactionHash);
  const start = await f.position();
  assert(start.weth.lt(initial.weth));
  showPosition("After withdrawal", start);
  assert(start.hf.lt(trigger) && start.hf.gt(parseEther("1")));
  assert(start.debt.sub(initial.debt).abs().lte(10));
  const pending = await watcher.poll();
  assert.equal(pending?.state, "pending", JSON.stringify(watcher.rule().pollResult));
  const { order, uid } = book;
  assert.equal(pending.uid, uid);
  assert(order.partiallyFillable && order.fullBalanceCheck);
  assert.equal(order.kind, "buy");
  assert.equal(order.signingScheme, "eip1271");
  const principal = JSON.parse(order.appData).metadata.flashloan.amount;
  if (exact) assert.equal(principal, "20000000");
  line("Principal " + usdc(principal) + " USDC  |  max sale " + fixed(order.sellAmount) + " WETH");
  await checkFilters(f, book);

  const firstBuy = 8_004_000; // 8 USDC plus 5 bps premium.
  const remainder = Number(order.buyAmount) - firstBuy;
  const first = await settle(f, book, firstBuy);
  assert(first.hf.lte(trigger), "Remainder must still be eligible");
  await watcher.restart();
  assert.equal(watcher.rule().aave.attempt.state, "pending");
  const restored = await watcher.poll();
  assert.equal(restored?.uid, uid);
  assert.equal(restored.state, "accepted");
  assert.equal(restored.payload, undefined);
  assert.equal(book.lookups, 0);
  assert.equal(book.posts, 1);
  line("Reopened LevelDB. Watchtower found the first fill on chain without resubmitting.");
  await checkFilters(f, book);

  const snapshot = await p.send("evm_snapshot", []);
  await f.approve(0);
  await rejectFill(f, book, remainder, "InsufficientCollateralAllowance");
  assert(await p.send("evm_revert", [snapshot]));
  await p.send("evm_mine", []); // Avoid reusing the reverted approval's block height.
  line("Restored the original allowance. Filling the remainder.");
  const last = await settle(f, book, remainder);
  await checkFilters(f, book);
  assert(last.hf.gt(trigger) && (exact ? last.hf.lt(target) : last.hf.gte(target)));
  assert(start.debt.sub(last.debt).sub(principal).abs().lte(10));
  assert(start.weth.sub(last.weth).lte(order.sellAmount));
  assert.equal(await watcher.poll(), undefined);
  await p.send("evm_mine", []);
  assert.equal(await watcher.poll(), undefined);
  assert.equal(book.posts, 1);
  assert.equal(book.lookups, 0);
  assert.equal(book.quotes.length, 1);
  line("One order, two fills, no replacement. " + (exact ? "Above trigger, below target." : "Target reached."));
}

async function portfolioFill(f, book, watcher, { target, cap, fallback, stale, lowerCap }) {
  const start = await f.position();
  showPosition("Registered", start);
  assert(start.wsteth.gt(0) && start.gho.gt(0));
  await watcher.poll();
  assert.equal(book.posts, 1, JSON.stringify(watcher.rule().pollResult));
  const { order } = book;
  assert.equal(order.kind, "buy");
  assert.equal(order.partiallyFillable, false);
  if (fallback) {
    assert.deepEqual(book.quotes, ["buy", "sell"]);
    assert.equal(order.quoteId, undefined);
  } else assert(book.quotes.every(side => side === "buy"));

  if (stale) {
    // The same order must be executable immediately before the withdrawal.
    await f.router.callStatic.flashLoanAndSettle(...batch(f, order, order.buyAmount), gas);
    await f.withdraw(parseEther("0.007"));
    showPosition("Withdrew 0.007 WETH after signing", await f.position());
    await rejectFill(f, book, order.buyAmount, "TargetHealthFactorMissed");
    // A fresh database forces a new pricing decision instead of tracking the old order.
    await watcher.restart(true);
    await watcher.poll();
    assert.match(watcher.rule().pollResult.result.reason, /Target unreachable with this pair/);
    assert.equal(book.posts, 1);
    line("Fresh quote rejected as PAIR_UNREACHABLE. No second order.");
    return;
  }
  if (lowerCap) {
    line("Lowering the withdrawal allowance to one wei below the signed limit");
    await f.approve(ethers.BigNumber.from(order.sellAmount).sub(1));
    await rejectFill(f, book, order.buyAmount, "InsufficientCollateralAllowance");
    await f.approve(cap);
    line("Restored the original allowance.");
  }
  const last = await settle(f, book, order.buyAmount);
  assert(last.hf.gte(target));
  assert(start.weth.sub(last.weth).lte(cap));
  assert(last.wsteth.eq(start.wsteth) && last.gho.eq(start.gho));
  line("Full BUY reached the target. wstETH supply shares and GHO debt shares stayed unchanged.");
}

async function run() {
  initLogging({ logLevel: "ERROR" });
  const url = await startFork();
  const withdrawal = { target: parseEther("2"), cap: parseEther("0.060") };
  const portfolio = { version: 4, portfolio: true, cap: parseEther("0.037") };
  const higher = { ...portfolio, target: parseEther("1.7"), cap: parseEther("0.050") };
  const scenarios = [
    { ...withdrawal, version: 3, name: "Withdrawal" },
    { ...withdrawal, version: 4, name: "Withdrawal" },
    { ...withdrawal, version: 4, name: "Repay exactly 20.000 USDC", exact: true },
    { ...portfolio, name: "Portfolio BUY", target: parseEther("1.4"), lowerCap: true },
    { ...higher, name: "Portfolio BUY at a higher target" },
    { ...higher, name: "Portfolio BUY from a SELL estimate", fallback: true },
    { ...portfolio, name: "Withdraw after signing and reprice", target: parseEther("1.5"), stale: true },
  ];
  for (const test of scenarios) {
    stage("V" + test.version + "  |  " + test.name);
    // A fresh provider avoids cached block heights after rewinding the fork.
    const p = new ethers.providers.StaticJsonRpcProvider(url);
    p.pollingInterval = 50;
    const snapshot = await p.send("evm_snapshot", []);
    const f = await openPosition(p, test);
    const book = await orderbook(test);
    const watcher = await watch(f, book, test);
    const registration = await f.register();
    line("Registration " + registration.transactionHash);
    if (test.portfolio) await portfolioFill(f, book, watcher, test);
    else await partial(f, book, watcher, test.target, test.exact);
    assert.equal(watcher.rule().tx, registration.transactionHash);
    await db.close();
    db = undefined;
    delete ChainContext.chains[1];
    assert(await p.send("evm_revert", [snapshot]));
  }
  stage("All " + scenarios.length + " scenarios complete. " + (quick ? "Skipped Autopilot." : "Checked Autopilot on partial BUYs."));
}

function stop() {
  for (const s of servers) { s.close(); s.closeAllConnections(); }
  if (anvil && anvil.exitCode === null) anvil.kill();
}
for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => { stop(); process.exit(1); });
const deadline = setTimeout(() => {
  console.error("Fork replay exceeded 6 minutes. Check the archive RPC and retry.");
  stop();
  process.exit(1);
}, 360000);
run().catch(e => {
  console.error(String(e.stack || e).split(upstream || "[none]").join("[archive]").slice(0, 1450));
  process.exitCode = 1;
}).finally(async () => { clearTimeout(deadline); stop(); if (db) await db.close(); });

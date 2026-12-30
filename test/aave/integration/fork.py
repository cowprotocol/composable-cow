"""Run Aave repayment tests on a local Ethereum fork. See README.md."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
WATCHTOWER = "cc798a6e3bc404356d9960ed7e4c260cfe7ab43f"  # #263
SERVICES = "ff2a6b316d12a50b612f02bb13f0dcda4c8eb150"  # #5493


def run(cwd, *args):
    result = subprocess.run(args, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if result.returncode:
        raise SystemExit(f"{args[0]} {args[1]} failed\n{result.stdout[-3000:]}")


def checkout(work, name, revision):
    print(f"Building cowprotocol/{name} at {revision}", flush=True)
    repo = work / name
    repo.mkdir()
    run(repo, "git", "init", "-q")
    run(repo, "git", "fetch", "--depth=1", "--no-tags", f"https://github.com/cowprotocol/{name}.git", revision)
    run(repo, "git", "checkout", "--detach", revision)
    return repo


def filters(work):
    # Compile a test alongside the two private functions, only in the temporary checkout.
    repo = checkout(work, "services", SERVICES)
    module = repo / "crates/autopilot/src/solvable_orders.rs"
    shutil.copy(HERE / "fork_filter.rs", module.parent)
    with module.open("a") as source:
        source.write('\n#[cfg(test)]\ninclude!("fork_filter.rs");\n')
    print("Compiling Autopilot filters. The first build can take several minutes.", flush=True)
    os.environ.setdefault("CARGO_PROFILE_TEST_DEBUG", "0")
    cmd = ["cargo", "test", "--locked", "--lib", "-p", "autopilot", "--no-run", "--message-format=json"]
    result = subprocess.run(cmd, cwd=repo, text=True, capture_output=True)
    messages = [json.loads(s) for s in result.stdout.splitlines() if s.startswith("{")]
    if result.returncode:
        errors = [m["message"]["rendered"] for m in messages if m.get("message", {}).get("level") == "error"]
        raise SystemExit(result.stderr[-1200:] + "".join(errors)[:2400])
    binary, = [m["executable"] for m in messages if m.get("executable")
               and m["target"]["name"] == "autopilot" and "lib" in m["target"]["kind"]]
    return binary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--quick", action="store_true", help="Skip the Rust build and Autopilot checks")
    args = parser.parse_args()
    rpc = os.environ.pop("ETH_RPC_URL", None) or os.environ.get("RPC_URL_1")
    if not rpc:
        parser.error("Set ETH_RPC_URL or RPC_URL_1 to an Ethereum archive endpoint.")
    for name in list(os.environ):
        if name.startswith("RPC_URL_"):
            del os.environ[name]
    os.environ["HUSKY"] = "0"
    for tool in ["git", "forge", "anvil", "node", "yarn"] + ([] if args.quick else ["cargo"]):
        if not shutil.which(tool):
            parser.error(f"Missing command: {tool}")

    print(f"Building local contracts in {ROOT}", flush=True)
    # Only initialize missing dependencies. Leave the reviewer's existing checkouts alone.
    libs = ["@openzeppelin", "aave-v3-origin", "aave-v4", "cowprotocol", "safe", "forge-std", "murky"]
    missing = [f"lib/{name}" for name in libs if not (ROOT / "lib" / name / ".git").exists()]
    if missing:
        run(ROOT, "git", "submodule", "update", "--init", "--depth=1", "--", *missing)
    run(ROOT, "forge", "build", "src/aave/AaveV3PositionProtector.sol", "src/aave/AaveV4PositionProtector.sol",
        "src/types/AavePositionProtectionHandler.sol", "test/helpers/IWETH.sol",
        "lib/cowprotocol/src/contracts/GPv2Settlement.sol")
    with tempfile.TemporaryDirectory(prefix="aave-fork-") as directory:
        work = Path(directory)
        wt = checkout(work, "watch-tower", WATCHTOWER)
        run(wt, "yarn", "install", "--frozen-lockfile", "--non-interactive")
        run(wt, "yarn", "build")
        binary = "--quick" if args.quick else filters(work)
        result = subprocess.run(["node", HERE / "fork.cjs", binary], cwd=work, env=dict(os.environ, ETH_RPC_URL=rpc))
        raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()

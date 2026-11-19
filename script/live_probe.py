#!/usr/bin/env python3
"""Live probe on Ethereum mainnet: does the reference form inside a real transaction?

    python3 script/live_probe.py deploy            # PropAmmReference over the nine venues + LiveProbe
    python3 script/live_probe.py run --n 20        # n probe transactions, alternating Titan and the public mempool
    python3 script/live_probe.py summary           # what the probes recorded

A propAMM's price exists only in the block it was written for, and makers' updates land only for contracts a
transaction touches, through builders that support them. Each probe transaction quotes every venue and reads the
reference, the way a rebalance would, and emits `Probed(blockNumber, freshMask, formed, mid, venuesUsed, timestamp)`.
Half the probes go to Titan's builder RPC as private transactions, half to the public mempool, so the result says
how often the reference forms for a transaction sent each way.

Signing uses the project's Foundry keystore (account `uhi11-hookathon`, password file
`~/.config/uhi11-hookathon/keystore.pass`); this script never reads or prints the key. Results are appended to
`script/live/probes.jsonl`.
"""
import argparse
import json
import pathlib
import subprocess
import sys
import time

import requests

ROOT = pathlib.Path(__file__).resolve().parents[1]
LIVE = ROOT / "script" / "live"
DEPLOYMENT = LIVE / "deployment.json"
PROBES = LIVE / "probes.jsonl"
ACCOUNT = ["--account", "uhi11-hookathon", "--password-file",
           str(pathlib.Path.home() / ".config" / "uhi11-hookathon" / "keystore.pass")]
import os

PUBLIC_RPC = os.environ.get("LIVE_PUBLIC_RPC", "https://ethereum-rpc.publicnode.com")
TITAN_RPC = os.environ.get("LIVE_TITAN_RPC", "https://rpc.titanbuilder.xyz")
LIVE = pathlib.Path(os.environ.get("LIVE_DIR", str(LIVE)))
DEPLOYMENT = LIVE / "deployment.json"
PROBES = LIVE / "probes.jsonl"
WETH = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
USDC = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
VENUES = {
    "Stelaxis": "0x77047Af6CD8f7f84d96A020a2833d24916b75FDE",
    "Goliath": "0x4367985A63063fc970b009c6E599e9225181f551",
    "Bebop": "0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a",
    "TaurusFi": "0x20861433D9119B866EEB398cb1ad46652A3cF953",
    "ElZorro": "0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3",
    "Metric": "0x99Ab7c1C5eab47801F7937075998527a550fbA8a",
    "Kipseli": "0x71e790dd841c8a9061487cb3e78c288e75ce0b3d",
    "Fermi": "0x5979458912f80b96d30d4220af8e2e4925a33320",
    "Tempest": "0x00000003f1ec2379e79F58E12EC6C4F51Ee92149",
}
PROBED = "Probed(uint256,uint256,bool,uint256,uint256,uint256)"
ROUTER_PROBED = "RouterProbed(uint256,uint256,uint256)"
WAKE_PROBED = "WakeProbed(uint256,uint256,uint256,bool,uint256,uint256)"


def sh(args):
    out = subprocess.run(args, cwd=ROOT, capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"command failed: {' '.join(a for a in args if 'pass' not in a)}\n{out.stderr[-2000:]}")
    return out.stdout.strip()


def rpc(url, method, params):
    r = requests.post(url, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=30).json()
    if "error" in r:
        raise RuntimeError(f"{method} on {url}: {r['error']}")
    return r["result"]


def create(contract, *args):
    out = sh(["forge", "create", contract, "--rpc-url", PUBLIC_RPC, "--broadcast", *ACCOUNT,
              *(["--constructor-args", *args] if args else [])])
    return next(l.split()[-1] for l in out.splitlines() if l.startswith("Deployed to"))


def deploy(_):
    LIVE.mkdir(parents=True, exist_ok=True)
    venues = "[" + ",".join(VENUES.values()) + "]"
    ref = create("src/PropAmmReference.sol:PropAmmReference", WETH, USDC, str(10**18), venues, "(50,3,350000)")
    probe = create("src/probe/LiveProbe.sol:LiveProbe", ref)
    DEPLOYMENT.write_text(json.dumps({"PropAmmReference": ref, "LiveProbe": probe,
                                      "venues": list(VENUES)}, indent=2))
    print(json.dumps(json.loads(DEPLOYMENT.read_text()), indent=2))


def deploy_router(_):
    d = json.loads(DEPLOYMENT.read_text())
    venues = "[" + ",".join(VENUES.values()) + "]"
    d["RouterProbe"] = create("src/probe/RouterProbe.sol:RouterProbe",
                              "0x4DdF368080CD7946db5b459aD591c350158175e1", WETH, USDC, venues)
    DEPLOYMENT.write_text(json.dumps(d, indent=2))
    print(json.dumps(d, indent=2))


def receipt(tx, timeout=180):
    end = time.time() + timeout
    while time.time() < end:
        r = rpc(PUBLIC_RPC, "eth_getTransactionReceipt", [tx])
        if r:
            return r
        time.sleep(4)
    return None


def run(args):
    d = json.loads(DEPLOYMENT.read_text())
    target = d["RouterProbe"] if args.router else d["LiveProbe"]
    topic = sh(["cast", "keccak", ROUTER_PROBED if args.router else PROBED])
    names = d["venues"]
    for k in range(args.n):
        route = "titan" if k % 2 == 0 else "public"
        raw = sh(["cast", "mktx", target, "probe()", "--rpc-url", PUBLIC_RPC, *ACCOUNT,
                  "--gas-limit", "4000000", "--priority-gas-price", args.tip, "--gas-price", "1gwei"])
        tx = sh(["cast", "keccak", raw])        # Titan's RPC does not return the hash, so compute it
        try:
            rpc(TITAN_RPC if route == "titan" else PUBLIC_RPC, "eth_sendRawTransaction", [raw])
        except RuntimeError as e:
            print(f"probe {k} ({route}) not sent: {e}", file=sys.stderr)
            continue
        r = receipt(tx)
        row = {"k": k, "route": route, "probe": "router" if args.router else "direct", "tx": tx, "status": None}
        if r:
            blk = rpc(PUBLIC_RPC, "eth_getBlockByNumber", [r["blockNumber"], False])
            row.update(status=int(r["status"], 16), block=int(r["blockNumber"], 16),
                       tx_index=int(r["transactionIndex"], 16), gas_used=int(r["gasUsed"], 16),
                       builder_extra=bytes.fromhex(blk["extraData"][2:]).decode("utf-8", "replace"),
                       fee_recipient=blk["miner"])
            for lg in r["logs"]:
                if lg["topics"][0] == topic:
                    w = [int(lg["data"][2 + 64 * i: 2 + 64 * (i + 1)], 16) for i in range(len(lg["data"]) // 64)]
                    row["fresh"] = [names[i] for i in range(len(names)) if w[0] >> i & 1]
                    if not args.router:
                        row.update(formed=bool(w[1]), mid=w[2] / 1e18 * 1e12, venues_used=w[3])
        else:
            row["status"] = "not mined within 180 s"
        with open(PROBES, "a") as f:
            f.write(json.dumps(row) + "\n")
        print(json.dumps(row))
        time.sleep(args.gap)


def bundle(args):
    """Titan bundles of [LambdaClass router quoteV1, LiveProbe.probe()]: does a top-level call to the router bring the
    makers' updates in for the transaction behind it? Retries block after block; a bundle that is not included costs
    nothing."""
    d = json.loads(DEPLOYMENT.read_text())
    topic = sh(["cast", "keccak", PROBED])
    names = d["venues"]
    me = sh(["cast", "wallet", "address", *ACCOUNT])
    landed = 0
    for attempt in range(args.max_blocks):
        nonce = int(rpc(PUBLIC_RPC, "eth_getTransactionCount", [me, "latest"]), 16)
        head = int(rpc(PUBLIC_RPC, "eth_blockNumber", []), 16)
        common = ["--rpc-url", PUBLIC_RPC, *ACCOUNT, "--priority-gas-price", args.tip, "--gas-price", "1gwei"]
        raw1 = sh(["cast", "mktx", "0x4DdF368080CD7946db5b459aD591c350158175e1", "quoteV1(address,address,uint256)",
                   WETH, USDC, str(10**18), "--gas-limit", "3000000", "--nonce", str(nonce), *common])
        raw2 = sh(["cast", "mktx", d["LiveProbe"], "probe()", "--gas-limit", "4000000", "--nonce", str(nonce + 1),
                   *common])
        h1, h2 = sh(["cast", "keccak", raw1]), sh(["cast", "keccak", raw2])
        target = head + 1
        try:
            rpc(TITAN_RPC, "eth_sendBundle", [{"txs": [raw1, raw2], "blockNumber": hex(target),
                                               "revertingTxHashes": [h1]}])
        except RuntimeError as e:
            print(f"bundle for {target} not accepted: {e}", file=sys.stderr)
            time.sleep(12)
            continue
        while int(rpc(PUBLIC_RPC, "eth_blockNumber", []), 16) < target:
            time.sleep(2)
        time.sleep(3)
        r = rpc(PUBLIC_RPC, "eth_getTransactionReceipt", [h2])
        if not r:
            print(f"attempt {attempt}: not in block {target}")
            continue
        r1 = rpc(PUBLIC_RPC, "eth_getTransactionReceipt", [h1])
        blk = rpc(PUBLIC_RPC, "eth_getBlockByNumber", [r["blockNumber"], False])
        row = {"probe": "bundle", "route": "titan-bundle", "attempt": attempt, "tx": h2, "router_tx": h1,
               "router_tx_status": int(r1["status"], 16) if r1 else None, "status": int(r["status"], 16),
               "block": int(r["blockNumber"], 16), "tx_index": int(r["transactionIndex"], 16),
               "gas_used": int(r["gasUsed"], 16) + (int(r1["gasUsed"], 16) if r1 else 0),
               "builder_extra": bytes.fromhex(blk["extraData"][2:]).decode("utf-8", "replace")}
        for lg in r["logs"]:
            if lg["topics"][0] == topic:
                w = [int(lg["data"][2 + 64 * i: 2 + 64 * (i + 1)], 16) for i in range(5)]
                row.update(fresh=[names[i] for i in range(len(names)) if w[0] >> i & 1], formed=bool(w[1]),
                           mid=w[2] / 1e18 * 1e12, venues_used=w[3])
        with open(PROBES, "a") as f:
            f.write(json.dumps(row) + "\n")
        print(json.dumps(row))
        landed += 1
        if landed >= args.n:
            break


def wait(args):
    """How long until the reference forms for a transaction? Each block, a Titan bundle with one transaction that
    calls PropAmmReference.read(), which reverts without a quorum; a reverting transaction is not allowed in the
    bundle, so a failed attempt is never included and costs nothing. Records the blocks waited per success."""
    d = json.loads(DEPLOYMENT.read_text())
    me = sh(["cast", "wallet", "address", *ACCOUNT])
    waited, successes = 0, 0
    for attempt in range(args.max_blocks):
        nonce = int(rpc(PUBLIC_RPC, "eth_getTransactionCount", [me, "latest"]), 16)
        head = int(rpc(PUBLIC_RPC, "eth_blockNumber", []), 16)
        raw = sh(["cast", "mktx", d["PropAmmReference"], "read()", "--gas-limit", "3000000", "--nonce", str(nonce),
                  "--rpc-url", PUBLIC_RPC, *ACCOUNT, "--priority-gas-price", args.tip, "--gas-price", "1gwei"])
        h = sh(["cast", "keccak", raw])
        target = head + 1
        try:
            rpc(TITAN_RPC, "eth_sendBundle", [{"txs": [raw], "blockNumber": hex(target)}])
        except RuntimeError as e:
            print(f"bundle for {target} not accepted: {e}", file=sys.stderr)
        while int(rpc(PUBLIC_RPC, "eth_blockNumber", []), 16) < target:
            time.sleep(2)
        time.sleep(3)
        waited += 1
        r = rpc(PUBLIC_RPC, "eth_getTransactionReceipt", [h])
        blk = rpc(PUBLIC_RPC, "eth_getBlockByNumber", [hex(target), False])
        builder = bytes.fromhex(blk["extraData"][2:]).decode("utf-8", "replace")[:24]
        if r and int(r["status"], 16) == 1:
            row = {"probe": "wait", "route": "titan-bundle", "tx": h, "status": 1, "block": target,
                   "tx_index": int(r["transactionIndex"], 16), "gas_used": int(r["gasUsed"], 16),
                   "blocks_waited": waited, "builder_extra": builder}
            with open(PROBES, "a") as f:
                f.write(json.dumps(row) + "\n")
            print(json.dumps(row))
            successes += 1
            waited = 0
            if successes >= args.n:
                break
        else:
            print(f"block {target} ({builder}): no reading", flush=True)
    print(f"successes {successes}; blocks waited since the last success: {waited}")


def deploy_wake(_):
    d = json.loads(DEPLOYMENT.read_text())
    d["WakeProbe"] = create("src/probe/WakeProbe.sol:WakeProbe", d["PropAmmReference"])
    DEPLOYMENT.write_text(json.dumps(d, indent=2))
    print(json.dumps(d, indent=2))


def fund_wake(args):
    """Wraps `--wei` of ETH and sends the WETH to the WakeProbe."""
    d = json.loads(DEPLOYMENT.read_text())
    common = ["--rpc-url", PUBLIC_RPC, *ACCOUNT]
    sh(["cast", "send", WETH, "deposit()", "--value", args.wei, *common])
    sh(["cast", "send", WETH, "transfer(address,uint256)", d["WakeProbe"], args.wei, *common])
    print(sh(["cast", "call", WETH, "balanceOf(address)(uint256)", d["WakeProbe"], "--rpc-url", PUBLIC_RPC]))


def run_wake(args):
    """Each probe sells `--dust` WETH to every venue (a taker trade), then reads the venues and the reference."""
    d = json.loads(DEPLOYMENT.read_text())
    topic = sh(["cast", "keccak", WAKE_PROBED])
    names = d["venues"]
    for k in range(args.n):
        route = "titan" if k % 2 == 0 or args.titan_only else "public"
        raw = sh(["cast", "mktx", d["WakeProbe"], "probe(uint256)", args.dust, "--rpc-url", PUBLIC_RPC, *ACCOUNT,
                  "--gas-limit", "5000000", "--priority-gas-price", args.tip, "--gas-price", "1gwei"])
        tx = sh(["cast", "keccak", raw])
        try:
            rpc(TITAN_RPC if route == "titan" else PUBLIC_RPC, "eth_sendRawTransaction", [raw])
        except RuntimeError as e:
            print(f"wake probe {k} ({route}) not sent: {e}", file=sys.stderr)
            continue
        r = receipt(tx)
        row = {"k": k, "route": route, "probe": "wake", "tx": tx, "status": None, "dust_wei": int(args.dust)}
        if r:
            blk = rpc(PUBLIC_RPC, "eth_getBlockByNumber", [r["blockNumber"], False])
            row.update(status=int(r["status"], 16), block=int(r["blockNumber"], 16),
                       tx_index=int(r["transactionIndex"], 16), gas_used=int(r["gasUsed"], 16),
                       builder_extra=bytes.fromhex(blk["extraData"][2:]).decode("utf-8", "replace"),
                       fee_recipient=blk["miner"])
            for lg in r["logs"]:
                if lg["topics"][0] == topic:
                    w = [int(lg["data"][2 + 64 * i: 2 + 64 * (i + 1)], 16) for i in range(5)]
                    row.update(traded=[names[i] for i in range(len(names)) if w[0] >> i & 1],
                               fresh=[names[i] for i in range(len(names)) if w[1] >> i & 1],
                               formed=bool(w[2]), mid=w[3] / 1e18 * 1e12, venues_used=w[4])
        else:
            row["status"] = "not mined within 180 s"
        with open(PROBES, "a") as f:
            f.write(json.dumps(row) + "\n")
        print(json.dumps(row), flush=True)
        time.sleep(args.gap)


def summary(_):
    rows = [json.loads(l) for l in open(PROBES)]
    for probe, route in [(p, r) for p in ("direct", "router") for r in ("titan", "public")] + [("bundle", "titan-bundle")] + [("wake", r) for r in ("titan", "public")]:
        rs = [r for r in rows if r["route"] == route and r.get("probe", "direct") == probe and r.get("status") == 1]
        if not rs:
            continue
        formed = sum(r.get("formed", False) for r in rs)
        fresh = {}
        for r in rs:
            for v in r.get("fresh", []):
                fresh[v] = fresh.get(v, 0) + 1
        many = sum(len(r.get("fresh", [])) >= 3 for r in rs)
        print(f"{probe} via {route}: {len(rs)} mined, reference formed in {formed}, 3+ fresh venues in {many}; "
              f"fresh venues: {fresh}")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(required=True)
    sub.add_parser("deploy").set_defaults(f=deploy)
    p = sub.add_parser("run")
    p.add_argument("--n", type=int, default=20)
    p.add_argument("--tip", default="0.1gwei", help="priority fee per gas")
    p.add_argument("--gap", type=int, default=24, help="seconds between probes")
    p.add_argument("--router", action="store_true", help="probe through LambdaClass's router (RouterProbe)")
    p.set_defaults(f=run)
    sub.add_parser("summary").set_defaults(f=summary)
    sub.add_parser("deploy-router").set_defaults(f=deploy_router)
    b = sub.add_parser("bundle")
    b.add_argument("--n", type=int, default=5, help="stop after this many bundles land")
    b.add_argument("--max-blocks", type=int, default=60)
    b.add_argument("--tip", default="0.3gwei")
    b.set_defaults(f=bundle)
    sub.add_parser("deploy-wake").set_defaults(f=deploy_wake)
    fw = sub.add_parser("fund-wake")
    fw.add_argument("--wei", required=True)
    fw.set_defaults(f=fund_wake)
    rw = sub.add_parser("run-wake")
    rw.add_argument("--n", type=int, default=6)
    rw.add_argument("--dust", default=str(10**14), help="wei of WETH sold to each venue")
    rw.add_argument("--tip", default="0.1gwei")
    rw.add_argument("--gap", type=int, default=24)
    rw.add_argument("--titan-only", action="store_true")
    rw.set_defaults(f=run_wake)
    w = sub.add_parser("wait")
    w.add_argument("--n", type=int, default=3, help="stop after this many readings land")
    w.add_argument("--max-blocks", type=int, default=150)
    w.add_argument("--tip", default="0.3gwei")
    w.set_defaults(f=wait)
    a = ap.parse_args()
    a.f(a)

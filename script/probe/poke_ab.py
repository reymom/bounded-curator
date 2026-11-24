#!/usr/bin/env python3
"""Does a builder skip the makers' updates for a public transaction that reverts without them?

    python3 script/probe/poke_ab.py --probe 0x... [--n 12] [--min-filled 3]

Alternates two calls of the same PokeProbe, both public-mempool transactions with the same gas and tip:
  lenient  poke(makers, dust)                 never reverts; stale makers are skipped (P15's call)
  strict   pokeAtLeast(makers, dust, 3)       reverts unless at least three sales filled, as a swap that needs
                                              fresh makers does
The calls touch the makers at the same depth, so the arms differ only in whether the transaction reverts
when the makers are stale. One JSON line per transaction in script/probe/poke_ab.jsonl, with the block's
builder, our index and the makers' updates before it (verify_poke_probe.py).

The key is never read here: `cast` opens the keystore with the password file.
"""
import argparse
import json
import pathlib
import subprocess
import sys
import time

import requests

HERE = pathlib.Path(__file__).resolve().parent
LOG = HERE / "poke_ab.jsonl"
HOME = pathlib.Path.home()
SIGN = ["--keystore", str(HOME / ".foundry" / "keystores" / "uhi11-hookathon"),
        "--password-file", str(HOME / ".config" / "uhi11-hookathon" / "keystore.pass")]
WALLET = "0x8dB6f549d141271e8c328836863ED4f94C34Ce9F"
NODES = ["https://ethereum-rpc.publicnode.com", "https://eth.drpc.org"]
MAKERS = ["0x4367985A63063fc970b009c6E599e9225181f551", "0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a",
          "0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3", "0x71e790dd841c8A9061487cb3E78C288E75cE0B3d",
          "0x00000003f1ec2379e79F58E12EC6C4F51Ee92149"]


def rpc(method, params, url=None):
    last = None
    for attempt in range(8):
        u = url or NODES[attempt % len(NODES)]
        try:
            body = requests.post(u, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params},
                                 timeout=30).json()
        except (requests.RequestException, ValueError) as e:
            last = e
            time.sleep(2 + attempt)
            continue
        if "error" in body:
            raise RuntimeError(f"{method}: {body['error']}")
        return body["result"]
    raise RuntimeError(f"{method}: {last}")


def sh(args):
    out = subprocess.run(args, capture_output=True, text=True, cwd=HERE.parents[1])
    if out.returncode != 0:
        raise RuntimeError(f"{' '.join(args[:3])}: {out.stderr[-800:]}")
    return out.stdout.strip()


def nonce():
    return max(int(rpc("eth_getTransactionCount", [WALLET, t]), 16) for t in ("latest", "pending"))


def builder(number):
    b = rpc("eth_getBlockByNumber", [hex(number), False])
    return bytes.fromhex(b["extraData"][2:]).decode("utf-8", "replace").strip("\x00") or b["miner"]


def send(args, strict):
    n = nonce()
    makers = "[" + ",".join(MAKERS) + "]"
    call = (["pokeAtLeast(address[],uint256,uint256)", makers, args.dust, str(args.min_filled)] if strict
            else ["poke(address[],uint256)", makers, args.dust])
    raw = sh(["cast", "mktx", args.probe, *call, "--rpc-url", NODES[0], *SIGN, "--gas-limit", args.gas_limit,
              "--nonce", str(n), "--priority-gas-price", args.tip, "--gas-price", args.max_fee])
    tx = sh(["cast", "keccak", raw])
    start = int(rpc("eth_blockNumber", []), 16)
    for u in NODES:
        try:
            rpc("eth_sendRawTransaction", [raw], url=u)
        except RuntimeError as e:
            if "already known" not in str(e).lower():
                print(f"  {u}: {e}", file=sys.stderr)
    arm = "strict" if strict else "lenient"
    print(f"sent {arm} {tx} nonce {n} after block {start}", flush=True)
    seen, waited = start, []
    while True:
        r = rpc("eth_getTransactionReceipt", [tx])
        h = int(r["blockNumber"], 16) - 1 if r else int(rpc("eth_blockNumber", []), 16)
        for b in range(seen + 1, h + 1):
            waited.append([b, builder(b)])
        seen = max(seen, h)
        if r:
            break
        if int(rpc("eth_getTransactionCount", [WALLET, "latest"]), 16) > n:
            return {"arm": arm, "tx": tx, "outcome": "replaced", "waited": waited}
        if seen - start > args.max_wait:
            return {"arm": arm, "tx": tx, "outcome": "not included", "waited": waited}
        time.sleep(4)
    v = json.loads(sh([sys.executable, str(HERE / "verify_poke_probe.py"), tx]))
    v.update({"arm": arm, "waited": waited, "sent_after_block": start,
              "cost_eth": int(r["gasUsed"], 16) * int(r["effectiveGasPrice"], 16) / 1e18})
    return v


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--probe", required=True)
    ap.add_argument("--n", type=int, default=12)
    ap.add_argument("--dust", default="50000000000000")
    ap.add_argument("--min-filled", type=int, default=3)
    ap.add_argument("--gas-limit", default="1500000")
    ap.add_argument("--tip", default="0.1gwei")
    ap.add_argument("--max-fee", default="1gwei")
    ap.add_argument("--max-wait", type=int, default=40)
    ap.add_argument("--keep-eth", type=float, default=0.004)
    ap.add_argument("--start-k", type=int, default=0, help="resume: the first index, whose parity picks the arm")
    args = ap.parse_args()
    for k in range(args.start_k, args.start_k + args.n):
        if int(rpc("eth_getBalance", [WALLET, "latest"]), 16) / 1e18 < args.keep_eth:
            print("stopping: wallet ETH below the keeper's reserve")
            break
        rec = send(args, strict=bool(k % 2))
        rec["k"] = k
        with LOG.open("a") as fh:
            fh.write(json.dumps(rec) + "\n")
        fills = sum(1 for f in rec.get("fills", {}).values() if f[0])
        before = {m: i for m, i in rec.get("updates_before", {}).items() if i is not None}
        print(f"  #{k} {rec['arm']:7s} status {rec.get('status', rec.get('outcome'))} builder {rec.get('builder', '-')[:20]!r} "
              f"block {rec.get('block', '-')} idx {rec.get('index', '-')} fills {fills} updates before {before} "
              f"waited {[b for _, b in rec['waited']]}", flush=True)


if __name__ == "__main__":
    main()

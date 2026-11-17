#!/usr/bin/env python3
"""Which venues quote on mined state, and does the reference form?

For each block N given, every venue's two-sided 1 WETH quote is taken with a plain eth_call at
block N: the state after all of N's transactions, with N's own number and timestamp. That is what a
transaction at the bottom of block N would have read. The aggregation of PropAmmReference (median of
mids, outliers beyond the tolerance dropped, quorum) is then applied to the answers.

    python3 script/scan_mined_state.py --from 26341801 --to 26349001 --count 120 --out scan.json
    python3 script/scan_mined_state.py --blocks 26341805,26341810

Needs an archive RPC (MAINNET_RPC_URL, default https://eth.drpc.org). No keys.
"""

import argparse
import json
import os
import random
import sys
import time

import requests

WETH = "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
USDC = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
VENUES = {
    "Fermi": "0x5979458912f80b96d30d4220af8e2e4925a33320",
    "Kipseli": "0x71e790dd841c8a9061487cb3e78c288e75ce0b3d",
    "Bebop": "0xb09aaa8933626d7e4c48d65dad2d77021cfbca9a",
    "Tempest": "0x00000003f1ec2379e79f58e12ec6c4f51ee92149",
    "TaurusFi": "0x20861433d9119b866eeb398cb1ad46652a3cf953",
    "Metric": "0x99ab7c1c5eab47801f7937075998527a550fba8a",
    "ElZorro": "0xcf211b4dd0d2be5c173ea57bcf938fc61d1d3bd3",
    "Stelaxis": "0x77047af6cd8f7f84d96a020a2833d24916b75fde",
    "Goliath": "0x4367985a63063fc970b009c6e599e9225181f551",
}
CHEAP_FIVE = ["Stelaxis", "Goliath", "Bebop", "TaurusFi", "ElZorro"]
QUOTE_SELECTOR = "0xb6466384"  # quote(address,address,uint256)
BASE_AMOUNT = 10**18
MAX_AMOUNT = 2**128 - 1
SCALE = 10**18


def word(value):
    if isinstance(value, str):
        value = int(value, 16)
    return format(value, "064x")


def quote_call(venue, token_in, token_out, amount):
    return {"to": venue, "data": QUOTE_SELECTOR + word(token_in) + word(token_out) + word(amount), "gas": hex(1_000_000)}


class Rpc:
    def __init__(self, url):
        self.url = url
        self.session = requests.Session()

    def call(self, method, params):
        for attempt in range(8):
            try:
                r = self.session.post(
                    self.url, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=30
                )
                if r.status_code == 429:
                    raise RuntimeError("rate limited")
                body = r.json()
            except Exception:
                time.sleep(1.5 * (attempt + 1))
                continue
            if "error" in body:
                message = str(body["error"].get("message", ""))
                if "rate" in message.lower() or "limit" in message.lower() or "timeout" in message.lower():
                    time.sleep(1.5 * (attempt + 1))
                    continue
                return None, body["error"]
            return body["result"], None
        raise RuntimeError(f"{method} kept failing")

    def eth_call(self, call, block):
        """The uint256 a call returns, or None with the revert data."""
        result, error = self.call("eth_call", [call, hex(block)])
        if error is not None:
            return None, str(error.get("data") or error.get("message"))[:74]
        if not result or len(result) < 66:
            return None, "no data"
        return int(result[2:66], 16), None


def read_block(rpc, block):
    header, _ = rpc.call("eth_getBlockByNumber", [hex(block), False])
    venues = {}
    for name, venue in VENUES.items():
        quote_out, error = rpc.eth_call(quote_call(venue, WETH, USDC, BASE_AMOUNT), block)
        if quote_out is None or quote_out == 0 or quote_out > MAX_AMOUNT:
            venues[name] = {"ok": False, "side": "bid", "error": error}
            continue
        base_out, error = rpc.eth_call(quote_call(venue, USDC, WETH, quote_out), block)
        if base_out is None or base_out == 0 or base_out > BASE_AMOUNT:
            venues[name] = {"ok": False, "side": "ask", "error": error, "bid": quote_out * SCALE // BASE_AMOUNT}
            continue
        bid = quote_out * SCALE // BASE_AMOUNT
        ask = -(-quote_out * SCALE // base_out)
        venues[name] = {"ok": True, "bid": bid, "ask": ask, "mid": (bid + ask) // 2}
    return {
        "block": block,
        "timestamp": int(header["timestamp"], 16),
        "venues": venues,
        "all": aggregate(venues, list(VENUES)),
        "cheap5": aggregate(venues, CHEAP_FIVE),
    }


def median(sorted_values):
    n = len(sorted_values)
    return sorted_values[n // 2] if n % 2 else (sorted_values[n // 2 - 1] + sorted_values[n // 2]) // 2


def aggregate(venues, names, max_deviation_bps=50, min_venues=3):
    """PropAmmReference's aggregation over the venues in `names`."""
    mids = sorted(venues[n]["mid"] for n in names if venues[n]["ok"])
    if not mids:
        return {"quoted": 0, "used": 0, "ok": False, "mid": 0}
    first = median(mids)
    tolerance = first * max_deviation_bps // 10_000
    kept = [m for m in mids if abs(m - first) <= tolerance]
    return {
        "quoted": len(mids),
        "used": len(kept),
        "ok": len(kept) >= min_venues,
        "mid": median(kept) if kept else 0,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--rpc", default=os.environ.get("MAINNET_RPC_URL", "https://eth.drpc.org"))
    parser.add_argument("--blocks", help="comma-separated block numbers")
    parser.add_argument("--from", dest="start", type=int)
    parser.add_argument("--to", dest="end", type=int)
    parser.add_argument("--count", type=int, default=50, help="blocks sampled uniformly from the range")
    parser.add_argument("--step", type=int, help="take every step-th block of the range instead of sampling")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--out")
    args = parser.parse_args()

    if args.blocks:
        blocks = [int(b) for b in args.blocks.split(",")]
    elif args.step:
        blocks = list(range(args.start, args.end + 1, args.step))
    else:
        blocks = sorted(random.Random(args.seed).sample(range(args.start, args.end + 1), args.count))

    rpc = Rpc(args.rpc)
    rows = []
    for block in blocks:
        row = read_block(rpc, block)
        rows.append(row)
        quoting = [n for n, v in row["venues"].items() if v["ok"]]
        stamp = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(row["timestamp"]))
        print(
            f"{block} {stamp} quoting {len(quoting)}: {','.join(quoting) or '-'} | "
            f"all9 ok={row['all']['ok']} used={row['all']['used']} mid={row['all']['mid'] / 1e6:.3f} | "
            f"cheap5 ok={row['cheap5']['ok']} used={row['cheap5']['used']}",
            file=sys.stderr,
            flush=True,
        )

    n = len(rows)
    summary = {
        "blocks": n,
        "reference_forms_all9": sum(r["all"]["ok"] for r in rows),
        "reference_forms_cheap5": sum(r["cheap5"]["ok"] for r in rows),
        "venue_quotes": {name: sum(r["venues"][name]["ok"] for r in rows) for name in VENUES},
    }
    print(json.dumps(summary, indent=1))
    if args.out:
        with open(args.out, "w") as f:
            json.dump({"summary": summary, "rows": rows}, f, indent=1)
            f.write("\n")


if __name__ == "__main__":
    main()

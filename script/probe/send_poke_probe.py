#!/usr/bin/env python3
"""Send one PokeProbe.poke through one submission path and wait for its receipt.

    python3 script/probe/send_poke_probe.py --probe 0x... --path a|b|c

    a  public mempool: eth_sendRawTransaction on the public RPC
    b  private transaction to Titan only: eth_sendRawTransaction on Titan's RPC
    c  Titan eth_sendBundle of the single transaction, for the next block, retried every block

Refuses to send while the base fee is above 0.5 gwei. The nonce is read (`pending`) right before signing.
The key is never read here: `cast` opens the keystore with the password file.
"""
import argparse
import json
import pathlib
import subprocess
import sys
import time

import requests

HOME = pathlib.Path.home()
SIGN = ["--keystore", str(HOME / ".foundry" / "keystores" / "uhi11-hookathon"),
        "--password-file", str(HOME / ".config" / "uhi11-hookathon" / "keystore.pass")]
PUBLIC_RPC = "https://ethereum-rpc.publicnode.com"
TITAN_RPC = "https://rpc.titanbuilder.xyz"
MAKERS = ["0x4367985A63063fc970b009c6E599e9225181f551", "0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a",
          "0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3", "0x71e790dd841c8A9061487cb3E78C288E75cE0B3d",
          "0x00000003f1ec2379e79F58E12EC6C4F51Ee92149"]
MAX_BASE_FEE = 500_000_000


def sh(args):
    out = subprocess.run(args, capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"command failed: {' '.join(args[:4])}\n{out.stderr[-1500:]}")
    return out.stdout.strip()


def rpc(url, method, params):
    r = requests.post(url, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=30).json()
    if "error" in r:
        raise RuntimeError(f"{method} on {url}: {r['error']}")
    return r["result"]


def head():
    return int(rpc(PUBLIC_RPC, "eth_blockNumber", []), 16)


def wait_base_fee():
    while True:
        b = rpc(PUBLIC_RPC, "eth_getBlockByNumber", ["latest", False])
        if int(b["baseFeePerGas"], 16) <= MAX_BASE_FEE:
            return
        print("base fee too high, waiting", flush=True)
        time.sleep(12)


def mktx(probe, me, dust, tip, gas_limit):
    nonce = int(rpc(PUBLIC_RPC, "eth_getTransactionCount", [me, "pending"]), 16)
    raw = sh(["cast", "mktx", probe, "poke(address[],uint256)", "[" + ",".join(MAKERS) + "]", dust,
              "--rpc-url", PUBLIC_RPC, *SIGN, "--gas-limit", gas_limit, "--nonce", str(nonce),
              "--priority-gas-price", tip, "--gas-price", "0.6gwei"])
    return raw, sh(["cast", "keccak", raw]), nonce


def receipt(tx):
    r = rpc(PUBLIC_RPC, "eth_getTransactionReceipt", [tx])
    if not r:
        return None
    return {"tx": tx, "block": int(r["blockNumber"], 16), "index": int(r["transactionIndex"], 16),
            "status": int(r["status"], 16), "gas_used": int(r["gasUsed"], 16),
            "effective_gas_price": int(r["effectiveGasPrice"], 16)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--probe", required=True)
    ap.add_argument("--path", required=True, choices=["a", "b", "c"])
    ap.add_argument("--dust", default="50000000000000")
    ap.add_argument("--gas-limit", default="1500000")
    ap.add_argument("--max-blocks", type=int, default=120)
    args = ap.parse_args()
    me = sh(["cast", "wallet", "address", *SIGN])
    wait_base_fee()

    if args.path in ("a", "b"):
        raw, tx, nonce = mktx(args.probe, me, args.dust, "0.05gwei", args.gas_limit)
        url = PUBLIC_RPC if args.path == "a" else TITAN_RPC
        sent = rpc(url, "eth_sendRawTransaction", [raw])
        print(f"sent {tx} nonce {nonce} via {url}: {sent}", flush=True)
        start = head()
        while head() < start + args.max_blocks:
            r = receipt(tx)
            if r:
                r["path"], r["attempt"] = args.path, 0
                print(json.dumps(r))
                return
            time.sleep(6)
        sys.exit(f"NOT INCLUDED within {args.max_blocks} blocks: {tx} nonce {nonce} (still pending, not replaced)")

    for attempt in range(args.max_blocks):
        wait_base_fee()
        target = head() + 1
        raw, tx, nonce = mktx(args.probe, me, args.dust, "0.15gwei", args.gas_limit)
        try:
            rpc(TITAN_RPC, "eth_sendBundle", [{"txs": [raw], "blockNumber": hex(target)}])
        except RuntimeError as e:
            print(f"bundle for {target} not accepted: {e}", file=sys.stderr)
        while head() < target:
            time.sleep(2)
        time.sleep(3)
        r = receipt(tx)
        if r:
            r["path"], r["attempt"] = "c", attempt
            print(json.dumps(r))
            return
        print(f"attempt {attempt}: not in block {target}", flush=True)
    sys.exit("not included within the block limit")


if __name__ == "__main__":
    main()

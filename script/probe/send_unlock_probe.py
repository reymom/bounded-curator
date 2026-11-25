#!/usr/bin/env python3
"""Deploy the UnlockProbe, fund it, and send one probe call as a Titan bundle with free retries.

    python3 script/probe/send_unlock_probe.py deploy
    python3 script/probe/send_unlock_probe.py fund  --probe 0x... --wei 1000000000000000
    python3 script/probe/send_unlock_probe.py send  --probe 0x...
    python3 script/probe/send_unlock_probe.py sweep --probe 0x...

`deploy`, `fund` and `sweep` are ordinary mainnet transactions from the project wallet. `send` offers one
signed transaction to Titan's builder as an `eth_sendBundle` for the next block, block after block, until it is
included. The probe never reverts on the reference not forming, so the first inclusion answers the question; a
block Titan does not build simply does not include the bundle, and nothing is paid for it.

The wallet is the project keystore. The key is never read here: `cast` and `forge` open the keystore with the
password file. The live keeper signs with the same wallet; `send` reads the account nonce again before every
attempt, so it follows whatever the keeper's transactions did to it.
"""
import argparse
import json
import pathlib
import subprocess
import sys
import time

import requests

HOME = pathlib.Path.home()
KEYSTORE = str(HOME / ".foundry" / "keystores" / "uhi11-hookathon")
PASSWORD_FILE = str(HOME / ".config" / "uhi11-hookathon" / "keystore.pass")
SIGN = ["--keystore", KEYSTORE, "--password-file", PASSWORD_FILE]
ROOT = pathlib.Path(__file__).resolve().parents[2]

PUBLIC_RPC = "https://ethereum-rpc.publicnode.com"
TITAN_RPC = "https://rpc.titanbuilder.xyz"
WETH = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
# The reference the deployed vault (0x21d4...6800) reads.
REFERENCE = "0x034e11d2edE32c789AD6BB6Bc325700f67AfD3cb"
GAS_LIMIT = "4000000"


def sh(args):
    out = subprocess.run(args, cwd=ROOT, capture_output=True, text=True)
    if out.returncode != 0:
        # The command line holds paths only, never the key or the password.
        sys.exit(f"command failed: {' '.join(args[:4])}\n{out.stderr[-2000:]}")
    return out.stdout.strip()


def rpc(url, method, params):
    r = requests.post(url, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=30).json()
    if "error" in r:
        raise RuntimeError(f"{method} on {url}: {r['error']}")
    return r["result"]


def deploy(args):
    out = sh(["forge", "create", "script/probe/UnlockProbe.sol:UnlockProbe", "--rpc-url", PUBLIC_RPC, "--broadcast",
              *SIGN, "--priority-gas-price", args.tip, "--gas-price", args.max_fee,
              "--constructor-args", REFERENCE])
    print(out)


def fund(args):
    common = ["--rpc-url", PUBLIC_RPC, *SIGN, "--priority-gas-price", args.tip, "--gas-price", args.max_fee]
    sh(["cast", "send", WETH, "deposit()", "--value", args.wei, *common])
    sh(["cast", "send", WETH, "transfer(address,uint256)", args.probe, args.wei, *common])
    print(sh(["cast", "call", WETH, "balanceOf(address)(uint256)", args.probe, "--rpc-url", PUBLIC_RPC]))


def sweep(args):
    common = ["--rpc-url", PUBLIC_RPC, *SIGN, "--priority-gas-price", args.tip, "--gas-price", args.max_fee]
    for token in (WETH, "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"):
        sh(["cast", "send", args.probe, "sweep(address)", token, *common])


def send(args):
    me = sh(["cast", "wallet", "address", *SIGN])
    for attempt in range(args.max_blocks):
        head = int(rpc(PUBLIC_RPC, "eth_blockNumber", []), 16)
        nonce = int(rpc(PUBLIC_RPC, "eth_getTransactionCount", [me, "latest"]), 16)
        raw = sh(["cast", "mktx", args.probe, "probe(uint256,uint256)", args.dust, args.min_out,
                  "--rpc-url", PUBLIC_RPC, *SIGN, "--gas-limit", GAS_LIMIT, "--nonce", str(nonce),
                  "--priority-gas-price", args.tip, "--gas-price", args.max_fee])
        tx = sh(["cast", "keccak", raw])  # Titan's RPC returns no hash
        target = head + 1
        try:
            rpc(TITAN_RPC, "eth_sendBundle", [{"txs": [raw], "blockNumber": hex(target)}])
        except RuntimeError as e:
            print(f"bundle for {target} not accepted: {e}", file=sys.stderr)
        while int(rpc(PUBLIC_RPC, "eth_blockNumber", []), 16) < target:
            time.sleep(2)
        time.sleep(3)
        r = rpc(PUBLIC_RPC, "eth_getTransactionReceipt", [tx])
        if r:
            print(json.dumps({"tx": tx, "block": int(r["blockNumber"], 16), "index": int(r["transactionIndex"], 16),
                              "status": int(r["status"], 16), "gas_used": int(r["gasUsed"], 16),
                              "effective_gas_price": int(r["effectiveGasPrice"], 16), "attempt": attempt}))
            print(f"verify: python3 script/probe/verify_unlock_probe.py {tx}")
            return
        print(f"attempt {attempt}: not in block {target}", flush=True)
    sys.exit("not included within the block limit")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, fn in (("deploy", deploy), ("fund", fund), ("send", send), ("sweep", sweep)):
        p = sub.add_parser(name)
        p.set_defaults(fn=fn)
        # The keeper's fees: 0.15 gwei priority, 1 gwei max.
        p.add_argument("--tip", default="0.15gwei")
        p.add_argument("--max-fee", default="1gwei")
        if name != "deploy":
            p.add_argument("--probe", required=True)
        if name == "fund":
            p.add_argument("--wei", default="1000000000000000")
        if name == "send":
            p.add_argument("--dust", default="50000000000000", help="WETH wei sold to each maker")
            p.add_argument("--min-out", default="82500", help="least USDC (6 decimals) from each maker")
            p.add_argument("--max-blocks", type=int, default=300)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()

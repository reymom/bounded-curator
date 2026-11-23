#!/usr/bin/env python3
"""After inclusion: what came before the UnlockProbe in its block, and what did it see?

    python3 script/probe/verify_unlock_probe.py <tx hash> [--rpc URL]

Lists the transactions of the block ahead of the probe's, marks the makers' quote updates (a call to the
Flashbots priority update registry, with the target decoded from its calldata, or a call to a maker's address
from anyone but the probe), and decodes the probe's `UnlockProbed` event. For each of the seven makers it prints
whether the sale filled and whether an update of that maker came earlier in the block.
"""
import argparse
import json
import subprocess
import sys

import requests

RPC = "https://ethereum-rpc.publicnode.com"
TITAN_DATA = "https://eu.data.titanbuilder.xyz/data"
REGISTRY = "0xda7afeed021eafc1c1af9c362de477dad0396b81"
SEL_UPDATE = "0xa9114b0f"  # updateState(address,uint256,uint32,uint256[])
SEL_BATCH = "0xe50de8ea"   # batchUpdateStateWithSignature((address,address,uint256,uint32,uint256[],bytes)[])
EVENT = "UnlockProbed(uint256,uint256,bool,uint256,uint256,uint256)"
# In the order of UnlockProbe.makers(): bit i of the woken mask.
MAKERS = [
    ("Stelaxis", "0x77047af6cd8f7f84d96a020a2833d24916b75fde"),
    ("Goliath", "0x4367985a63063fc970b009c6e599e9225181f551"),
    ("Bebop", "0xb09aaa8933626d7e4c48d65dad2d77021cfbca9a"),
    ("ElZorro", "0xcf211b4dd0d2be5c173ea57bcf938fc61d1d3bd3"),
    ("Metric", "0x99ab7c1c5eab47801f7937075998527a550fba8a"),
    ("Kipseli", "0x71e790dd841c8a9061487cb3e78c288e75ce0b3d"),
    ("Tempest", "0x00000003f1ec2379e79f58e12ec6c4f51ee92149"),
]
# Venues behind the reference that the probe does not sell to.
OTHERS = {
    "0x20861433d9119b866eeb398cb1ad46652a3cf953": "TaurusFi",
    "0x5979458912f80b96d30d4220af8e2e4925a33320": "Fermi",
}


def rpc(url, method, params):
    r = requests.post(url, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=30).json()
    if "error" in r:
        raise RuntimeError(f"{method}: {r['error']}")
    return r["result"]


def word(data, i):
    return data[i * 64:(i + 1) * 64]


def addr(w):
    return "0x" + w[-40:]


def registry_targets(inp):
    sel, data = inp[:10], inp[10:]
    if sel == SEL_UPDATE:
        return [addr(word(data, 0))]
    if sel == SEL_BATCH:
        arr = int(word(data, 0), 16) * 2
        n = int(data[arr:arr + 64], 16)
        base = arr + 64
        out = []
        for k in range(n):
            off = int(data[base + 64 * k: base + 64 * (k + 1)], 16) * 2
            out.append(addr(data[base + off: base + off + 64]))
        return out
    return []


def titan_addresses():
    """Quote and priced addresses from Titan's list, as address -> maker; empty when the endpoint is unreachable."""
    try:
        r = requests.post(TITAN_DATA, json={"jsonrpc": "2.0", "id": 1, "method": "titan_getPammVenues", "params": []},
                          timeout=20).json()["result"]["venues"]
    except Exception:
        return {}
    out = {}
    for v in r:
        for a in [v["quoteAddress"], *v["pricedAddresses"]]:
            out.setdefault(a.lower(), v["maker"])
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("tx")
    ap.add_argument("--rpc", default=RPC)
    args = ap.parse_args()

    names = {a: n for n, a in MAKERS}
    names.update(OTHERS)
    for a, m in titan_addresses().items():
        names.setdefault(a, m)

    receipt = rpc(args.rpc, "eth_getTransactionReceipt", [args.tx])
    if not receipt:
        sys.exit("no receipt: the transaction is not mined")
    block = rpc(args.rpc, "eth_getBlockByNumber", [receipt["blockNumber"], True])
    index = int(receipt["transactionIndex"], 16)
    probe = receipt["to"].lower()
    builder = bytes.fromhex(block["extraData"][2:]).decode("utf-8", "replace")
    print(f"block {int(block['number'], 16)}  builder {builder!r}  probe at index {index} of {len(block['transactions'])}"
          f"  status {int(receipt['status'], 16)}  gas {int(receipt['gasUsed'], 16)}")

    updated = {}  # name -> index of its first update before the probe
    for t in block["transactions"][:index]:
        i = int(t["transactionIndex"], 16)
        to = (t.get("to") or "").lower()
        targets = []
        if to == REGISTRY:
            targets = registry_targets(t["input"])
        elif to in names and t["from"].lower() != probe:
            targets = [to]
        for tg in targets:
            kind = "registry" if to == REGISTRY else "direct"
            name = names.get(tg.lower(), tg.lower())
            updated.setdefault(name, i)
            print(f"  {i:4d} update  {name:10s} via {kind}  {t['hash']}")
    print(f"  ({index} transactions before the probe; updates marked: {len(updated)} makers)")

    topic = subprocess.run(["cast", "keccak", EVENT], capture_output=True, text=True).stdout.strip()
    log = next((lg for lg in receipt["logs"] if lg["topics"][0] == topic and lg["address"].lower() == probe), None)
    if not log:
        sys.exit("no UnlockProbed event in the receipt")
    d = log["data"][2:]
    mask, formed, mid, used, cb_gas = (int(word(d, i), 16) for i in range(5))
    print(f"\nUnlockProbed: woken mask {mask:#09b}  formed {bool(formed)}  mid {mid / 1e6:.2f} USDC/WETH"
          f"  venues used {used}  callback gas {cb_gas}")
    print(f"{'maker':10s} sale  update-before-probe")
    for i, (name, _) in enumerate(MAKERS):
        print(f"{name:10s} {'fill' if mask >> i & 1 else '----'}  {updated.get(name, 'none')}")
    landed = sum(1 for n, _ in MAKERS if n in updated)
    print(f"\nupdates landed before the probe for {landed} of 7 makers; reference formed: {bool(formed)}")


if __name__ == "__main__":
    main()

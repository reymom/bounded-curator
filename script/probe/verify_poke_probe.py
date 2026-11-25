#!/usr/bin/env python3
"""After inclusion: which sales filled, and which makers' quote updates came before the PokeProbe's transaction?

    python3 script/probe/verify_poke_probe.py <tx hash>

Reuses the update decoding of verify_unlock_probe.py. Prints one JSON line: block, builder (extraData), index,
transactions in the block, per-maker fill and USDC out, per-maker index of the first earlier update.
"""
import json
import subprocess
import sys

sys.path.insert(0, __import__("os").path.dirname(__file__))
from verify_unlock_probe import REGISTRY, OTHERS, MAKERS, registry_targets, rpc, RPC, titan_addresses, word  # noqa: E402

TOPIC = subprocess.run(["cast", "keccak", "Poked(uint256,address,bool,uint256)"], capture_output=True, text=True).stdout.strip()
FIVE = ["Goliath", "Bebop", "ElZorro", "Kipseli", "Tempest"]


def main():
    tx = sys.argv[1]
    names = {a: n for n, a in MAKERS}
    names.update(OTHERS)
    for a, m in titan_addresses().items():
        names.setdefault(a, m)
    receipt = rpc(RPC, "eth_getTransactionReceipt", [tx])
    block = rpc(RPC, "eth_getBlockByNumber", [receipt["blockNumber"], True])
    index = int(receipt["transactionIndex"], 16)
    probe = receipt["to"].lower()
    updated, unknown = {}, []
    for t in block["transactions"][:index]:
        i = int(t["transactionIndex"], 16)
        to = (t.get("to") or "").lower()
        targets = []
        if to == REGISTRY:
            targets = registry_targets(t["input"])
        elif to in names and t["from"].lower() != probe:
            targets = [to]
        for tg in targets:
            n = names.get(tg.lower())
            if n is None:
                unknown.append([i, tg.lower()])
            else:
                updated.setdefault(n, i)
    fills = {}
    for lg in receipt["logs"]:
        if lg["address"].lower() == probe and lg["topics"][0] == TOPIC:
            maker = "0x" + lg["topics"][2][-40:]
            d = lg["data"][2:]
            fills[names.get(maker, maker)] = [bool(int(word(d, 0), 16)), int(word(d, 1), 16)]
    print(json.dumps({"tx": tx, "block": int(block["number"], 16),
                      "builder": bytes.fromhex(block["extraData"][2:]).decode("utf-8", "replace"),
                      "index": index, "ntx": len(block["transactions"]), "status": int(receipt["status"], 16),
                      "gas_used": int(receipt["gasUsed"], 16), "fills": fills,
                      "updates_before": {n: updated.get(n) for n in FIVE}, "other_updates": updated,
                      "unidentified_updates": unknown}))


if __name__ == "__main__":
    main()

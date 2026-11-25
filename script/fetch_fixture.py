#!/usr/bin/env python3
"""Capture a propAMM state fixture for the fork tests.

Fetches Titan's state overrides for the block being built (titan_getPammVenues),
deep-merges every maker's entry and writes them flattened, so the Foundry test
can replay them with vm.store / vm.deal / vm.setNonceUnsafe / vm.etch on a fork
of the parent block.

    python3 script/fetch_fixture.py                # test/fixtures/titan_<block>.json
    python3 script/fetch_fixture.py --out some.json

Only public endpoints, no keys.
"""

import argparse
import json
import os
import sys
import time

import requests

TITAN_URL = "https://eu.data.titanbuilder.xyz/data"
DEFAULT_RPC = "https://ethereum-rpc.publicnode.com"
BEACON_GENESIS = 1606824023
SECONDS_PER_SLOT = 12


def rpc(url, method, params):
    r = requests.post(url, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=20)
    r.raise_for_status()
    body = r.json()
    if "error" in body:
        raise RuntimeError(f"{method}: {body['error']}")
    return body["result"]


def word(value):
    """Left-pad a hex quantity or word to 32 bytes."""
    return "0x" + value[2:].rjust(64, "0")


def merge(venues):
    """Deep merge of every entry's stateOverride, keyed by lower-case address."""
    merged = {}
    for venue in venues:
        for account, override in venue["stateOverride"].items():
            target = merged.setdefault(account.lower(), {})
            for key, value in override.items():
                if key in ("stateDiff", "state"):
                    target.setdefault(key, {}).update(value)
                else:
                    target[key] = value
    return merged


def capture(rpc_url):
    """Titan's overrides for the block being built, as a fixture dict. Exits when there are none."""
    args = argparse.Namespace(rpc=rpc_url)
    venues = rpc(TITAN_URL, "titan_getPammVenues", [])["venues"]
    if not venues:
        sys.exit("Titan returned no venues")

    newest = max(venues, key=lambda v: v["slot"])
    slot, target_block = newest["slot"], newest["blockNumber"]
    stale = [v["maker"] for v in venues if v["slot"] != slot]
    if stale:
        print(f"warning: entries from an older slot than {slot}: {stale}", file=sys.stderr)

    # The overrides sit on top of the parent block's state. Wait for the RPC to have it.
    fork_block = target_block - 1
    parent = None
    for _ in range(10):
        parent = rpc(args.rpc, "eth_getBlockByNumber", [hex(fork_block), False])
        if parent:
            break
        time.sleep(1)
    if not parent:
        sys.exit(f"RPC does not have block {fork_block}")
    head = int(rpc(args.rpc, "eth_blockNumber", []), 16)

    merged = merge(venues)
    storage = {"accounts": [], "slots": [], "values": []}
    balances = {"accounts": [], "values": []}
    nonces = {"accounts": [], "values": []}
    code = {"accounts": [], "values": []}
    full_state = []
    for account in sorted(merged):
        override = merged[account]
        if "state" in override:
            # `state` replaces the whole storage of the account, which a fork test
            # cannot reproduce (no cheatcode clears unknown slots). Its slots are
            # written like a stateDiff and the account is flagged.
            full_state.append(account)
        slots = {**override.get("state", {}), **override.get("stateDiff", {})}
        for key in sorted(slots):
            storage["accounts"].append(account)
            storage["slots"].append(word(key))
            storage["values"].append(word(slots[key]))
        if "balance" in override:
            balances["accounts"].append(account)
            balances["values"].append(str(int(override["balance"], 16)))
        if "nonce" in override:
            nonces["accounts"].append(account)
            nonces["values"].append(str(int(override["nonce"], 16)))
        if override.get("code"):
            code["accounts"].append(account)
            code["values"].append(override["code"])

    fixture = {
        "source": TITAN_URL,
        "capturedAt": int(time.time()),
        "headAtCapture": head,
        "forkBlock": fork_block,
        "forkBlockTime": int(parent["timestamp"], 16),
        "forkBaseFee": int(parent.get("baseFeePerGas", "0x0"), 16),
        "targetBlock": target_block,
        "targetSlot": slot,
        "targetTime": BEACON_GENESIS + SECONDS_PER_SLOT * slot,
        "makers": [
            {
                "maker": v["maker"],
                "quoteAddress": v["quoteAddress"],
                "slot": v["slot"],
                "blockNumber": v["blockNumber"],
                "pricedAddresses": len(v["pricedAddresses"]),
            }
            for v in venues
        ],
        "fullStateAccounts": full_state,
        "storage": storage,
        "balances": balances,
        "nonces": nonces,
        "code": code,
    }
    return fixture


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--rpc", default=os.environ.get("MAINNET_RPC_URL", DEFAULT_RPC))
    parser.add_argument("--out", default=None)
    args = parser.parse_args()

    fixture = capture(args.rpc)
    target_block, slot, fork_block, head = (
        fixture["targetBlock"],
        fixture["targetSlot"],
        fixture["forkBlock"],
        fixture["headAtCapture"],
    )
    venues = fixture["makers"]
    storage, balances, code, full_state = (
        fixture["storage"],
        fixture["balances"],
        fixture["code"],
        fixture["fullStateAccounts"],
    )

    out = args.out or os.path.join(os.path.dirname(__file__), "..", "test", "fixtures", f"titan_{target_block}.json")
    out = os.path.normpath(out)
    with open(out, "w") as f:
        json.dump(fixture, f, indent=1)
        f.write("\n")
    print(
        f"{out}: target block {target_block} (slot {slot}), fork at {fork_block}, head {head}, "
        f"{len(venues)} maker entries, {len(storage['slots'])} slots, {len(balances['accounts'])} balances, "
        f"{len(code['accounts'])} code overrides, {len(full_state)} full-state accounts"
    )


if __name__ == "__main__":
    main()

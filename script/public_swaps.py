#!/usr/bin/env python3
"""Public-mempool swaps through the aggregator vault, one at a time, to measure which builders fill them.

  python3 script/public_swaps.py run   [--n 20] [--usdc-in 1.2] [--weth-in 0.0006] [--gas estimate|N] [--dry-run]
  python3 script/public_swaps.py report

Each swap is an ordinary Universal Router `execute` (V4_SWAP, SETTLE_ALL, TAKE_ALL) sent to public
nodes, not a bundle. Nothing tells a builder about the makers: the only way their quote updates can
land in front of the swap is the builder's own conditional inclusion, matching the hook's dust sales to
the makers inside `beforeSwap`. The direction alternates, USDC in then WETH in, so the wallet's
inventory stays where it was. A swap that lands in a block without the makers' updates reverts with
`NoFreshPrice()` and pays its gas.

The gas limit must leave the block reference its `minReadGas` (2,231,746 with the default 200,000 venue gas) at the read. Under it the swap reverts
with `ReadGasTooLow` even when the makers are fresh, so a builder has no reason to place their updates: the first
seven swaps of the log, sent with 3M, are that case, not a measure of the builders.

For every swap the log keeps: the blocks it waited through and who built them, the block that took it,
its builder, our index, status, gas, the makers' updates in that block before our transaction and how
far before it, and what the swap paid against Uniswap v3's price. One JSON line per swap in
script/live/public_swaps.jsonl.

`LIVE_TAG=v21` (as for aggregator_run.py) targets vault 2.1: its deployment file, and the log
script/live/public_swaps_v21.jsonl. For it the gas limit is not chosen here: `--gas estimate` (the
default with a tag) asks the public node for `eth_estimateGas`, as a wallet does, and sends with that
limit; the log keeps the estimate next to the gas used, and which path (makers, Uniswap v3 or the hookless v4 pool) filled.
Without a tag the limit stays 6M by default, as vault 2 needs.

Signed by the project keystore through Foundry, like aggregator_run.py; the key is never read here.
"""
import argparse
import json
import statistics
import sys
import time
from collections import defaultdict

import requests

import aggregator_run as ar

_rpc = ar.rpc


def _rpc_retry(method, params, url=None):
    """`aggregator_run.rpc`, retried on a dropped connection, alternating public nodes when no node is named.
    A node's JSON-RPC error (a revert, "already known") is not retried."""
    urls = [url] if url else ([ar.RPC] if ar.LOCAL else [ar.RPC, "https://eth.drpc.org"])
    last = None
    for attempt in range(8):
        try:
            return _rpc(method, params, url=urls[attempt % len(urls)])
        except (requests.RequestException, ValueError) as e:
            last = e
            time.sleep(2 + attempt)
    raise ar.Fail(f"{method}: {last}")


ar.rpc = _rpc_retry

LOG = ar.LIVE_DIR / f"public_swaps{ar.SUFFIX}.jsonl"
# Two public nodes, so the swap reaches the mempool quickly; a rehearsal's local node only.
BROADCAST = [ar.RPC] if ar.LOCAL else [ar.RPC, "https://eth.drpc.org"]
TITAN_FEE_RECIPIENT = "0x4838b106fce9647bdf1e7877bf73ce8b0bad5f97"


def builder_of(block):
    extra = bytes.fromhex(block["extraData"][2:]).decode("utf-8", "replace").strip("\x00")
    return extra or block["miner"].lower()


def short(name):
    low = name.lower()
    for k in ("titan", "quasar", "buildernet", "beaverbuild", "rsync", "eureka", "flashbots", "bob"):
        if k in low:
            return k
    return name[:24]


def encode(d, zero_for_one, amount_in, min_out):
    key = ar.pool_key(d)
    tin, tout = (ar.USDC, ar.WETH) if zero_for_one else (ar.WETH, ar.USDC)
    p0 = ar.sh(["cast", "abi-encode", "f(((address,address,uint24,int24,address),bool,uint128,uint128,bytes))",
                f"({key},{'true' if zero_for_one else 'false'},{amount_in},{min_out},0x)"])
    p1 = ar.sh(["cast", "abi-encode", "f(address,uint256)", tin, str(amount_in)])
    p2 = ar.sh(["cast", "abi-encode", "f(address,uint256)", tout, str(min_out)])
    inp = ar.sh(["cast", "abi-encode", "f(bytes,bytes[])", "0x060c0f", f"[{p0},{p1},{p2}]"])
    return "0x10", f"[{inp}]"


def min_out_for(zero_for_one, amount_in, tol_bps):
    price = ar.usdc_per_weth(ar.v3_sqrt())
    if zero_for_one:  # USDC in, WETH out
        fair = amount_in / 1e6 / price * 1e18
    else:
        fair = amount_in / 1e18 * price * 1e6
    return int(fair * (1 - tol_bps / 1e4)), price


def permit_ready(token, amount):
    if ar.num(ar.cast_call(token, "allowance(address,address)(uint256)", ar.WALLET, ar.PERMIT2)) < 2**200:
        return False
    have, expiry, _ = (ar.num(x) for x in ar.cast_call(
        ar.PERMIT2, "allowance(address,address,address)(uint160,uint48,uint48)", ar.WALLET, token, ar.UNIVERSAL_ROUTER))
    return have >= amount and expiry > time.time() + 3600


def ensure_permits(args):
    pub = argparse.Namespace(tip="0.05gwei", max_fee=args.max_fee, dry_run=args.dry_run)
    for token in (ar.USDC, ar.WETH):
        if permit_ready(token, 10**18):
            continue
        name = "USDC" if token == ar.USDC else "WETH"
        print(f"approvals for {name}: token -> Permit2, Permit2 -> Universal Router (7 days)")
        if args.dry_run:
            continue
        if ar.num(ar.cast_call(token, "allowance(address,address)(uint256)", ar.WALLET, ar.PERMIT2)) < 2**200:
            ar.send_tx(token, "approve(address,uint256)", ar.PERMIT2, ar.MAX, args=pub)
        ar.send_tx(ar.PERMIT2, "approve(address,address,uint160,uint48)", token, ar.UNIVERSAL_ROUTER, ar.MAX160,
                   int(time.time()) + 7 * 86400, args=pub)


def maker_updates(block, index, names, venues):
    """Registry updates in the block: (position, maker name), and the reference's makers among those
    placed before our transaction."""
    out = []
    for t in block["transactions"]:
        to = (t.get("to") or "").lower()
        if to != ar.REGISTRY:
            continue
        for tg in ar.registry_targets(t["input"]):
            out.append((int(t["transactionIndex"], 16), names.get(tg.lower(), tg.lower())))
    ref = {names.get(v, v) for v in venues}
    before = sorted({n for i, n in out if i < index and n in ref})
    nearest = max([i for i, n in out if i < index], default=None)
    return out, before, nearest


def send_one(d, args, zero_for_one, amount_in, names, venues):
    min_out, price = min_out_for(zero_for_one, amount_in, args.tol_bps)
    cmds, inputs = encode(d, zero_for_one, amount_in, min_out)
    nonce = max(ar.nonce_of("latest"), ar.nonce_of("pending"))
    fee_args = argparse.Namespace(tip=args.tip, max_fee=args.max_fee)
    params = [cmds, inputs, int(time.time()) + 1800]
    gas_limit, estimate = args.gas, None
    if args.gas == "estimate":
        # What a wallet does: the public node's own estimate of the call, no limit chosen by hand.
        data = ar.sh(["cast", "calldata", "execute(bytes,bytes[],uint256)", *map(str, params)])
        estimate = int(ar.rpc("eth_estimateGas", [{"from": ar.WALLET, "to": ar.UNIVERSAL_ROUTER, "data": data}]), 16)
        gas_limit = int(estimate * args.estimate_buffer)
    else:
        gas_limit = int(gas_limit)
    raw = ar.mktx(ar.UNIVERSAL_ROUTER, "execute(bytes,bytes[],uint256)", params, nonce, gas_limit, fee_args)
    tx = ar.keccak(raw)
    direction = "USDC->WETH" if zero_for_one else "WETH->USDC"
    rec = {"tx": tx, "nonce": nonce, "direction": direction, "amount_in": amount_in, "min_out": min_out,
           "v3_price": round(price, 4), "gas_limit": gas_limit}
    if estimate is not None:
        rec["gas_estimate"] = estimate
    if args.dry_run:
        print(json.dumps(rec))
        return rec
    need = gas_limit * ar.to_wei(args.max_fee)
    have = int(ar.rpc("eth_getBalance", [ar.WALLET, "latest"]), 16)
    if have < need:  # a node refuses the transaction outright: gas limit times max fee must be covered
        raise ar.Fail(f"the wallet holds {have / 1e18:.6f} ETH, gas limit x max fee needs {need / 1e18:.6f}: "
                      f"lower --max-fee" + ("" if estimate is not None else " or --gas"))
    sent_head = ar.head()
    accepted = False
    for url in BROADCAST:
        try:
            ar.rpc("eth_sendRawTransaction", [raw], url=url)
            accepted = True
        except ar.Fail as e:
            if "already known" in str(e).lower():
                accepted = True
            else:
                print(f"  {url}: {e}", file=sys.stderr)
    if not accepted:
        raise ar.Fail(f"no node accepted {tx}")
    rec["sent_after_block"] = sent_head
    rec["sent_at"] = int(time.time())
    print(f"sent {direction} {tx} nonce {nonce} after block {sent_head}", flush=True)

    waited = []
    seen = sent_head
    while True:
        h = ar.head()
        receipt = ar.rpc("eth_getTransactionReceipt", [tx])
        # The blocks that passed while the swap waited, and who built them.
        upto = int(receipt["blockNumber"], 16) - 1 if receipt else h
        for b in range(seen + 1, upto + 1):
            blk = ar.rpc("eth_getBlockByNumber", [hex(b), False])
            waited.append([b, short(builder_of(blk))])
        seen = max(seen, upto)
        if receipt:
            break
        if ar.nonce_of("latest") > nonce:
            # The nonce moved: ours, or the keeper's. Two nodes may disagree for a moment, so look for the
            # receipt again before calling it replaced.
            for _ in range(6):
                time.sleep(3)
                if ar.rpc("eth_getTransactionReceipt", [tx]):
                    break
            else:
                rec["outcome"] = "replaced"  # the keeper's bundle took this nonce
                rec["waited"] = waited
                return rec
            continue
        if h - sent_head > args.max_wait:
            rec["outcome"] = "not included"
            rec["waited"] = waited
            cancel(nonce, args)
            return rec
        time.sleep(4)

    rec["blocks_waited"] = len(waited)
    rec["waited"] = waited
    return analyze(rec, receipt, zero_for_one, amount_in, price, names, venues)


_PATH = {}


def path_topics():
    """topic hash -> layout, for the current PathFilled and the one the first vault 2.1 emitted (a bool, then the v3 quote)."""
    if not _PATH:
        _PATH[ar.sh(["cast", "keccak", "PathFilled(bytes32,address,uint8,uint256,uint256)"])] = "new"
        _PATH[ar.sh(["cast", "keccak", "PathFilled(bytes32,address,bool,uint256)"])] = "old"
    return _PATH


def analyze(rec, receipt, zero_for_one, amount_in, price, names, venues):
    """The block that took the swap: builder, our index, status, gas, the makers' updates around it."""
    number = int(receipt["blockNumber"], 16)
    index = int(receipt["transactionIndex"], 16)
    block = ar.rpc("eth_getBlockByNumber", [receipt["blockNumber"], True])
    updates, before, nearest = maker_updates(block, index, names, venues)
    status = int(receipt["status"], 16)
    gas = int(receipt["gasUsed"], 16)
    price_paid = int(receipt["effectiveGasPrice"], 16)
    got = 0
    for lg in receipt["logs"]:
        if lg["topics"][0] == ar.T_TRANSFER and len(lg["topics"]) == 3 and \
                ar.addr(lg["topics"][2][2:]).lower() == ar.WALLET.lower() and \
                lg["address"].lower() == (ar.WETH if zero_for_one else ar.USDC).lower():
            got += int(lg["data"], 16)
    if got:
        fair = amount_in / 1e6 / price * 1e18 if zero_for_one else amount_in / 1e18 * price * 1e6
        rec["out"] = got
        rec["vs_v3_bps"] = round((got - fair) / fair * 1e4, 1)
    hook = ar.load()["AggregatorVaultHook"].lower()
    for lg in receipt["logs"]:  # vault 2.1: which path filled, and the v3 quote it was held to
        if lg["address"].lower() == hook and lg["topics"][0] in path_topics():
            first = int(lg["data"][2:66], 16)
            rec["path"] = ["makers", "v3", "v4"][first] if path_topics()[lg["topics"][0]] == "new" else ("makers" if first else "v3")
            rec["v3_quote"] = int(lg["data"][66:130], 16)
            if rec["v3_quote"] and got:
                rec["vs_v3_quote_bps"] = round((got - rec["v3_quote"]) / rec["v3_quote"] * 1e4, 2)
    rec.update({
        "outcome": "filled" if status == 1 else "reverted",
        "block": number, "builder": short(builder_of(block)), "fee_recipient": block["miner"].lower(),
        "index": index, "block_txs": len(block["transactions"]), "gas": gas,
        "cost_eth": gas * price_paid / 1e18,
        "makers_before": before, "nearest_update_index": nearest,
        "updates_in_block": len(updates), "updates_after": sum(1 for i, _ in updates if i > index),
    })
    return rec


def cancel(nonce, args):
    """A zero-value self-transfer at the stuck nonce, with a higher tip, to free the wallet."""
    fee_args = argparse.Namespace(tip="0.5gwei", max_fee="2gwei")
    raw = ar.sh(["cast", "mktx", ar.WALLET, "--value", "0", "--rpc-url", ar.RPC, *ar.SIGN, "--gas-limit", "21000",
                 "--nonce", str(nonce), *ar.fees(fee_args)])
    for url in BROADCAST:
        try:
            ar.rpc("eth_sendRawTransaction", [raw], url=url)
        except ar.Fail as e:
            print(f"  cancel via {url}: {e}", file=sys.stderr)
    print(f"cancel sent for nonce {nonce}", flush=True)
    while ar.nonce_of("latest") <= nonce:
        time.sleep(3)


def run(args):
    d = ar.load()
    venues = [v.lower() for v in d["venues"]]
    names = dict(ar.VENUE_NAMES)
    names.update({a: n for a, n in ar.titan_names().items() if a not in names})
    ensure_permits(args)
    usdc_in, weth_in = ar.to_raw(args.usdc_in, 6), ar.to_raw(args.weth_in, 18)
    zero_for_one = args.start == "usdc"
    done = len(LOG.read_text().splitlines()) if LOG.exists() else 0
    spent = 0.0
    for i in range(args.n):
        if args.max_spend and spent >= args.max_spend:
            print(f"stopping: this run spent {spent:.6f} ETH, the cap is {args.max_spend}")
            break
        eth = int(ar.rpc("eth_getBalance", [ar.WALLET, "latest"]), 16)
        if eth < ar.to_raw(args.keep_eth, 18):
            print(f"stopping: the wallet holds {eth / 1e18:.5f} ETH, the keeper keeps {args.keep_eth}")
            break
        want = usdc_in if zero_for_one else weth_in
        have = ar.balance_of(ar.USDC if zero_for_one else ar.WETH)
        if have < want:
            zero_for_one = not zero_for_one
            want = usdc_in if zero_for_one else weth_in
            if ar.balance_of(ar.USDC if zero_for_one else ar.WETH) < want:
                print("stopping: not enough of either token")
                break
        rec = send_one(d, args, zero_for_one, want, names, venues)
        rec["i"] = i + done
        if args.dry_run:
            return
        spent += rec.get("cost_eth", 0)
        with LOG.open("a") as fh:
            fh.write(json.dumps(rec) + "\n")
        print(f"  #{i} {rec['outcome']:9s} {rec.get('builder', '-'):10s} block {rec.get('block', '-')} "
              f"idx {rec.get('index', '-')} waited {rec.get('blocks_waited', len(rec.get('waited', [])))} "
              f"gas {rec.get('gas', '-')} (estimate {rec.get('gas_estimate', '-')}) path {rec.get('path', '-')} makers before {rec.get('makers_before', '-')} "
              f"nearest update {rec.get('nearest_update_index', '-')} vs v3 {rec.get('vs_v3_bps', '-')} bps",
              flush=True)
        if rec["outcome"] == "filled" and not args.fixed:
            zero_for_one = not zero_for_one
    report(args)


def report(_args):
    rows = [json.loads(x) for x in LOG.read_text().splitlines() if x.strip()] if LOG.exists() else []
    if not rows:
        print("no swaps logged")
        return
    by = defaultdict(list)
    for r in rows:
        by[r.get("builder", r["outcome"])].append(r)
    print(f"\n{len(rows)} swaps")
    print(f"{'builder':12s} {'n':>3s} {'filled':>6s} {'reverted':>8s} {'gas filled':>10s} {'gas reverted':>12s} "
          f"{'makers before (median)':>22s}")
    for b, rs in sorted(by.items(), key=lambda kv: -len(kv[1])):
        f = [r for r in rs if r["outcome"] == "filled"]
        v = [r for r in rs if r["outcome"] == "reverted"]
        med = lambda xs: int(statistics.median(xs)) if xs else "-"
        print(f"{b:12s} {len(rs):3d} {len(f):6d} {len(v):8d} {med([r['gas'] for r in f])!s:>10s} "
              f"{med([r['gas'] for r in v])!s:>12s} {med([len(r.get('makers_before', [])) for r in rs])!s:>22s}")
    waited = defaultdict(int)
    for r in rows:
        for _, b in r.get("waited", []):
            waited[b] += 1
    print("blocks passed while a swap waited, by builder:", dict(waited))
    print(f"spent {sum(r.get('cost_eth', 0) for r in rows):.6f} ETH")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("run")
    p.add_argument("--n", type=int, default=20)
    p.add_argument("--usdc-in", default="1.2")
    p.add_argument("--weth-in", default="0.0006")
    p.add_argument("--start", choices=["usdc", "weth"], default="usdc")
    p.add_argument("--fixed", action="store_true", help="keep the starting direction, do not alternate")
    p.add_argument("--tol-bps", type=int, default=100, help="slack under Uniswap v3's price")
    p.add_argument("--tip", default="0.1gwei")
    p.add_argument("--max-fee", default="0.5gwei")
    p.add_argument("--gas", default="estimate" if ar.TAG else "6000000",
                   help="gas limit, or `estimate` for the public node's eth_estimateGas (default with LIVE_TAG); "
                        "vault 2's block reference reverts a read with less than minReadGas (3.76M) left")
    p.add_argument("--estimate-buffer", type=float, default=1.0, help="multiplier on the estimate, 1.0 as sent by a wallet")
    p.add_argument("--max-wait", type=int, default=40, help="blocks before the swap is cancelled")
    p.add_argument("--keep-eth", default="0.004", help="stop below this much ETH, for the keeper")
    p.add_argument("--max-spend", type=float, default=0, help="ETH: stop after the swap that takes this run past it")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(f=run)
    p = sub.add_parser("report")
    p.set_defaults(f=report)
    args = ap.parse_args()
    try:
        args.f(args)
    except ar.Fail as e:
        sys.exit(str(e))


if __name__ == "__main__":
    main()

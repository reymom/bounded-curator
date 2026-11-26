#!/usr/bin/env python3
"""Turn the scorecard's rows into the markdown report.

    python3 script/scorecard_report.py                       # prints the report
    python3 script/scorecard_report.py --out scorecard.md

Input: test/fixtures/scorecard/rows.jsonl (script/scorecard_run.py) and index.json (capture times).
For each fixture, direction and size the rows hold the output and gas of the live vault 2.1 hook and of
Uniswap v3 0.05%, v3 0.01% and v4's hookless native ETH/USDC pool, each through the Universal Router,
on the same state.

Definitions
  best Uniswap alternative, before gas: the largest output of the alternatives that executed.
  after gas: output valued in USD at the state's v3 price, less gas used x gas price x ETH price; the best
    alternative is chosen after gas, for each gas price.
  difference in bps: (hook - best alternative) over the best alternative's gross output value.
  gas price scenarios: the fork block's base fee, 1 gwei, 5 gwei.
  gate: the production gate (EDGE_BPS 4, PREMIUM_GAS 1.3M, size floor 1 ETH): the hook is used when
    notional_wei >= 1e18 and notional_wei x 4 / 10,000 >= 1,300,000 x gas price, with notional the input in wei for WETH in and
    the v3 quote in wei for USDC in (AggregatorLib._worthTrying), from information before the block.
    When the gate says no the router takes the best Uniswap alternative.
"""

import argparse
import json
import os
import statistics
import time

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
DIR = os.path.join(ROOT, "test", "fixtures", "scorecard")
ALTS = ["v3_500", "v3_100", "v4_native"]
EDGE_BPS, PREMIUM_GAS = 4, 1_300_000
MIN_NOTIONAL = 10**18  # the size floor, MIN_NOTIONAL_FINNEY 1000 (1e15 wei each)
GWEI = 10**9
SCEN = [("base fee", None), ("1 gwei", GWEI), ("5 gwei", 5 * GWEI)]
TAG = "[M-fork]"


def pct(xs, q):
    xs = sorted(xs)
    if len(xs) == 1:
        return xs[0]
    k = (len(xs) - 1) * q
    lo = int(k)
    hi = min(lo + 1, len(xs) - 1)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def value_usd(row, out):
    """Output in USD at the state's v3 price."""
    eth = row["ethUsdE6"] / 1e6
    return out / 1e18 * eth if row["dir"] == "usdc_in" else out / 1e6


def gas_usd(row, gas, gp):
    return gas * gp / 1e18 * row["ethUsdE6"] / 1e6


def evaluate(row, gp_wei):
    """Return (before_bps, after_bps, best_alt_name_after, gate, hook_net, alt_net) for a gas price (None: base fee)."""
    gp = row["baseFee"] if gp_wei is None else gp_wei
    alts = [(n, row[n]) for n in ALTS if row[n]["ok"]]
    best_before = max(value_usd(row, a["out"]) for _, a in alts)
    hook = row["hook"]
    hook_gross = value_usd(row, hook["out"]) if hook["ok"] else 0.0
    before = (hook_gross - best_before) / best_before * 1e4
    alt_net = {n: value_usd(row, a["out"]) - gas_usd(row, a["gas"], gp) for n, a in alts}
    best_name = max(alt_net, key=alt_net.get)
    hook_net = hook_gross - gas_usd(row, hook["gas"], gp) if hook["ok"] else -gas_usd(row, hook["gas"], gp)
    after = (hook_net - alt_net[best_name]) / best_before * 1e4
    notional = row["amountIn"] if row["dir"] == "weth_in" else row["v3Quote"]
    gate = notional >= MIN_NOTIONAL and notional * EDGE_BPS // 10_000 >= PREMIUM_GAS * gp
    return before, after, best_name, gate, hook_net, alt_net[best_name], best_before


def stats(xs):
    return f"{pct(xs, .5):+.2f} | {pct(xs, .1):+.2f} | {pct(xs, .9):+.2f} | {100 * sum(1 for x in xs if x > 0) / len(xs):.0f}% | {min(xs):+.2f}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rows", default=os.path.join(DIR, "rows.jsonl"))
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    rows = [json.loads(l) for l in open(args.rows) if l.strip()]
    index = {e["targetBlock"]: e for e in json.load(open(os.path.join(DIR, "index.json")))} if os.path.exists(os.path.join(DIR, "index.json")) else {}
    blocks = sorted({r["targetBlock"] for r in rows})
    times = [index[b]["targetTime"] for b in blocks if b in index]
    prices = [r["ethUsdE6"] / 1e6 for r in rows]
    fees = [r["baseFee"] / GWEI for r in rows]
    out = []
    w = out.append

    w("# Vault 2.1 scorecard: executions of the deployed hook against the best Uniswap route\n")
    w(f"Every number in this file is {TAG}: an execution of the deployed bytecode on a fork, not an on-chain receipt.\n")
    w("## Method\n")
    w(
        "For each state, a fixture was captured from Titan's public `titan_getPammVenues`: the state overrides of the makers "
        "that Titan expected for the block it was building. A Foundry fork is made at the parent block, the overrides are "
        "applied, the block number and time are set to the target block's, and the live vault 2.1 hook "
        "(`0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888`, the bytecode on mainnet, its pool and the vault's own balances as they "
        "stood) is swapped through the Universal Router by an ordinary account. From the same snapshot, "
        "the same swap runs through Uniswap v3 USDC/WETH 0.05%, v3 0.01% and v4's hookless native ETH/USDC pool "
        "(fee 500, spacing 10; WETH is unwrapped before and wrapped after so that it delivers WETH like the others), "
        "each through the Universal Router. Sizes are $1k, $10k and $50k in the input token at that state's v3 price, "
        "in both directions. The hook runs with the demo gate it was deployed with (EDGE_BPS 10000: any size tries the makers); "
        "the production gate is applied afterwards, in this report, from the rule in `AggregatorLib._worthTrying`.\n"
    )
    w(
        "Gas is that of the call, with each route's touched accounts and storage marked cold (a first pass under state-diff "
        "recording finds them) so that routes do not warm each other, plus 21,000 and the calldata. "
        "Gas price scenarios: the fork block's base fee, 1 gwei, 5 gwei; ETH is priced at the state's v3 price. "
        "The difference is in basis points of the best alternative's gross output; after gas, the best alternative is chosen "
        "after gas for each gas price.\n"
    )
    w(
        "What this does not test: whether a given builder would place the makers' updates in front of our swap (P17/P18 measure "
        "that), the makers' behavior on states other than the one Titan expected, and the block's other transactions. "
        "A fixture is the state a real builder expected for that block; in the real block the swap may land with other "
        "transactions around it, or without the makers' updates, in which case the hook pays what Uniswap v3 pays "
        "plus its own overhead.\n"
    )
    span = ""
    if times:
        span = f", {time.strftime('%Y-%m-%d %H:%M', time.gmtime(min(times)))} to {time.strftime('%H:%M', time.gmtime(max(times)))} UTC"
    w(
        f"Sample: {len(blocks)} states (blocks {blocks[0]} to {blocks[-1]}{span}); ETH {min(prices):.0f} to {max(prices):.0f} USD, "
        f"base fee {min(fees):.2f} to {max(fees):.2f} gwei {TAG}. States are not independent draws of a market: "
        "they are taken every few minutes over a short window, so the share and the percentiles carry that window's conditions.\n"
    )
    if len(blocks) < 30:
        w(f"Only {len(blocks)} states: this is a proof of the pipeline, and its percentiles are not an estimate of a distribution.\n")
    reverts = sum(1 for r in rows if not r["hook"]["ok"])
    w(f"Hook swaps that reverted: {reverts} of {len(rows)} {TAG} (counted as the whole input lost, gas paid).\n")

    sizes = sorted({r["usd"] for r in rows})
    dirs = [("usdc_in", "USDC in, WETH out"), ("weth_in", "WETH in, USDC out")]
    w("## Maker path\n")
    w(f"| direction | size | states | maker path filled {TAG} | hook gas median {TAG} | best alternative gas median {TAG} |")
    w("|---|---|---|---|---|---|")
    for d, label in dirs:
        for s in sizes:
            sel = [r for r in rows if r["dir"] == d and r["usd"] == s]
            if not sel:
                continue
            fresh = sum(1 for r in sel if r["fresh"])
            hg = statistics.median(r["hook"]["gas"] for r in sel)
            ag = statistics.median(min(r[n]["gas"] for n in ALTS if r[n]["ok"]) for r in sel)
            w(f"| {label} | ${s:,} | {len(sel)} | {fresh}/{len(sel)} ({100 * fresh / len(sel):.0f}%) | {hg:,.0f} | {ag:,.0f} |")
    w("")

    w("## Hook against the best Uniswap alternative\n")
    w(f"Difference in bps {TAG}; positive means the hook pays more. Columns: median, p10, p90, share of states where the hook wins, worst.\n")
    for name, gp in [("before gas", "before")] + [(f"after gas at {n}", g) for n, g in SCEN]:
        w(f"### {name}\n")
        w(f"| direction | size | median {TAG} | p10 {TAG} | p90 {TAG} | hook wins {TAG} | worst {TAG} |")
        w("|---|---|---|---|---|---|---|")
        for d, label in dirs:
            for s in sizes:
                sel = [r for r in rows if r["dir"] == d and r["usd"] == s]
                if not sel:
                    continue
                if gp == "before":
                    xs = [evaluate(r, None)[0] for r in sel]
                else:
                    xs = [evaluate(r, gp)[1] for r in sel]
                w(f"| {label} | ${s:,} | {stats(xs)} |")
        w("")

    w("## Routing through the hook only when the production gate says so\n")
    w(
        f"Gate: notional (wei) >= {MIN_NOTIONAL:,} and notional (wei) x {EDGE_BPS} / 10,000 >= {PREMIUM_GAS:,} x gas price {TAG}. The router decides from the swap and the gas price, "
        "before the block; when the gate says yes the result is the hook's (maker path or its Uniswap v3 fallback, as executed), "
        "when it says no the router takes the best Uniswap alternative after gas. Net gain is against always taking the best Uniswap "
        "alternative, after gas, in bps of the trade and in USD per trade, averaged over all states of that size and direction.\n"
    )
    for n, g in SCEN:
        w(f"### Gas price: {n}\n")
        w(
            f"| direction | size | gate says yes {TAG} | mean net bps {TAG} | median net bps {TAG} | worst net bps {TAG} "
            f"| mean net USD per trade {TAG} | always-hook mean bps {TAG} |"
        )
        w("|---|---|---|---|---|---|---|---|")
        for d, label in dirs:
            for s in sizes:
                sel = [r for r in rows if r["dir"] == d and r["usd"] == s]
                if not sel:
                    continue
                gated, usd_gain, always = [], [], []
                yes = 0
                for r in sel:
                    _, after, _, gate, hn, an, base = evaluate(r, g)
                    always.append(after)
                    if gate:
                        yes += 1
                        gated.append(after)
                        usd_gain.append(hn - an)
                    else:
                        gated.append(0.0)
                        usd_gain.append(0.0)
                w(
                    f"| {label} | ${s:,} | {yes}/{len(sel)} | {statistics.mean(gated):+.2f} | {pct(gated, .5):+.2f} | {min(gated):+.2f} "
                    f"| {statistics.mean(usd_gain):+.2f} | {statistics.mean(always):+.2f} |"
                )
        w("")

    w("## Which alternative was best\n")
    w(f"Share of states (all sizes and directions) in which each alternative was best after gas at the base fee {TAG}.\n")
    counts = {}
    for r in rows:
        counts[evaluate(r, None)[2]] = counts.get(evaluate(r, None)[2], 0) + 1
    names = {"v3_500": "Uniswap v3 0.05%", "v3_100": "Uniswap v3 0.01%", "v4_native": "v4 native ETH/USDC"}
    w("| alternative | share |")
    w("|---|---|")
    for n in ALTS:
        w(f"| {names[n]} | {100 * counts.get(n, 0) / len(rows):.0f}% {TAG} |")
    w("")

    text = "\n".join(out) + "\n"
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
        print(f"wrote {args.out}")
    else:
        print(text)


if __name__ == "__main__":
    main()

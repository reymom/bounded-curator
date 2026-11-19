#!/usr/bin/env python3
"""A reference curator for one CuratedVaultHook: it decides when to move the range, signs the
intent (EIP-712) and hands it to a keeper.

The policy keeps the position centred on the market. Off-chain, the market is Binance's mid for the
pair (the makers quote within about a basis point of it in the median block). On-chain the vault
holds every range to the makers' reference, so an intent built on a wrong price is refused, never
executed: the curator chooses, the makers bound.

A rebalance is signed when the pool's tick leaves the middle `--band` of the current range, or when
the range's centre is more than `--drift-bps` from the market. The new range is `--half-width` ticks
either side of the market, and the intent carries the inventory swap that brings the vault's
holdings to that range's ratio at the market price.

  python3 script/curator.py --vault 0x… --rpc-url … --once --dry-run
  python3 script/curator.py --vault 0x… --rpc-url … --keeper http://127.0.0.1:8787 --via wake

Signing uses a Foundry keystore (`--account`, `--password-file`); the key never leaves cast. Each
decision is appended to `--log` (JSON lines), with the numbers it was taken on.
"""
import argparse
import json
import math
import os
import pathlib
import subprocess
import sys
import tempfile
import time

import shlex

import requests

POOL_MANAGER = "0x000000000004444c5dc75cB358380D2e3dE08A90"
POOLS_SLOT = 6
BINANCE = "https://api.binance.com/api/v3/ticker/bookTicker"


def sh(args):
    r = subprocess.run(args, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"{args[0]} {args[1]}: {r.stderr.strip()}")
    return r.stdout.strip()


def call(rpc, to, sig, *args):
    return sh(["cast", "call", to, sig, *map(str, args), "--rpc-url", rpc])


def first(s):
    """cast prints `123 [1.23e2]` for big numbers; keep the number."""
    return s.split()[0]


# ---------------------------------------------------------------- pure policy, tested in test_curator.py


def tick_of(price):
    """The Uniswap tick of a raw price (token1 raw units per token0 raw unit), rounded down."""
    return math.floor(math.log(price) / math.log(1.0001))


def snap(tick, spacing):
    return tick // spacing * spacing


def should_move(pool_tick, tick_lower, tick_upper, market_tick, band, drift_ticks):
    """Why the range has to move, or None. One tick is about one basis point."""
    centre = (tick_lower + tick_upper) / 2
    half = (tick_upper - tick_lower) / 2
    if not tick_lower <= pool_tick < tick_upper:
        return "pool out of range"
    if abs(pool_tick - centre) > band * half:
        return f"pool tick {pool_tick} outside the middle {band:.0%} of [{tick_lower}, {tick_upper}]"
    if abs(market_tick - centre) > drift_ticks:
        return f"range centre {centre:.0f} is {abs(market_tick - centre):.0f} ticks from the market"
    return None


def new_range(market_tick, half_width, spacing):
    centre = snap(market_tick + spacing // 2, spacing)
    return centre - half_width, centre + half_width


def inventory_swap(h0, h1, price, tick_lower, tick_upper, margin=0.02):
    """The swap that brings holdings (h0, h1) to the ratio a range wants at `price`.

    Returns (zero_for_one, amount_in). Liquidity per unit in a range [a, b] at sqrt price s needs
    token0 (1/s - 1/b) and token1 (s - a). The swap is taken `margin` short of the exact amount, so
    the vault never signs for more inventory than it ends up holding; the rest stays idle.
    """
    s = math.sqrt(price)
    a, b = 1.0001 ** (tick_lower / 2), 1.0001 ** (tick_upper / 2)
    s = min(max(s, a), b)
    need0, need1 = 1 / s - 1 / b, s - a
    value0 = h0 + h1 / price  # everything, in token0
    want0 = value0 * need0 / (need0 + need1 / price)
    if h0 > want0:
        return True, int((h0 - want0) * (1 - margin))
    want1 = (value0 - want0) * price
    return False, int(max(h1 - want1, 0) * (1 - margin))


# ---------------------------------------------------------------- chain and market


class Vault:
    def __init__(self, rpc, address):
        self.rpc, self.address = rpc, address
        self.currency0 = call(rpc, address, "currency0()(address)")
        self.currency1 = call(rpc, address, "currency1()(address)")
        self.spacing = int(first(call(rpc, address, "tickSpacing()(int24)")))
        self.ceiling = int(first(call(rpc, address, "deviationCeilingBps()(uint16)")))
        self.shortfall_ceiling = int(first(call(rpc, address, "shortfallCeilingBps()(uint16)")))
        self.pool_id = call(rpc, address, "poolId()(bytes32)")
        self.dec0 = int(first(call(rpc, self.currency0, "decimals()(uint8)")))
        self.dec1 = int(first(call(rpc, self.currency1, "decimals()(uint8)")))
        self.chain_id = int(sh(["cast", "chain-id", "--rpc-url", rpc]))
        self.base_is_currency0 = call(rpc, address, "baseIsCurrency0()(bool)") == "true"
        slot = sh(["cast", "keccak", sh(["cast", "abi-encode", "f(bytes32,uint256)", self.pool_id, str(POOLS_SLOT)])])
        self.slot0_slot = slot

    def state(self):
        word = int(first(call(self.rpc, POOL_MANAGER, "extsload(bytes32)(bytes32)", self.slot0_slot)), 16)
        tick = (word >> 160) & 0xFFFFFF
        tick = tick - (1 << 24) if tick >= 1 << 23 else tick
        amounts = call(self.rpc, self.address, "totalAssets()(uint256,uint256)").splitlines()
        return {
            "pool_tick": tick,
            "tick_lower": int(first(call(self.rpc, self.address, "tickLower()(int24)"))),
            "tick_upper": int(first(call(self.rpc, self.address, "tickUpper()(int24)"))),
            "amount0": int(first(amounts[0])),
            "amount1": int(first(amounts[1])),
            "nonce": int(first(call(self.rpc, self.address, "nonce()(uint256)"))),
        }

    def value_in_quote(self, sells_currency0, amount, base_in_quote):
        """What `amount` of the currency sold is worth in quote-token units (USDC: dollars)."""
        sold_is_base = sells_currency0 == self.base_is_currency0
        decimals = self.dec0 if sells_currency0 else self.dec1
        return amount / 10 ** decimals * (base_in_quote if sold_is_base else 1)

    def raw_price(self, base_in_quote):
        """Binance's base-in-quote price as the pool's raw price, token1 units per token0 unit."""
        human = base_in_quote if self.base_is_currency0 else 1 / base_in_quote
        return human * 10 ** (self.dec1 - self.dec0)


def market_mid(symbol):
    t = requests.get(BINANCE, params={"symbol": symbol}, timeout=10).json()
    return (float(t["bidPrice"]) + float(t["askPrice"])) / 2


def typed_data(vault, intent):
    return {
        "types": {
            "EIP712Domain": [
                {"name": "name", "type": "string"},
                {"name": "version", "type": "string"},
                {"name": "chainId", "type": "uint256"},
                {"name": "verifyingContract", "type": "address"},
            ],
            "RebalanceIntent": [
                {"name": "tickLower", "type": "int24"},
                {"name": "tickUpper", "type": "int24"},
                {"name": "boundMode", "type": "uint8"},
                {"name": "maxDeviationBps", "type": "uint16"},
                {"name": "swapZeroForOne", "type": "bool"},
                {"name": "swapAmountIn", "type": "uint256"},
                {"name": "maxShortfallBps", "type": "uint16"},
                {"name": "deadline", "type": "uint48"},
                {"name": "nonce", "type": "uint256"},
            ],
        },
        "primaryType": "RebalanceIntent",
        "domain": {"name": "CuratedVaultHook", "version": "1", "chainId": vault.chain_id,
                   "verifyingContract": vault.address},
        "message": intent,
    }


def intent_tuple(i):
    return (f"({i['tickLower']},{i['tickUpper']},{i['boundMode']},{i['maxDeviationBps']},"
            f"{str(i['swapZeroForOne']).lower()},{i['swapAmountIn']},{i['maxShortfallBps']},{i['deadline']},{i['nonce']})")


def sign(vault, intent, signer):
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(typed_data(vault, intent), f)
        path = f.name
    try:
        signature = sh(["cast", "wallet", "sign", "--data", "--from-file", path, *signer])
    finally:
        os.unlink(path)
    # The vault's own digest of the same fields, against the one cast signed: they must agree.
    digest = call(vault.rpc, vault.address,
                  "hashIntent((int24,int24,uint8,uint16,bool,uint256,uint16,uint48,uint256))(bytes32)",
                  intent_tuple(intent))
    signer = sh(["cast", "wallet", "verify", "--address",
                 call(vault.rpc, vault.address, "curator()(address)"), "--no-hash", digest, signature])
    return signature, digest, signer


# ---------------------------------------------------------------- one decision


def decide(args, vault):
    st = vault.state()
    mid = market_mid(args.symbol)
    market_tick = tick_of(vault.raw_price(mid))
    reason = should_move(st["pool_tick"], st["tick_lower"], st["tick_upper"], market_tick, args.band,
                         args.drift_bps)
    row = {"time": int(time.time()), "mid": mid, "market_tick": market_tick, **st, "reason": reason}
    if reason is None:
        row["action"] = "hold"
        return row, None
    lower, upper = new_range(market_tick, args.half_width, vault.spacing)
    zero_for_one, amount_in = inventory_swap(st["amount0"], st["amount1"], vault.raw_price(mid), lower, upper)
    # Below this the swap is not worth its gas; the remainder stays idle.
    if vault.value_in_quote(zero_for_one, amount_in, mid) < args.min_swap_usd:
        amount_in = 0
    intent = {
        "tickLower": lower, "tickUpper": upper, "boundMode": 0,
        "maxDeviationBps": min(args.max_deviation_bps, vault.ceiling),
        "swapZeroForOne": zero_for_one, "swapAmountIn": str(amount_in),
        "maxShortfallBps": min(args.max_shortfall_bps, vault.shortfall_ceiling),
        "deadline": int(time.time()) + args.ttl, "nonce": str(st["nonce"]),
    }
    row.update(action="move", intent=intent)
    return row, intent


def submit(args, vault, intent, row):
    signer = shlex.split(args.signer) if args.signer else ["--account", args.account, "--password-file",
                                                          args.password_file]
    signature, digest, verified = sign(vault, intent, signer)
    row.update(hash=digest, signature=signature, signature_check=verified)
    if args.sign_only:
        return
    via = {"kind": args.via} if args.via != "rebalance" else None
    body = {"vault": vault.address, "intent": intent, "signature": signature}
    if via:
        body["via"] = via
    r = requests.post(f"{args.keeper}/intents", json=body, timeout=20)
    row["keeper"] = {"status": r.status_code, "body": r.json() if r.headers.get("content-type", "").startswith(
        "application/json") else r.text}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--vault", required=True)
    ap.add_argument("--rpc-url", default=os.environ.get("RPC_URL", "https://ethereum-rpc.publicnode.com"))
    ap.add_argument("--keeper", default="http://127.0.0.1:8787")
    ap.add_argument("--via", default="wake", choices=["rebalance", "tradeBack", "wake", "wakeTradeBack"])
    ap.add_argument("--symbol", default="ETHUSDC")
    ap.add_argument("--half-width", type=int, default=600, help="ticks either side of the market")
    ap.add_argument("--band", type=float, default=0.5, help="share of the half-width the pool may wander")
    ap.add_argument("--drift-bps", type=int, default=100, help="how far the centre may sit from the market")
    ap.add_argument("--max-deviation-bps", type=int, default=30)
    ap.add_argument("--max-shortfall-bps", type=int, default=10)
    ap.add_argument("--min-swap-usd", type=float, default=1.0)
    ap.add_argument("--ttl", type=int, default=3600, help="seconds an intent stays valid")
    ap.add_argument("--interval", type=int, default=300, help="seconds between decisions")
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--dry-run", action="store_true", help="decide and print, sign and send nothing")
    ap.add_argument("--sign-only", action="store_true", help="sign and check the signature, send nothing")
    ap.add_argument("--signer", help="cast signer arguments instead of --account/--password-file")
    ap.add_argument("--account", default="uhi11-hookathon")
    ap.add_argument("--password-file", default=str(pathlib.Path.home() / ".config/uhi11-hookathon/keystore.pass"))
    ap.add_argument("--log", default=str(pathlib.Path(__file__).resolve().parent / "live" / "curator.jsonl"))
    args = ap.parse_args()

    vault = Vault(args.rpc_url, args.vault)
    while True:
        try:
            row, intent = decide(args, vault)
            if intent and not args.dry_run:
                submit(args, vault, intent, row)
            row["dry_run"] = args.dry_run
            print(json.dumps(row), flush=True)
            with open(args.log, "a") as f:
                f.write(json.dumps(row) + "\n")
        except (RuntimeError, requests.RequestException, KeyError, ValueError) as e:
            print(f"decision failed: {e}", file=sys.stderr, flush=True)
        if args.once:
            break
        time.sleep(args.interval)


if __name__ == "__main__":
    main()

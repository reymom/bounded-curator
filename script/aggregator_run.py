#!/usr/bin/env python3
"""The first mainnet run of the aggregator vault: read the deployment, deposit, recentre on a woken
reading, swap through the Universal Router, and decode the swap.

  python3 script/aggregator_run.py deploy      [--broadcast]       # runAggregator(); simulates without the flag
  python3 script/aggregator_run.py deployment                      # addresses from the broadcast file
  python3 script/aggregator_run.py info                            # pool, vault, wallet, is a recentre due
  python3 script/aggregator_run.py deposit     --usdc 2.8 --weth 0.0045 [--dry-run]
  python3 script/aggregator_run.py recenter    [--wake wallet|swap] [--dry-run]   # Titan bundle, retried
  python3 script/aggregator_run.py swap        [--weth-in 0.001] [--dry-run]      # Titan bundle, retried
  python3 script/aggregator_run.py verify      <swap tx hash>

Every transaction is signed by the project keystore through Foundry (`--keystore`, `--password-file`);
the key and the password are never read here. `deploy`, `approve` and `deposit` are ordinary mainnet
transactions. `recenter` and `swap` offer signed transactions to Titan's builder as an `eth_sendBundle`
for the next block, block after block, until one is included: a bundle whose transaction reverts is not
included and costs nothing. The nonce is read again before every attempt, so it follows the live
keeper's transactions from the same wallet.

`LIVE_TAG=v21` targets vault 2.1: its records are script/live/aggregator_v21.json and
public_swaps_v21.jsonl, its forge broadcast goes to broadcast-v21/, and `deploy` reuses the live
PropAmmReference and BlockReference. Without the tag everything is vault 2's, as before.

`LIVE_RPC` points reads and public transactions at another node (an anvil fork, for a rehearsal), and
`--route local` hands the bundle's transactions to that node instead of Titan's builder.
"""
import argparse
import json
import math
import os
import pathlib
import subprocess
import sys
import time

import requests

HOME = pathlib.Path.home()
ROOT = pathlib.Path(__file__).resolve().parents[1]
KEYSTORE = str(HOME / ".foundry" / "keystores" / "uhi11-hookathon")
PASSWORD_FILE = str(HOME / ".config" / "uhi11-hookathon" / "keystore.pass")
SIGN = ["--keystore", KEYSTORE, "--password-file", PASSWORD_FILE]
WALLET = "0x8dB6f549d141271e8c328836863ED4f94C34Ce9F"
# A rehearsal on an anvil fork signs with an anvil account instead: LIVE_PRIVATE_KEY (a throwaway key
# from anvil's own list) replaces the keystore, and the wallet is the address of that key.
if os.environ.get("LIVE_PRIVATE_KEY"):
    SIGN = ["--private-key", os.environ["LIVE_PRIVATE_KEY"]]
    WALLET = subprocess.run(["cast", "wallet", "address", "--private-key", os.environ["LIVE_PRIVATE_KEY"]],
                            capture_output=True, text=True, check=True).stdout.strip()

TAG = os.environ.get("LIVE_TAG", "")  # "" is vault 2, "v21" is vault 2.1
SUFFIX = f"_{TAG}" if TAG else ""
LOCAL = "LIVE_RPC" in os.environ  # a rehearsal: no other node is read or written
RPC = os.environ.get("LIVE_RPC", "https://ethereum-rpc.publicnode.com")
ARCHIVE_RPC = os.environ.get("ARCHIVE_RPC", os.environ.get("MAINNET_RPC_URL", "https://eth.drpc.org"))
TITAN_RPC = "https://rpc.titanbuilder.xyz"
TITAN_DATA = "https://eu.data.titanbuilder.xyz/data"
CHAIN_ID = os.environ.get("LIVE_CHAIN_ID", "1")
LIVE_DIR = pathlib.Path(os.environ.get("LIVE_DIR", str(ROOT / "script" / "live")))
OUT_FILE = LIVE_DIR / f"aggregator{SUFFIX}.json"
# forge's broadcast records: vault 2's are in broadcast/, a tagged deployment's in broadcast-<tag>/.
BROADCAST_DIR = pathlib.Path(os.environ.get("LIVE_BROADCAST_DIR", str(ROOT / (f"broadcast-{TAG}" if TAG else "broadcast"))))
# What the deploy of vault 2.1 reuses: the live shared contracts.
TAG_DEPLOY_ENV = {"v21": {"REFERENCE": "0xF7372E7D53711f837579a5a917a7E7cB33bF3195",
                          "BLOCK_REFERENCE": "0x7F5fF16b91007E393aC4dF2d3fd747fF1a61f024"}}

WETH = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
USDC = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
POOL_MANAGER = "0x000000000004444c5dc75cB358380D2e3dE08A90"
UNIVERSAL_ROUTER = "0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af"
PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3"
V4_QUOTER = "0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203"
V3_USDC_WETH_005 = "0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640"
NATIVE = "0x0000000000000000000000000000000000000000"
ZERO = NATIVE
MAX = str(2**256 - 1)
MAX160 = str(2**160 - 1)

# keccak256 of the event signatures this script decodes.
T_TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
T_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"
T_DONATE = "0x29ef05caaff9404b7cb6d1c0e9bbae9eaa7ab2541feba1a9c4248594c08156cb"
T_READING = "0x2a5d68656c94060ee8d453b738f6c749ba34317698ab5225b68f5e13ecb15e7f"
T_HOOKSWAP = "0x6150bb53cd76c5702d6074239fc7b6c2a5495d339eb122fdc06252f3efdbbc1b"
T_PATHFILLED = None  # {topic: layout} for both PathFilled signatures (the current one and the first vault 2.1's), computed on first use
T_RECENTERED = None  # filled in by event_topic() on first use

REGISTRY = "0xda7afeed021eafc1c1af9c362de477dad0396b81"
SEL_UPDATE = "0xa9114b0f"  # updateState(address,uint256,uint32,uint256[])
SEL_BATCH = "0xe50de8ea"  # batchUpdateStateWithSignature((address,address,uint256,uint32,uint256[],bytes)[])
VENUE_NAMES = {
    "0x77047af6cd8f7f84d96a020a2833d24916b75fde": "Stelaxis",
    "0x4367985a63063fc970b009c6e599e9225181f551": "Goliath",
    "0xb09aaa8933626d7e4c48d65dad2d77021cfbca9a": "Bebop",
    "0x20861433d9119b866eeb398cb1ad46652a3cf953": "TaurusFi",
    "0xcf211b4dd0d2be5c173ea57bcf938fc61d1d3bd3": "ElZorro",
    "0x99ab7c1c5eab47801f7937075998527a550fba8a": "Metric",
    "0x71e790dd841c8a9061487cb3e78c288e75ce0b3d": "Kipseli",
    "0x5979458912f80b96d30d4220af8e2e4925a33320": "Fermi",
    "0x00000003f1ec2379e79f58e12ec6c4f51ee92149": "Tempest",
}


class Fail(Exception):
    pass


# ---------------------------------------------------------------- plumbing


def sh(args, env=None, check=True):
    # The command lines hold paths and public values only, never the key or the password.
    r = subprocess.run(args, capture_output=True, text=True, cwd=ROOT, env={**os.environ, **(env or {})})
    if check and r.returncode != 0:
        raise Fail(f"{' '.join(str(a) for a in args[:3])}: {(r.stderr or r.stdout).strip()[-1500:]}")
    return r.stdout.strip()


def rpc(method, params, url=None):
    r = requests.post(url or RPC, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=60)
    body = r.json()
    if "error" in body:
        raise Fail(f"{method}: {body['error']}")
    return body["result"]


def cast_call(to, sig, *args, block=None, url=None):
    cmd = ["cast", "call", to, sig, *map(str, args), "--rpc-url", url or RPC, "--json"]
    if block is not None:
        cmd += ["--block", str(block)]
    out = json.loads(sh(cmd))
    return out


def num(x):
    if isinstance(x, list):
        x = x[0]
    return int(str(x).split()[0], 0)


def head():
    return int(rpc("eth_blockNumber", []), 16)


def nonce_of(tag="latest"):
    return int(rpc("eth_getTransactionCount", [WALLET, tag]), 16)


def balance_of(token):
    return num(cast_call(token, "balanceOf(address)(uint256)", WALLET))


def to_raw(amount, decimals):
    """A decimal string as an integer amount, without going through floats."""
    whole, _, frac = str(amount).partition(".")
    return int(whole or "0") * 10**decimals + int((frac + "0" * decimals)[:decimals] or "0")


def to_wei(fee):
    fee = str(fee).strip().lower()
    return int(float(fee[:-4]) * 1e9) if fee.endswith("gwei") else int(fee)


def fees(args):
    return ["--priority-gas-price", args.tip, "--gas-price", args.max_fee]


def send_tx(to, sig, *params, args, value=None):
    """An ordinary public transaction, signed by the keystore."""
    cmd = ["cast", "send", to, sig, *map(str, params), "--rpc-url", RPC, *SIGN, *fees(args), "--json"]
    if value:
        cmd += ["--value", value]
    r = json.loads(sh(cmd))
    if r.get("status") not in ("0x1", 1, "1"):
        raise Fail(f"{sig} reverted: {r.get('transactionHash')}")
    gas = int(r["gasUsed"], 16)
    price = int(r["effectiveGasPrice"], 16)
    print(f"  {sig.split('(')[0]:12s} {r['transactionHash']}  gas {gas}  cost {gas * price / 1e18:.8f} ETH")
    return r


def load():
    if not OUT_FILE.exists():
        raise Fail(f"{OUT_FILE} is missing: run `deployment` after the deploy")
    return json.loads(OUT_FILE.read_text())


def pool_key(d):
    return f"({USDC},{WETH},{d['fee']},{d['tickSpacing']},{d['AggregatorVaultHook']})"


def pool_state(d):
    slot = sh(["cast", "keccak", sh(["cast", "abi-encode", "f(bytes32,uint256)", d["poolId"], "6"])])
    word = int(cast_call(POOL_MANAGER, "extsload(bytes32)(bytes32)", slot)[0], 16)
    tick = (word >> 160) & 0xFFFFFF
    return word & ((1 << 160) - 1), tick - (1 << 24) if tick >= 1 << 23 else tick


def v3_sqrt():
    return num(cast_call(V3_USDC_WETH_005, "slot0()(uint160,int24,uint16,uint16,uint16,uint8,bool)")[0])


def usdc_per_weth(sqrt_price_x96):
    """The pool's USDC per WETH, from its sqrt price (currency1 per currency0, raw units)."""
    return 1e12 / ((sqrt_price_x96 / 2**96) ** 2)


# ---------------------------------------------------------------- deployment


def deploy(args):
    """`runAggregator()` with the wallet as sender. Without --broadcast it only simulates."""
    env = {"DEPLOY_MAINNET": "true", "FOUNDRY_BROADCAST": str(BROADCAST_DIR), **TAG_DEPLOY_ENV.get(TAG, {})}
    for kv in args.env:
        k, _, v = kv.partition("=")
        env[k] = v
    cmd = ["forge", "script", "script/Deploy.s.sol", "--sig", "runAggregator()", "--rpc-url", RPC, *SIGN,
           "--sender", WALLET, "--priority-gas-price", args.tip, "--with-gas-price", args.max_fee]
    for lib in args.libraries:  # a library already on chain, `path:Name:address`: forge links it and does not deploy it
        cmd += ["--libraries", lib]
    if args.broadcast:
        wait_for_base_fee(args.max_base_fee)
        cmd.append("--broadcast")
    print("env:", {k: v for k, v in env.items()})
    print(sh(cmd, env=env))
    if args.broadcast:
        deployment(args)


def wait_for_base_fee(limit):
    """Block until the latest block's base fee is at most `limit`: the deploy is 13M gas, too much to send dear."""
    while True:
        base_fee = int(rpc("eth_getBlockByNumber", ["latest", False])["baseFeePerGas"], 16)
        if base_fee <= to_wei(limit):
            print(f"base fee {base_fee / 1e9:.3f} gwei, at most {limit}: deploying", flush=True)
            return
        print(f"base fee {base_fee / 1e9:.3f} gwei is above {limit}: waiting", flush=True)
        time.sleep(12)


def v3_config(hook):
    """The Uniswap v3 side the vault was deployed with, from `v3Config()`: pool, edgeBps, premiumGas,
    swapGasReserve. Vault 2 has none: an empty dict."""
    try:
        word = num(cast_call(hook, "v3Config()(uint256)"))
    except Fail:
        return {}
    return {"v3Pool": "0x" + format(word & (1 << 160) - 1, "040x"), "edgeBps": (word >> 160) & 0xFFFF,
            "premiumGas": (word >> 176) & 0xFFFFFF, "swapGasReserve": (word >> 200) & 0xFFFFFF}


def deployment(_):
    """The addresses and the pool key, from the runAggregator broadcast file."""
    path = BROADCAST_DIR / "Deploy.s.sol" / CHAIN_ID / "runAggregator-latest.json"
    b = json.loads(path.read_text())
    ret = b.get("returns", {})
    if not ret:
        raise Fail(f"no `returns` in {path}")
    value = lambda v: v["value"] if isinstance(v, dict) else v
    block_ref, hook = value(ret["blockReference"]), value(ret["hook"])
    d = {"BlockReference": block_ref, "AggregatorVaultHook": hook, "broadcastFile": str(path.relative_to(ROOT)) if path.is_relative_to(ROOT) else str(path),
         "transactions": [{"name": t.get("contractName"), "function": t.get("function"), "hash": t["hash"]}
                          for t in b["transactions"]]}
    # What the broadcast gives is the two addresses; the key's other fields are the script's, checked on chain.
    d["fee"], d["tickSpacing"] = 500, 10
    chain_key = cast_call(hook, "poolKey()((address,address,uint24,int24,address))")[0]
    chain_key = [x.strip() for x in str(chain_key).strip("()[]").replace("'", "").replace('"', "").split(",")]
    key = [x.split()[0].lower() for x in chain_key]
    # Every pair the script presets has USDC as one of its two currencies; the other fields are the script's defaults.
    if key[2:] != ["500", "10", hook.lower()] or USDC.lower() not in key[:2]:
        raise Fail(f"the pool key on chain is {chain_key}: not a USDC pair at fee 500, tick spacing 10, hook {hook}")
    d["poolId"] = cast_call(hook, "poolId()(bytes32)")[0]
    d["PropAmmReference"] = cast_call(block_ref, "priceReference()(address)")[0]
    d["venues"] = cast_call(d["PropAmmReference"], "venues()(address[])")[0]
    d["minWakeBase"] = num(cast_call(block_ref, "minWakeBase()(uint256)"))
    d["minWakeQuote"] = num(cast_call(block_ref, "minWakeQuote()(uint256)"))
    d["minReadGas"] = num(cast_call(block_ref, "minReadGas()(uint256)"))
    d["aggregation"] = num(cast_call(hook, "aggregation()(uint256)"))
    d["v3Config"] = v3_config(hook)
    OUT_FILE.parent.mkdir(parents=True, exist_ok=True)
    OUT_FILE.write_text(json.dumps(d, indent=2) + "\n")
    print(json.dumps({k: v for k, v in d.items() if k != "transactions"}, indent=2))


# ---------------------------------------------------------------- info


def tick_of(sqrt_price_x96):
    return math.floor(math.log((sqrt_price_x96 / 2**96) ** 2) / math.log(1.0001))


def info(args):
    d = load()
    hook = d["AggregatorVaultHook"]
    sqrt_price, tick = pool_state(d)
    lower, upper = num(cast_call(hook, "tickLower()(int24)")), num(cast_call(hook, "tickUpper()(int24)"))
    supply = num(cast_call(hook, "totalSupply()(uint256)"))
    t0, t1 = (num(x) for x in cast_call(hook, "totalAssets()(uint256,uint256)"))
    price = usdc_per_weth(sqrt_price)
    print(json.dumps({
        "hook": hook, "blockReference": d["BlockReference"], "poolId": d["poolId"],
        "pool_tick": tick, "pool_usdc_per_weth": round(price, 2), "range": [lower, upper],
        "in_range": lower <= tick < upper, "shares": supply, "usdc": t0 / 1e6, "weth": t1 / 1e18,
        "share_cap": num(cast_call(hook, "shareCap()(uint256)")),
        "wallet_eth": num(rpc("eth_getBalance", [WALLET, "latest"])) / 1e18,
        "wallet_weth": balance_of(WETH) / 1e18, "wallet_usdc": balance_of(USDC) / 1e6,
        "nonce_latest": nonce_of("latest"), "nonce_pending": nonce_of("pending"),
        "head": head(),
        "v3Config": v3_config(hook),
    }, indent=2))
    # Is a recentre due? The reference's reading is not known until the block, so Uniswap v3's price stands in.
    ref = v3_sqrt()
    new_lower, new_upper = (num(x) for x in cast_call(hook, "recenterRange(uint160)(int24,int24)", ref))
    min_drift = num(cast_call(hook, "recenterMinDrift()(int24)"))
    bound = (d["aggregation"] >> 216) & 0xFFFFFF
    drift = abs(2 * tick_of(ref) - (lower + upper)) // 2
    pool_ticks = abs(tick - tick_of(ref))
    same = (new_lower, new_upper) == (lower, upper)
    due = not ((drift < min_drift or same) and pool_ticks <= bound)
    print(f"recentre on v3's price {usdc_per_weth(ref):.2f}: range {new_lower}..{new_upper} "
          f"({'same as now' if same else 'differs'}), drift {drift} (min {min_drift}), pool {pool_ticks} ticks from it "
          f"(bound {bound}) -> {'DUE' if due else 'NOT DUE: the transaction reverts RecenterNotDue and the bundle is never included'}")


# ---------------------------------------------------------------- deposit


def amounts_for(liquidity, s, a, b):
    """Raw (currency0, currency1) a position of `liquidity` over sqrt prices a..b holds at sqrt price s."""
    if s <= a:
        return liquidity * (b - a) / (a * b), 0.0
    if s >= b:
        return 0.0, liquidity * (b - a)
    return liquidity * (b - s) / (s * b), liquidity * (s - a)


def liquidity_for(x, y, s, a, b):
    """The most liquidity that `x` of currency0 and `y` of currency1 pay for, wherever the price is."""
    if s <= a:
        return x * a * b / (b - a)
    if s >= b:
        return y / (b - a)
    return min(x * s * b / (b - s), y / (s - a))


def plan_deposit(d, usdc_budget, weth_budget, slack_bps):
    hook = d["AggregatorVaultHook"]
    sqrt_price, tick = pool_state(d)
    lower, upper = num(cast_call(hook, "tickLower()(int24)")), num(cast_call(hook, "tickUpper()(int24)"))
    supply = num(cast_call(hook, "totalSupply()(uint256)"))
    keep = 1 - slack_bps / 1e4
    if supply <= 1000:  # a vault that holds nothing: shares are liquidity, 1000 of them locked
        s, a, b = sqrt_price / 2**96, 1.0001 ** (lower / 2), 1.0001 ** (upper / 2)
        shares = int(liquidity_for(usdc_budget, weth_budget, s, a, b) * keep)
        x, y = amounts_for(shares, s, a, b)
        if shares < 1_000_000:
            raise Fail(f"{shares} shares is under the first deposit's minimum of 1,000,000: a larger deposit")
    else:  # pro rata on everything the vault holds
        t0, t1 = (num(v) for v in cast_call(hook, "totalAssets()(uint256,uint256)"))
        ratios = [supply * usdc_budget / t0 if t0 else math.inf, supply * weth_budget / t1 if t1 else math.inf]
        shares = int(min(ratios) * keep)
        x, y = t0 * shares / supply, t1 * shares / supply
    cap = num(cast_call(hook, "shareCap()(uint256)"))
    if cap and supply + shares > cap:
        raise Fail(f"the share cap {cap} would be exceeded")
    return {"shares": shares, "usdc": int(x) + 1, "weth": int(y) + 1, "tick": tick, "range": [lower, upper],
            "in_range": lower <= tick < upper, "supply": supply}


def approvals(d, args, vault=True, block_ref=False, permit=False, weth_in=0, permit_usdc=False):
    """The one-off approvals, only the missing ones. Public transactions."""
    hook = d["AggregatorVaultHook"]
    args = argparse.Namespace(tip="0.05gwei", max_fee=args.max_fee, dry_run=args.dry_run)  # public transactions

    def allowance(token, spender):
        return num(cast_call(token, "allowance(address,address)(uint256)", WALLET, spender))

    todo = []
    if vault:
        todo += [(USDC, hook), (WETH, hook)]
    if block_ref:
        todo += [(WETH, d["BlockReference"])]
    if permit:
        todo += [(WETH, PERMIT2)]
    if permit_usdc:
        todo += [(USDC, PERMIT2)]
    for token, spender in todo:
        if allowance(token, spender) < 2**200:
            print(f"approve {'USDC' if token == USDC else 'WETH'} -> {VENUE_NAMES.get(spender.lower(), spender)}")
            if not args.dry_run:
                send_tx(token, "approve(address,uint256)", spender, MAX, args=args)
    for on, token, need in ((permit, WETH, max(weth_in, 1)), (permit_usdc, USDC, 1)):
        if not on:
            continue
        have, expiry, _ = (num(x) for x in cast_call(PERMIT2, "allowance(address,address,address)(uint160,uint48,uint48)",
                                                    WALLET, token, UNIVERSAL_ROUTER))
        if have < need or expiry < time.time() + 86400:
            print(f"approve Permit2 -> Universal Router for {'USDC' if token == USDC else 'WETH'} (7 days)")
            if not args.dry_run:
                send_tx(PERMIT2, "approve(address,address,uint160,uint48)", token, UNIVERSAL_ROUTER, MAX160,
                        int(time.time()) + 7 * 86400, args=args)


def approve(args):
    """Every approval the run needs, the missing ones only: the vault (deposit), the block reference (the
    wallet's own wake) and Permit2 with the Universal Router (the swap). Public transactions, before the bundles."""
    d = load()
    approvals(d, args, vault=True, block_ref=True, permit=True, weth_in=to_raw(args.weth_in, 18),
              permit_usdc=bool(TAG))


def deposit(args):
    d = load()
    hook = d["AggregatorVaultHook"]
    usdc_b, weth_b = to_raw(args.usdc, 6), to_raw(args.weth, 18)
    have_usdc, have_weth = balance_of(USDC), balance_of(WETH)
    if have_usdc < usdc_b or have_weth < weth_b:
        raise Fail(f"the wallet holds {have_usdc / 1e6} USDC and {have_weth / 1e18} WETH, less than the budget")
    p = plan_deposit(d, usdc_b, weth_b, args.slack_bps)
    price = usdc_per_weth(pool_state(d)[0])
    print(f"pool at tick {p['tick']} ({price:.2f} USDC/WETH), range {p['range']}: "
          f"{'inside' if p['in_range'] else 'OUTSIDE, so only one token is needed'}")
    print(f"deposit {p['shares']} shares for at most {p['usdc'] / 1e6:.6f} USDC and {p['weth'] / 1e18:.8f} WETH "
          f"(budget {usdc_b / 1e6} USDC, {weth_b / 1e18} WETH)")
    if args.dry_run:
        return
    approvals(d, args, vault=True)
    r = send_tx(hook, "deposit(uint256,uint256,uint256,address)", p["shares"], usdc_b, weth_b, WALLET, args=args)
    print(f"wallet now: {balance_of(USDC) / 1e6} USDC, {balance_of(WETH) / 1e18} WETH; "
          f"shares {num(cast_call(hook, 'balanceOf(address)(uint256)', WALLET))}")
    return r


# ---------------------------------------------------------------- bundles


def mktx(to, sig, params, nonce, gas, args):
    return sh(["cast", "mktx", to, sig, *map(str, params), "--rpc-url", RPC, *SIGN, "--gas-limit", str(gas),
               "--nonce", str(nonce), *fees(args)])


def keccak(raw):
    return sh(["cast", "keccak", raw])


def encode_swap(d, weth_in, min_out):
    """Universal Router `execute` arguments: one V4_SWAP of an exact input of WETH on the vault's pool,
    SETTLE_ALL, TAKE_ALL (the encoding of script/Swap.s.sol, zeroForOne false)."""
    key = pool_key(d)
    p0 = sh(["cast", "abi-encode", "f(((address,address,uint24,int24,address),bool,uint128,uint128,bytes))",
             f"({key},false,{weth_in},{min_out},0x)"])
    p1 = sh(["cast", "abi-encode", "f(address,uint256)", WETH, str(weth_in)])
    p2 = sh(["cast", "abi-encode", "f(address,uint256)", USDC, str(min_out)])
    inp = sh(["cast", "abi-encode", "f(bytes,bytes[])", "0x060c0f", f"[{p0},{p1},{p2}]"])
    return "0x10", f"[{inp}]"


def swap_min_out(d, weth_in, tol_bps):
    """The least USDC the swap accepts: the vault's own indicative quote (the best maker's bid at the last
    stored reading, less the depositors' share) less `tol_bps`. With no recent reading, Uniswap v3's price
    less `tol_bps` plus 50 bps. Refused when the two disagree by more than 2 percent."""
    hook = d["AggregatorVaultHook"]
    v3 = weth_in * usdc_per_weth(v3_sqrt()) / 1e12
    quoted = num(cast_call(hook, "getIndicativeQuote((address,address,uint24,int24,address),bool,int256,bytes)(uint256)",
                           pool_key(d), "false", f"-{weth_in}", "0x"))
    if quoted:
        if abs(quoted - v3) / v3 > 0.02:
            raise Fail(f"the vault quotes {quoted / 1e6:.6f} USDC and Uniswap v3 {v3 / 1e6:.6f}: not trusting either")
        return int(quoted * (1 - tol_bps / 1e4)), f"indicative quote {quoted / 1e6:.6f} USDC"
    return int(v3 * (1 - (tol_bps + 50) / 1e4)), f"v3 price (no stored reading) {v3 / 1e6:.6f} USDC"


def wake_min_out(dust, tol_bps):
    return int(dust * usdc_per_weth(v3_sqrt()) / 1e12 * (1 - tol_bps / 1e4))


def build_txs(d, args, kind, nonce):
    """The signed transactions of a bundle, in order, for `nonce` and the wallet's later ones."""
    hook, block_ref = d["AggregatorVaultHook"], d["BlockReference"]
    weth_in = to_raw(args.weth_in, 18)
    txs = []

    def swap_tx(n):
        min_out, why = swap_min_out(d, weth_in, args.tol_bps)
        cmds, inputs = encode_swap(d, weth_in, min_out)
        if args.verbose:
            print(f"  swap {weth_in / 1e18} WETH, min out {min_out / 1e6:.6f} USDC ({why})")
        return mktx(UNIVERSAL_ROUTER, "execute(bytes,bytes[],uint256)", [cmds, inputs, int(time.time()) + 600], n,
                    args.gas_swap, args)

    if kind == "swap":
        txs.append(swap_tx(nonce))
    elif args.wake == "swap":  # the swap's own wake forms the reading; the recentre then takes it
        txs.append(swap_tx(nonce))
        txs.append(mktx(hook, "recenter()", [], nonce + 1, args.gas_recenter, args))
    else:  # a wake of the wallet's own, then the recentre on the reading it stored
        dust = args.dust if args.dust else d["minWakeBase"]
        venues = "[" + ",".join(d["venues"]) + "]"
        txs.append(mktx(block_ref, "wakeAndRead(address[],bool,uint256,uint256)",
                        [venues, "true", dust, wake_min_out(dust, args.tol_bps)], nonce, args.gas_wake, args))
        txs.append(mktx(hook, "recenter()", [], nonce + 1, args.gas_recenter, args))
    return txs


def run_bundle(d, args, kind):
    """One bundle per block until it is included. A transaction of it that would revert keeps the whole
    bundle out of the block, so waiting costs nothing."""
    start = head()
    base_fee = int(rpc("eth_getBlockByNumber", ["latest", False])["baseFeePerGas"], 16)
    print(f"head {start}, base fee {base_fee / 1e9:.3f} gwei, nonce latest {nonce_of('latest')} "
          f"pending {nonce_of('pending')}")
    for attempt in range(args.max_blocks):
        h = head()
        base_fee = int(rpc("eth_getBlockByNumber", ["latest", False])["baseFeePerGas"], 16)
        if base_fee + to_wei(args.tip) > to_wei(args.max_fee) and not args.dry_run:
            # The builder cannot include a transaction whose max fee is under the next block's base fee.
            if attempt % 10 == 0:
                print(f"base fee {base_fee / 1e9:.3f} gwei is above the max fee {args.max_fee}: waiting", flush=True)
            time.sleep(4)
            continue
        nonce = nonce_of("latest")
        txs = build_txs(d, args, kind, nonce)
        hashes = [keccak(t) for t in txs]
        target = h + 1
        if args.dry_run:
            print(json.dumps({"target": target, "nonce": nonce, "txs": txs, "hashes": hashes}, indent=1))
            return
        if args.route == "titan":
            try:
                rpc("eth_sendBundle", [{"txs": txs, "blockNumber": hex(target)}], url=TITAN_RPC)
            except Fail as e:
                print(f"bundle for {target} not accepted: {e}", file=sys.stderr)
        else:  # a local node with automine off: the transactions, then a block
            for t in txs:
                rpc("eth_sendRawTransaction", [t])
            if args.mine:
                rpc("evm_mine", [])
        while head() < target:
            time.sleep(1)
        time.sleep(0 if args.route == "local" else 3)
        receipts = [rpc("eth_getTransactionReceipt", [x]) for x in hashes]
        if all(receipts):
            out = []
            for x, r in zip(hashes, receipts):
                out.append({"tx": x, "block": int(r["blockNumber"], 16), "index": int(r["transactionIndex"], 16),
                            "status": int(r["status"], 16), "gas_used": int(r["gasUsed"], 16),
                            "effective_gas_price": int(r["effectiveGasPrice"], 16)})
            print(json.dumps({"attempt": attempt, "included": out,
                              "cost_eth": sum(o["gas_used"] * o["effective_gas_price"] for o in out) / 1e18}, indent=1))
            swap_at = 0 if kind == "swap" or args.wake == "swap" else None
            if swap_at is not None:
                print(f"verify: python3 script/aggregator_run.py verify {hashes[swap_at]}")
            return hashes
        if attempt % 10 == 0:
            print(f"attempt {attempt}: not in block {target}", flush=True)
    raise Fail("not included within the block limit")


def recenter(args):
    d = load()
    weth_in = to_raw(args.weth_in, 18)
    dust = args.dust if args.dust else d["minWakeBase"]
    need = (len(d["venues"]) * dust if args.wake == "wallet" else weth_in)
    if balance_of(WETH) < need:
        raise Fail(f"the wallet holds {balance_of(WETH) / 1e18} WETH, the wake needs {need / 1e18}")
    approvals(d, args, vault=False, block_ref=args.wake == "wallet", permit=args.wake == "swap", weth_in=weth_in)
    info_due(d)
    return run_bundle(d, args, "recenter")


def info_due(d):
    hook = d["AggregatorVaultHook"]
    ref = v3_sqrt()
    sqrt_price, tick = pool_state(d)
    lower, upper = num(cast_call(hook, "tickLower()(int24)")), num(cast_call(hook, "tickUpper()(int24)"))
    new_lower, new_upper = (num(x) for x in cast_call(hook, "recenterRange(uint160)(int24,int24)", ref))
    min_drift = num(cast_call(hook, "recenterMinDrift()(int24)"))
    bound = (d["aggregation"] >> 216) & 0xFFFFFF
    drift = abs(2 * tick_of(ref) - (lower + upper)) // 2
    same = (new_lower, new_upper) == (lower, upper)
    if (drift < min_drift or same) and abs(tick - tick_of(ref)) <= bound:
        print("warning: a recentre does not look due (see `info`): the bundle will wait for a block where it is")


def swap(args):
    d = load()
    weth_in = to_raw(args.weth_in, 18)
    if balance_of(WETH) < weth_in:
        raise Fail(f"the wallet holds {balance_of(WETH) / 1e18} WETH, less than {args.weth_in}")
    approvals(d, args, vault=False, permit=True, weth_in=weth_in)
    return run_bundle(d, args, "swap")


# ---------------------------------------------------------------- verify


def word(data, i):
    return data[i * 64:(i + 1) * 64]


def signed(w):
    v = int(w, 16)
    return v - (1 << 256) if v >= 1 << 255 else v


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


def titan_names():
    try:
        venues = requests.post(TITAN_DATA, json={"jsonrpc": "2.0", "id": 1, "method": "titan_getPammVenues",
                                                 "params": []}, timeout=20).json()["result"]["venues"]
    except Exception:
        return {}
    out = {}
    for v in venues:
        for a in [v["quoteAddress"], *v["pricedAddresses"]]:
            out.setdefault(a.lower(), v["maker"])
    return out


def hookless_quote(weth_in, block):
    """USDC that Uniswap's hookless 0.05% ETH/USDC pool pays for `weth_in` of ETH, and the hookless WETH/USDC
    pool for the same WETH, on the state after `block`."""
    sig = "quoteExactInputSingle(((address,address,uint24,int24,address),bool,uint128,bytes))(uint256,uint256)"
    out = {}
    for label, key, zfo in (("ETH/USDC", f"({NATIVE},{USDC},500,10,{ZERO})", "true"),
                            ("WETH/USDC", f"({USDC},{WETH},500,10,{ZERO})", "false")):
        try:
            out[label] = num(cast_call(V4_QUOTER, sig, f"({key},{zfo},{weth_in},0x)", block=block, url=ARCHIVE_RPC))
        except Fail as e:
            out[label] = f"unavailable ({str(e)[-80:]})"
    return out


def verify(args):
    d = load()
    hook, block_ref = d["AggregatorVaultHook"].lower(), d["BlockReference"].lower()
    venues = [v.lower() for v in d["venues"]]
    names = dict(VENUE_NAMES)
    names.update({a: n for a, n in titan_names().items() if a not in names})
    receipt = rpc("eth_getTransactionReceipt", [args.tx])
    if not receipt:
        raise Fail("no receipt: the transaction is not mined")
    number = int(receipt["blockNumber"], 16)
    index = int(receipt["transactionIndex"], 16)
    block = rpc("eth_getBlockByNumber", [receipt["blockNumber"], True])
    tx = block["transactions"][index]
    sender = receipt["from"].lower()
    builder = bytes.fromhex(block["extraData"][2:]).decode("utf-8", "replace")
    price = int(receipt["effectiveGasPrice"], 16)
    gas = int(receipt["gasUsed"], 16)
    print(f"block {number}  builder {builder!r}  tx at index {index} of {len(block['transactions'])}  "
          f"status {int(receipt['status'], 16)}")

    print("\nmaker updates placed before the transaction in its block (priority registry or a direct call):")
    updated = {}
    for t in block["transactions"][:index]:
        i = int(t["transactionIndex"], 16)
        to = (t.get("to") or "").lower()
        targets = registry_targets(t["input"]) if to == REGISTRY else ([to] if to in names and t["from"].lower() != sender else [])
        for tg in targets:
            name = names.get(tg.lower(), tg.lower())
            updated.setdefault(name, i)
            print(f"  {i:4d}  {name:10s} via {'registry' if to == REGISTRY else 'direct':8s} {t['hash']}")
    named = [names.get(v, v) for v in venues]
    print(f"  ({index} transactions before ours; makers of the reference updated: "
          f"{sum(1 for n in named if n in updated)} of {len(named)}: "
          f"{', '.join(n for n in named if n in updated) or 'none'})")

    logs = receipt["logs"]
    print("\nreading (ReadingStored of the block reference in this transaction):")
    stored = [lg for lg in logs if lg["address"].lower() == block_ref and lg["topics"][0] == T_READING]
    if not stored:
        print("  none: this transaction served a reading stored earlier in the block, or formed none")
    for lg in stored:
        dd = lg["data"][2:]
        mid, used, mask = (int(word(dd, k), 16) for k in range(3))
        full = (1 << len(venues)) - 1
        print(f"  mid {mid / 1e18 if mid > 10**15 else mid / 1e6:.4f} USDC/WETH, venues behind it {used}, "
              f"woken mask {mask:#x} of {full:#x} -> woken {mask & full == full}")

    print("\nmaker legs (ERC20 transfers between the venues and the PoolManager or the vault):")
    # A maker may pay from an address of its own, so its payment is the next transfer of the other token
    # to whoever sold it the input: the PoolManager for a leg, the vault for a dust sale.
    legs = []
    for lg in logs:
        if lg["topics"][0] != T_TRANSFER or len(lg["topics"]) != 3:
            continue
        frm, to = addr(lg["topics"][1][2:]).lower(), addr(lg["topics"][2][2:]).lower()
        amt = int(lg["data"], 16)
        token = lg["address"].lower()
        if token not in (USDC.lower(), WETH.lower()):
            continue
        for kind, src in (("leg", POOL_MANAGER.lower()), ("dust", hook)):
            if frm == src and to in venues:
                legs.append({"venue": to, "kind": kind, "in": amt, "token_in": token, "out": None, "src": src})
        for item in legs:
            if item["out"] is None and to == item["src"] and token != item["token_in"]:
                item["out"] = amt
                break
    fmt = lambda a, t: "-" if a is None else (f"{a / 1e18:.8f} WETH" if t == WETH.lower() else f"{a / 1e6:.6f} USDC")
    for item in legs:
        other = USDC.lower() if item["token_in"] == WETH.lower() else WETH.lower()
        print(f"  {item['kind']:4s} {names.get(item['venue'], item['venue']):10s} in {fmt(item['in'], item['token_in']):16s}"
              f" out {fmt(item['out'], other)}")
    if not legs:
        print("  none")

    print("\ncurve part (the vault's position, through the PoolManager's swap):")
    swaps = [lg for lg in logs if lg["address"].lower() == POOL_MANAGER.lower() and lg["topics"][0] == T_SWAP
             and lg["topics"][1].lower() == d["poolId"].lower()]
    if not swaps:
        print("  none: the PoolManager's swap did not run, all of it went to the hook's own path")
    for lg in swaps:
        dd = lg["data"][2:]
        a0, a1 = signed(word(dd, 0)), signed(word(dd, 1))
        if a0 == 0 and a1 == 0:
            print("  the PoolManager's swap traded nothing: all of the input went to the hook's own path (makers or Uniswap v3, see below)")
        else:
            print(f"  swapper's delta {a0 / 1e6:+.6f} USDC, {a1 / 1e18:+.8f} WETH; pool price after "
                  f"{usdc_per_weth(int(word(dd, 2), 16)):.2f} USDC/WETH")
    donates = [lg for lg in logs if lg["address"].lower() == POOL_MANAGER.lower() and lg["topics"][0] == T_DONATE
               and lg["topics"][1].lower() == d["poolId"].lower()]
    hook_swaps = [lg for lg in logs if lg["address"].lower() == hook and lg["topics"][0] == T_HOOKSWAP]
    print("\nLP donation (s):")
    for lg in donates:
        dd = lg["data"][2:]
        print(f"  {int(word(dd, 0), 16) / 1e6:.6f} USDC, {int(word(dd, 1), 16) / 1e18:.10f} WETH")
    if not donates:
        print("  none")
    for lg in hook_swaps:
        dd = lg["data"][2:]
        a0, a1 = signed(word(dd, 0)), signed(word(dd, 1))
        print(f"  HookSwap: the part the hook filled itself (makers or Uniswap v3), {a0 / 1e6:+.6f} USDC and {a1 / 1e18:+.8f} WETH on the pool's side, "
              f"depositors' share {int(word(dd, 2), 16) / 100:.0f} bps")

    # What the swapper paid and received, in whichever direction.
    paid = {WETH.lower(): 0, USDC.lower(): 0}
    got = {WETH.lower(): 0, USDC.lower(): 0}
    for lg in logs:
        if lg["topics"][0] == T_TRANSFER and len(lg["topics"]) == 3 and lg["address"].lower() in paid:
            frm, to = addr(lg["topics"][1][2:]).lower(), addr(lg["topics"][2][2:]).lower()
            if frm == sender and to == POOL_MANAGER.lower():
                paid[lg["address"].lower()] += int(lg["data"], 16)
            if to == sender:
                got[lg["address"].lower()] += int(lg["data"], 16)
    t_in = WETH.lower() if paid[WETH.lower()] else USDC.lower()
    t_out = USDC.lower() if t_in == WETH.lower() else WETH.lower()
    unit = lambda t, a: f"{a / 1e18:.8f} WETH" if t == WETH.lower() else f"{a / 1e6:.6f} USDC"
    out = got[t_out]
    print(f"\nswapper paid {unit(t_in, paid[t_in])} and received {unit(t_out, out)}")
    print(f"gas {gas}, effective price {price / 1e9:.4f} gwei, cost {gas * price / 1e18:.8f} ETH")

    print("\npath (PathFilled of the vault, vault 2.1):")
    global T_PATHFILLED
    T_PATHFILLED = T_PATHFILLED or {
        sh(["cast", "keccak", "PathFilled(bytes32,address,uint8,uint256,uint256)"]): "v21b",
        # the vault 2.1 deployed from 5e9f939 emitted this one: a bool (fresh) and the v3 quote
        sh(["cast", "keccak", "PathFilled(bytes32,address,bool,uint256)"]): "v21a",
    }
    filled = [lg for lg in logs if lg["address"].lower() == hook and lg["topics"][0] in T_PATHFILLED]
    for lg in filled:
        if T_PATHFILLED[lg["topics"][0]] == "v21a":
            venue = 0 if int(word(lg["data"][2:], 0), 16) else 1
            v3_quote = int(word(lg["data"][2:], 1), 16)
            v4_quote = 0
        else:
            venue = int(word(lg["data"][2:], 0), 16)
            v3_quote = int(word(lg["data"][2:], 1), 16)
            v4_quote = int(word(lg["data"][2:], 2), 16)
        fresh = venue == 0
        quote = max(v3_quote, v4_quote)
        print(f"  filled by {['the makers (a fresh reading of the block)', 'Uniswap v3 (no fresh reading)', 'the hookless Uniswap v4 pool (no fresh reading)'][venue]}")
        print(f"  v3 quote {unit(t_out, v3_quote)}, v4 quote {unit(t_out, v4_quote)} for the whole input; swapper received {unit(t_out, out)} "
              f"({(out - quote) / quote * 1e4:+.2f} bps against the better)" if quote else "  baseline quote 0")
        if fresh:
            print(f"  the makers' updates placed before the transaction are listed above "
                  f"({sum(1 for n in named if n in updated)} of {len(named)})")
        else:
            print(f"  makers' updates before it: {sum(1 for n in named if n in updated)} of {len(named)} "
                  f"(the swap did not need them)")
    if not filled:
        print("  no PathFilled event: not a vault 2.1 swap, or it reverted")

    if t_in == WETH.lower() and not LOCAL:
        for blk in (number - 1, number):
            q = hookless_quote(paid[t_in], blk)
            line = "  ".join(f"{k} {v / 1e6:.6f} USDC ({(out - v) / v * 1e4:+.1f} bps ours vs it)"
                             if isinstance(v, int) else f"{k} {v}" for k, v in q.items())
            print(f"Uniswap hookless 0.05% on the state after block {blk}: {line}")


# ---------------------------------------------------------------- main


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    def common(p, bundle=False):
        p.add_argument("--tip", default="0.15gwei" if bundle else "0.05gwei", help="priority fee per gas")
        p.add_argument("--max-fee", default="0.45gwei")
        p.add_argument("--dry-run", action="store_true")
        if bundle:
            p.add_argument("--route", choices=["titan", "local"], default="titan")
            p.add_argument("--mine", action="store_true", help="local route: mine a block after sending")
            p.add_argument("--max-blocks", type=int, default=400)
            p.add_argument("--weth-in", default="0.001", help="WETH the test swap sells")
            p.add_argument("--tol-bps", type=int, default=100, help="slack under the quoted price")
            p.add_argument("--gas-swap", type=int, default=9_000_000)
            p.add_argument("--gas-wake", type=int, default=9_000_000)
            p.add_argument("--gas-recenter", type=int, default=3_000_000)
            p.add_argument("--verbose", action="store_true")

    p = sub.add_parser("deploy")
    common(p)
    p.add_argument("--broadcast", action="store_true")
    p.add_argument("--max-base-fee", default="0.3gwei", help="with --broadcast, wait until the base fee is at most this")
    p.add_argument("--env", action="append", default=[], metavar="KEY=VALUE", help="a Deploy.s.sol parameter, e.g. PAIR=USDC_CBBTC")
    p.add_argument("--libraries", action="append", default=[], metavar="PATH:NAME:ADDRESS",
                   help="a library already deployed, e.g. src/libraries/AggregatorLib.sol:AggregatorLib:0x...; repeatable")
    p.set_defaults(f=deploy)
    p = sub.add_parser("deployment")
    p.set_defaults(f=deployment)
    p = sub.add_parser("info")
    p.set_defaults(f=info)
    p = sub.add_parser("approve")
    common(p)
    p.add_argument("--weth-in", default="0.001")
    p.set_defaults(f=approve)
    p = sub.add_parser("deposit")
    common(p)
    p.add_argument("--usdc", default="2.8", help="most USDC to pay")
    p.add_argument("--weth", default="0.0045", help="most WETH to pay")
    p.add_argument("--slack-bps", type=int, default=50, help="shares are sized this far under the budget")
    p.set_defaults(f=deposit)
    p = sub.add_parser("recenter")
    common(p, bundle=True)
    p.add_argument("--wake", choices=["wallet", "swap"], default="swap",
                   help="swap (default): the Universal Router swap wakes and is the test swap, then recenter(). wallet: wakeAndRead, then recenter()")
    p.add_argument("--dust", type=int, default=0, help="wei of WETH sold to each maker (default: the block reference's minimum)")
    p.set_defaults(f=recenter)
    p = sub.add_parser("swap")
    common(p, bundle=True)
    p.set_defaults(f=swap, wake="wallet")
    p = sub.add_parser("verify")
    p.add_argument("tx")
    p.set_defaults(f=verify)
    args = ap.parse_args()
    try:
        args.f(args)
    except Fail as e:
        sys.exit(str(e))


if __name__ == "__main__":
    main()

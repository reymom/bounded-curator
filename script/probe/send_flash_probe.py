#!/usr/bin/env python3
"""FlashProbe: a $1k-$10k round trip through a vault 2.1 hook inside one PoolManager.unlock, sent as a Titan bundle.

    python3 script/probe/send_flash_probe.py deploy [--broadcast]
    python3 script/probe/send_flash_probe.py buy-base [--usdc 2.37] [--weth 0.0014] [--slippage-bps 100] [--broadcast]
    python3 script/probe/send_flash_probe.py fund --probe 0x... --token usdc|base --amount 2 [--broadcast]
    python3 script/probe/send_flash_probe.py run --probe 0x... --size-usd 1000 --dir base-in|usdc-in --max-loss-usd 2
    python3 script/probe/send_flash_probe.py verify <tx hash>
    python3 script/probe/send_flash_probe.py sweep --probe 0x... [--broadcast]

The pair is `--pair usdc-weth` (default, the final USDC/WETH hook) or `--pair usdc-cbbtc`, or `PROBE_PAIR` in the
environment. `PROBE_HOOK` (or `--hook`) names the hook: the USDC/cbBTC hook has no default, it is the one the
deployment printed. `--dir` is `usdc-in` or `base-in` (`weth-in` and `cbbtc-in` are the same, checked against the
pair). `verify` reads the pair from the probe itself (its v3 pool), so it needs no flag.

`deploy`, `fund` and `sweep` print the command they would run and run it only with `--broadcast`. `run` offers one
signed transaction to Titan's builder as `eth_sendBundle` for the next block, block after block, until it is
included or `--max-blocks` pass. The transaction reverts unless the vault's makers fill the first leg (it must pay
more than Uniswap v3 would) and the round trip costs at most `--max-loss-usd`; a bundle holding a transaction that
reverts is not included, so waiting and a stale block cost nothing. Only gas is paid, and only on inclusion.

The wallet is the project keystore, opened by `cast` and `forge` with the password file; the key is never read here.
For a rehearsal on an anvil fork set LIVE_RPC (the fork) and LIVE_PRIVATE_KEY (an anvil key): nothing else is
read or written, `run` then sends one transaction to that node instead of a bundle, and `apply-fixture` replays
Titan's overrides on it. Never set either on the real run.
"""
import argparse
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import time

import requests

HOME = pathlib.Path.home()
ROOT = pathlib.Path(__file__).resolve().parents[2]
if os.environ.get("LIVE_PRIVATE_KEY"):
    SIGN = ["--private-key", os.environ["LIVE_PRIVATE_KEY"]]
else:
    SIGN = ["--keystore", str(HOME / ".foundry" / "keystores" / "uhi11-hookathon"),
            "--password-file", str(HOME / ".config" / "uhi11-hookathon" / "keystore.pass")]
LOCAL = "LIVE_RPC" in os.environ
RPC = os.environ.get("LIVE_RPC", "https://ethereum-rpc.publicnode.com")
TITAN_RPC = "https://rpc.titanbuilder.xyz"

USDC = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
WETH = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
CBBTC = "0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf"
# The pairs a probe can be built for. USDC is currency0 in each (it sorts first). `v3` is the pool the probe quotes
# against and sells back on, `v4` the hook's hookless venue (fee, tick spacing; 0, 0 for none), `hook` the default
# hook: the final USDC/WETH hook, and none for USDC/cbBTC (PROBE_HOOK=0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888
# is the first vault 2.1 hook and its probe).
PAIRS = {
    "usdc-weth": {"hook": "0x7e8372eedA9938b8f851abBf436af788E77CE888", "v3": "0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640",
                  "v4": (0, 0), "base": WETH, "base_name": "WETH", "base_dec": 18},
    "usdc-cbbtc": {"hook": None, "v3": "0x4548280AC92507C9092a511C7396Cbea78FA9E49",
                   "v4": (3000, 60), "base": CBBTC, "base_name": "cbBTC", "base_dec": 8,
                   # Fermi's quote address for this pair, and the contract its price updates are direct calls to
                   # (Titan's override holds its state there), which neither Titan's list nor the verifier names.
                   "names": {"0xf6d5b2fefec7b420d9990b95790adfd3d4c4f977": "Fermi",
                             "0x10e1a2b624e14ac59426199e520320313a98b0be": "Fermi"}},
}
PAIR = None  # the selected entry of PAIRS, set by select_pair()
HOOK = None
V3_POOL = None
FLASH_EVENT = "FlashProbed(bool,uint256,uint256,uint256,uint256,uint256)"
# The final hook's PathFilled (venue: 0 makers, 1 v3, 2 v4) and the first vault 2.1 hook's (fresh, v3 quote).
PATH_EVENTS = {"PathFilled(bytes32,address,uint8,uint256,uint256)": "venue", "PathFilled(bytes32,address,bool,uint256)": "fresh"}
GAS_LIMIT = 8_000_000  # above the hook's swap reserve (3.83M final, 5.8M first); only gas used is paid


class Fail(Exception):
    pass


def sh(args):
    out = subprocess.run(args, cwd=ROOT, capture_output=True, text=True)
    if out.returncode != 0:
        # The command line holds paths only (or an anvil key), never the keystore's key or its password.
        raise Fail(f"command failed: {' '.join(args[:4])}\n{out.stderr[-2000:]}")
    return out.stdout.strip()


def rpc(method, params, url=None):
    r = requests.post(url or RPC, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=30).json()
    if "error" in r:
        raise Fail(f"{method}: {r['error']}")
    return r["result"]


def keccak_text(text):
    return sh(["cast", "keccak", text])


def head():
    return int(rpc("eth_blockNumber", []), 16)


def to_wei(s):
    """'0.25gwei' or an integer wei string to wei."""
    s = str(s).strip().lower()
    if s.endswith("gwei"):
        return int(round(float(s[:-4]) * 1e9))
    return int(s)


def call(to, sig, *args):
    return sh(["cast", "call", to, sig, *map(str, args), "--rpc-url", RPC]).split()[0]


def wallet():
    return sh(["cast", "wallet", "address", *SIGN])


def select_pair(args=None):
    """Sets PAIR, HOOK and V3_POOL from `--pair` / PROBE_PAIR and `--hook` / PROBE_HOOK."""
    global PAIR, HOOK, V3_POOL
    name = (getattr(args, "pair", None) or os.environ.get("PROBE_PAIR") or "usdc-weth")
    if name not in PAIRS:
        raise Fail(f"unknown pair {name}: {', '.join(PAIRS)}")
    PAIR = dict(PAIRS[name], name=name)
    HOOK = getattr(args, "hook", None) or os.environ.get("PROBE_HOOK") or PAIR["hook"]
    V3_POOL = PAIR["v3"]


def hook_required():
    if not HOOK:
        raise Fail(f"pair {PAIR['name']} has no default hook: pass --hook or set PROBE_HOOK")


def base_usd(pool=None, dec=None):
    """USD per whole base token from the pair's v3 spot (token0 USDC, token1 the base): base raw per USDC raw is
    sqrtP^2 / 2^192, so USD per base unit is 2^192 / sqrtP^2 (10^dec / 10^6 to whole tokens)."""
    slot0 = rpc("eth_call", [{"to": pool or V3_POOL, "data": "0x3850c7bd"}, "latest"])
    sqrt_p = int(slot0[2:66], 16)
    return (1 << 192) * 10 ** (dec or PAIR["base_dec"]) / (sqrt_p * sqrt_p) / 1e6


def eth_usd():
    return base_usd()


def units(usd, token):
    """Raw units of `token` worth `usd` dollars at v3's spot."""
    if token == USDC:
        return int(usd * 1e6)
    return int(usd / base_usd() * 10 ** PAIR["base_dec"])


def fees(args):
    return ["--priority-gas-price", args.tip, "--gas-price", args.max_fee]


def deploy(args):
    hook_required()
    v4_fee, v4_tick = PAIR["v4"]
    cmd = ["forge", "create", "script/probe/FlashProbe.sol:FlashProbe", "--rpc-url", RPC, "--broadcast", *SIGN,
           *fees(args), "--constructor-args", HOOK, V3_POOL, str(v4_fee), str(v4_tick)]
    cmd_print = [c if c not in SIGN or c.startswith("--") else "<keystore-or-key>" for c in cmd]
    print(f"forge create FlashProbe, constructor args: hook {HOOK}, v3 pool {V3_POOL}, v4 venue {v4_fee}/{v4_tick}"
          f" ({PAIR['name']})")
    print("  " + " ".join(cmd_print))
    if args.broadcast:
        print(sh(cmd))


def fund(args):
    token = USDC if args.token == "usdc" else PAIR["base"]
    amount = round(float(args.amount) * 10 ** (6 if args.token == "usdc" else PAIR["base_dec"]))
    steps = []
    if token == WETH:
        steps.append(["cast", "send", WETH, "deposit()", "--value", str(amount)])
    steps.append(["cast", "send", token, "transfer(address,uint256)", args.probe, str(amount)])
    for s in steps:
        full = s + ["--rpc-url", RPC, *SIGN, *fees(args)]
        print("  " + " ".join(s) + " --rpc-url ... --keystore ... --password-file ... " + " ".join(fees(args)))
        if args.broadcast:
            sh(full)
    if args.broadcast:
        print("probe balance:", call(token, "balanceOf(address)(uint256)", args.probe))


def sweep(args):
    for token in (USDC, PAIR["base"]):
        cmd = ["cast", "send", args.probe, "sweep(address)", token, "--rpc-url", RPC, *SIGN, *fees(args)]
        print(f"  cast send {args.probe} 'sweep(address)' {token} --rpc-url ... --keystore ... {' '.join(fees(args))}")
        if args.broadcast:
            sh(cmd)


SWAP_ROUTER = "0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45"  # Uniswap SwapRouter02
QUOTER_V2 = "0x61fFE014bA17989E743c5F6cB21bF9697530B21e"
TIERS = (100, 500, 3000, 10000)


def v3_path(*hops):
    """Packed path: token, fee, token, fee, token."""
    return "0x" + "".join(format(h, "06x") if isinstance(h, int) else h[2:].lower() for h in hops)


def quote_single(token_in, token_out, fee, amount):
    out = sh(["cast", "call", QUOTER_V2, "quoteExactInputSingle((address,address,uint256,uint24,uint160))(uint256,uint160,uint32,uint256)",
              f"({token_in},{token_out},{amount},{fee},0)", "--rpc-url", RPC])
    return int(out.split()[0])


def quote_path(path, amount):
    out = sh(["cast", "call", QUOTER_V2, "quoteExactInput(bytes,uint256)(uint256,uint160[],uint32[],uint256)", path, str(amount), "--rpc-url", RPC])
    return int(out.split()[0])


def best_route(token_in, token_out, amount):
    """The best direct v3 pool of the two tokens by an on-chain quote, or through USDC when that pays more:
    (quote, calldata of the SwapRouter02 call without the slippage floor, description)."""
    cands = []
    for fee in TIERS:
        try:
            cands.append((quote_single(token_in, token_out, fee, amount), ("single", fee), f"direct {fee / 1e4:g}%"))
        except Fail:
            pass
    if USDC not in (token_in, token_out):
        for f1 in (500,):  # the deep USDC/WETH tier
            for f2 in (500, 3000):
                try:
                    path = v3_path(token_in, f1, USDC, f2, token_out)
                    cands.append((quote_path(path, amount), ("path", path), f"via USDC {f1 / 1e4:g}% then {f2 / 1e4:g}%"))
                except Fail:
                    pass
    if not cands:
        raise Fail(f"no Uniswap v3 route from {token_in} to {token_out}")
    return max(cands, key=lambda c: c[0])


def buy_base(args):
    """Sells the wallet's USDC, and optionally WETH, for the pair's base token on Uniswap v3 through SwapRouter02:
    the best pool by an on-chain quote, one `multicall`, the slippage floor taken from the same quote."""
    base = PAIR["base"]
    me = wallet()
    usdc_in = int(float(args.usdc) * 1e6) if args.usdc is not None else int(call(USDC, "balanceOf(address)(uint256)", me))
    weth_in = int(float(args.weth) * 1e18) if args.weth else 0
    legs = []  # (token, amount)
    if usdc_in and base != USDC:
        legs.append((USDC, usdc_in))
    if weth_in and base != WETH:
        legs.append((WETH, weth_in))
    if not legs:
        raise Fail("nothing to buy with")
    calls, total_out = [], 0
    for token, amount in legs:
        bal = int(call(token, "balanceOf(address)(uint256)", me))
        if bal < amount:
            raise Fail(f"the wallet holds {bal} raw of {token}, less than {amount}")
        out, route, desc = best_route(token, base, amount)
        floor = out * (10_000 - args.slippage_bps) // 10_000
        total_out += out
        if route[0] == "single":
            data = sh(["cast", "calldata", "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
                       f"({token},{base},{route[1]},{me},{amount},{floor},0)"])
        else:
            data = sh(["cast", "calldata", "exactInput((bytes,address,uint256,uint256))", f"({route[1]},{me},{amount},{floor})"])
        calls.append((token, amount, data))
        print(f"  sell {amount} raw of {token}: quote {out} raw {PAIR['base_name']} ({desc}), floor {floor} at {args.slippage_bps} bps")
    print(f"  quoted total {total_out} raw {PAIR['base_name']} = {total_out / 10 ** PAIR['base_dec']}")
    steps = []
    for token, amount, _ in calls:
        if int(call(token, "allowance(address,address)(uint256)", me, SWAP_ROUTER)) < amount:
            steps.append(["cast", "send", token, "approve(address,uint256)", SWAP_ROUTER, str(amount)])
    steps.append(["cast", "send", SWAP_ROUTER, "multicall(bytes[])", "[" + ",".join(d for _, _, d in calls) + "]"])
    for st in steps:
        full = st + ["--rpc-url", RPC, "--timeout", "300", *SIGN, *fees(args)]
        shown = st[:4] if st[3].startswith("multicall") else st
        print("  " + " ".join(shown) + (" ..." if st[3].startswith("multicall") else "") + " --rpc-url ... --keystore ... " + " ".join(fees(args)))
        if args.broadcast:
            sh(full)
    if args.broadcast:
        print("base token balance:", call(base, "balanceOf(address)(uint256)", me))


def apply_fixture(args):
    """Rehearsal only: replay Titan's state overrides on the anvil fork and set the next block's time."""
    if not LOCAL:
        raise Fail("apply-fixture works on a local anvil fork only: set LIVE_RPC")
    f = json.load(open(args.fixture))
    if f["fullStateAccounts"]:
        raise Fail("fixture has full-state overrides")
    h = head()
    if h != f["forkBlock"]:
        print(f"warning: the fork is at block {h}, the fixture's parent block is {f['forkBlock']}", file=sys.stderr)
    s = f["storage"]
    for a, k, v in zip(s["accounts"], s["slots"], s["values"]):
        rpc("anvil_setStorageAt", [a, "0x" + k[2:].rjust(64, "0"), "0x" + v[2:].rjust(64, "0")])
    for a, v in zip(f["balances"]["accounts"], f["balances"]["values"]):
        rpc("anvil_setBalance", [a, hex(int(v))])
    for a, v in zip(f["nonces"]["accounts"], f["nonces"]["values"]):
        rpc("anvil_setNonce", [a, hex(int(v))])
    for a, v in zip(f["code"]["accounts"], f["code"]["values"]):
        rpc("anvil_setCode", [a, v])
    rpc("evm_setNextBlockTimestamp", [f["targetTime"]])
    print(f"overrides applied: {len(s['slots'])} slots; the next block is {f['targetBlock']} at {f['targetTime']}")


# ---------------------------------------------------------------- run

def run(args):
    if args.dir in ("weth-in", "cbbtc-in") and args.dir[:-3].upper() != PAIR["base_name"].upper():
        raise Fail(f"--dir {args.dir} does not fit the pair {PAIR['name']}")
    if args.dir == "usdc-in":
        zero_for_one, token_a = "true", USDC
    else:
        zero_for_one, token_a = "false", PAIR["base"]
    amount_in = units(args.size_usd, token_a)
    max_loss = units(args.max_loss_usd, token_a)
    me = wallet()
    balance_a = int(call(token_a, "balanceOf(address)(uint256)", args.probe))
    eth = int(rpc("eth_getBalance", [me, "latest"]), 16)
    need_eth = GAS_LIMIT * to_wei(args.max_fee)
    print(f"{args.dir}: {amount_in} raw in (about ${args.size_usd}), max loss {max_loss} raw (${args.max_loss_usd}), "
          f"probe holds {balance_a} raw of token A, {PAIR['base_name']}/USD {base_usd():.2f}")
    if balance_a < max_loss:
        print("warning: the probe holds less of token A than max loss; the shortfall is paid from that balance, "
              "so a run with a larger loss than the balance reverts (and costs nothing)")
    if eth < need_eth:
        raise Fail(f"the wallet holds {eth / 1e18:.6f} ETH, the gas limit at the max fee needs {need_eth / 1e18:.6f}")
    calldata_args = ["run(bool,uint256,uint256)", zero_for_one, str(amount_in), str(max_loss)]
    sel = rpc("eth_getBlockByNumber", ["latest", False])
    print(f"head {int(sel['number'], 16)}, base fee {int(sel['baseFeePerGas'], 16) / 1e9:.3f} gwei, "
          f"max fee {to_wei(args.max_fee) / 1e9:.3f}, tip {to_wei(args.tip) / 1e9:.3f}")

    for attempt in range(args.max_blocks):
        h = head()
        base_fee = int(rpc("eth_getBlockByNumber", ["latest", False])["baseFeePerGas"], 16)
        if base_fee + to_wei(args.tip) > to_wei(args.max_fee):
            # A transaction whose max fee is under the next block's base fee cannot be included: wait, do not raise.
            if attempt % 10 == 0:
                print(f"base fee {base_fee / 1e9:.3f} + tip is above the max fee {args.max_fee}: waiting", flush=True)
            time.sleep(1 if LOCAL else 4)
            if LOCAL:
                raise Fail("base fee above the max fee on the rehearsal node")
            continue
        nonce = int(rpc("eth_getTransactionCount", [me, "latest"]), 16)
        raw = sh(["cast", "mktx", args.probe, *calldata_args, "--rpc-url", RPC, *SIGN, "--gas-limit", str(GAS_LIMIT),
                  "--nonce", str(nonce), *fees(args)])
        tx = keccak_hex(raw)
        target = h + 1
        if args.dry_run:
            print(json.dumps({"target": target, "nonce": nonce, "tx": tx, "raw": raw[:80] + "..."}, indent=1))
            return
        if LOCAL:
            return run_local(raw, tx, args)
        try:
            rpc("eth_sendBundle", [{"txs": [raw], "blockNumber": hex(target)}], url=TITAN_RPC)
        except Fail as e:
            print(f"bundle for {target} not accepted: {e}", file=sys.stderr)
        while head() < target:
            time.sleep(1)
        time.sleep(3)
        r = rpc("eth_getTransactionReceipt", [tx])
        if r:
            print_inclusion(tx, r, attempt)
            return tx
        if attempt % 10 == 0:
            print(f"attempt {attempt}: not in block {target}", flush=True)
    raise Fail("not included within the block limit")


def keccak_hex(raw):
    return sh(["cast", "keccak", raw])


def print_inclusion(tx, r, attempt):
    print(json.dumps({"tx": tx, "block": int(r["blockNumber"], 16), "index": int(r["transactionIndex"], 16),
                      "status": int(r["status"], 16), "gas_used": int(r["gasUsed"], 16),
                      "effective_gas_price": int(r["effectiveGasPrice"], 16), "attempt": attempt}))
    print(f"verify: python3 script/probe/send_flash_probe.py verify {tx}")


def run_local(raw, tx, args):
    """Rehearsal: what a bundle does, on an anvil fork. A transaction that reverts is undone, as if not included."""
    snap = rpc("evm_snapshot", [])
    rpc("evm_setAutomine", [False])
    try:
        sent = rpc("eth_sendRawTransaction", [raw])
        rpc("evm_mine", [])
        r = rpc("eth_getTransactionReceipt", [sent])
    finally:
        rpc("evm_setAutomine", [True])
    if r is None or int(r["status"], 16) != 1:
        rpc("evm_revert", [snap])
        print("the transaction reverts on this state: a bundle holding it would not be included, nothing paid")
        return None
    print_inclusion(sent, r, 0)
    return sent


# ---------------------------------------------------------------- verify

def load_unlock_verifier():
    spec = importlib.util.spec_from_file_location("vup", ROOT / "script" / "probe" / "verify_unlock_probe.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def detect_pair(probe):
    """The pair of a probe from its v3 pool (every FlashProbe has `V3_POOL()`); the selected pair when it cannot say."""
    try:
        pool = call(probe, "V3_POOL()(address)").lower()
    except Fail:
        return
    for name, p in PAIRS.items():
        if p["v3"].lower() == pool:
            global PAIR, V3_POOL
            PAIR, V3_POOL = dict(p, name=name), p["v3"]
            return
    raise Fail(f"the probe's v3 pool {pool} is of no known pair")


def verify(args):
    vu = load_unlock_verifier()
    names = {a: n for n, a in vu.MAKERS}
    names.update(vu.OTHERS)
    for a, m in vu.titan_addresses().items():
        names.setdefault(a, m)
    receipt = rpc("eth_getTransactionReceipt", [args.tx])
    if not receipt:
        raise Fail("no receipt: the transaction is not mined")
    block = rpc("eth_getBlockByNumber", [receipt["blockNumber"], True])
    index = int(receipt["transactionIndex"], 16)
    probe = receipt["to"].lower()
    detect_pair(probe)
    names.update(PAIR.get("names", {}))
    builder = bytes.fromhex(block["extraData"][2:]).decode("utf-8", "replace")
    gas_used, price = int(receipt["gasUsed"], 16), int(receipt["effectiveGasPrice"], 16)
    print(f"block {int(block['number'], 16)}  builder {builder!r}  probe tx at index {index} of "
          f"{len(block['transactions'])}  status {int(receipt['status'], 16)}")
    print(f"gas {gas_used}  price {price / 1e9:.4f} gwei  cost {gas_used * price / 1e18:.6f} ETH")

    updated = {}
    for t in block["transactions"][:index]:
        i = int(t["transactionIndex"], 16)
        to = (t.get("to") or "").lower()
        targets = []
        if to == vu.REGISTRY:
            targets = vu.registry_targets(t["input"])
        elif to in names and t["from"].lower() != probe:
            targets = [to]
        for tg in targets:
            name = names.get(tg.lower(), tg.lower())
            updated.setdefault(name, i)
            print(f"  {i:4d} update  {name:10s} via {'registry' if to == vu.REGISTRY else 'direct'}  {t['hash']}")
    print(f"  ({index} transactions before the probe's; makers updated before it: {len(updated)})")

    flash_topic = keccak_text(FLASH_EVENT)
    path_topics = {keccak_text(sig): layout for sig, layout in PATH_EVENTS.items()}
    transfer_topic = keccak_text("Transfer(address,address,uint256)")
    flash = next((lg for lg in receipt["logs"] if lg["topics"][0] == flash_topic and lg["address"].lower() == probe), None)
    v4_topic = keccak_text("V4Quoted(uint256)")
    try:
        hook = sh(["cast", "call", probe, "poolKey()(address,address,uint24,int24,address)", "--rpc-url", RPC]).split()[-1].lower()
    except Fail:
        hook = (HOOK or "").lower()
    path = next((lg for lg in receipt["logs"] if lg["topics"][0] in path_topics
                 and (not hook or lg["address"].lower() == hook)), None)
    v4_log = next((lg for lg in receipt["logs"] if lg["topics"][0] == v4_topic and lg["address"].lower() == probe), None)
    if not flash:
        raise Fail("no FlashProbed event: the transaction did not complete the round trip")
    d = flash["data"][2:]
    zero_for_one = bool(int(vu.word(d, 0), 16))
    amount_in, quote, first_out, back, shortfall = (int(vu.word(d, i), 16) for i in range(1, 6))
    if path and path_topics[path["topics"][0]] == "venue":
        venue = ("makers", "v3", "v4")[int(path["data"][2:66], 16)]
        print(f"\nPathFilled (the hook): {venue}  v3Quote {int(path['data'][66:130], 16)}  v4Quote {int(path['data'][130:194], 16)}")
    elif path:
        fresh = bool(int(path["data"][2:66], 16))
        print(f"\nPathFilled (the hook): {'makers' if fresh else 'v3'}  v3Quote {int(path['data'][66:130], 16)}")
    else:
        print("\nno PathFilled from the hook in the receipt")
    b_dec, b_name = PAIR["base_dec"], PAIR["base_name"]
    out_dec, a_dec = (b_dec, 6) if zero_for_one else (6, b_dec)
    print(f"direction {'usdc-in' if zero_for_one else b_name.lower() + '-in'}  amount in {amount_in / 10 ** a_dec}"
          f" ({'USDC' if zero_for_one else b_name})")
    print(f"first leg out {first_out / 10 ** out_dec}  v3 quote {quote / 10 ** out_dec}  "
          f"vs the v3 quote {(first_out - quote) / quote * 1e4:+.2f} bps")
    if v4_log:
        v4 = int(v4_log["data"][2:66], 16)
        best = max(quote, v4)
        print(f"hookless v4 quote {v4 / 10 ** out_dec}  vs Uniswap's best of the two "
              f"{(first_out - best) / best * 1e4:+.2f} bps")
    print(f"back on v3 {back / 10 ** a_dec}  round trip loss {shortfall / 10 ** a_dec} "
          f"= {shortfall / amount_in * 1e4:.2f} bps of the amount")
    touched = {}
    for lg in receipt["logs"]:
        if lg["topics"][0] == transfer_topic and len(lg["topics"]) == 3:
            for t in (lg["topics"][1], lg["topics"][2]):
                a = "0x" + t[-40:]
                if a in names:
                    touched[names[a]] = touched.get(names[a], 0) + 1
    print("makers moving tokens in the transaction:", ", ".join(f"{k}" for k in touched) or "none")
    print(f"updates landed before the transaction for {len(updated)} makers: {', '.join(updated) or 'none'}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    def p(name, fn):
        s = sub.add_parser(name)
        s.set_defaults(fn=fn)
        s.add_argument("--pair", choices=list(PAIRS), help="default: PROBE_PAIR, else usdc-weth")
        s.add_argument("--hook", help="default: PROBE_HOOK, else the pair's final hook")
        return s

    def fee_args(s):
        s.add_argument("--tip", default="0.05gwei")
        s.add_argument("--max-fee", default="0.4gwei", help="refuse to send while base fee + tip is above this")

    s = p("deploy", deploy)
    fee_args(s)
    s.add_argument("--broadcast", action="store_true")
    s = p("fund", fund)
    fee_args(s)
    s.add_argument("--probe", required=True)
    s.add_argument("--token", choices=["usdc", "base", "weth", "cbbtc"], required=True,
                   help="base, weth and cbbtc are the pair's non-USDC token")
    s.add_argument("--amount", required=True, help="in whole tokens")
    s.add_argument("--broadcast", action="store_true")
    s = p("buy-base", buy_base)
    fee_args(s)
    s.add_argument("--usdc", help="whole USDC to sell (default: the wallet's balance)")
    s.add_argument("--weth", help="whole WETH to sell too (default: none)")
    s.add_argument("--slippage-bps", type=int, default=100, help="floor under the on-chain quote")
    s.add_argument("--broadcast", action="store_true")
    s = p("sweep", sweep)
    fee_args(s)
    s.add_argument("--probe", required=True)
    s.add_argument("--broadcast", action="store_true")
    s = p("run", run)
    fee_args(s)
    s.add_argument("--probe", required=True)
    s.add_argument("--size-usd", type=float, required=True)
    s.add_argument("--dir", choices=["usdc-in", "base-in", "weth-in", "cbbtc-in"], required=True)
    s.add_argument("--max-loss-usd", type=float, default=2.0)
    s.add_argument("--max-blocks", type=int, default=300)
    s.add_argument("--dry-run", action="store_true")
    s = p("verify", verify)
    s.add_argument("tx")
    s = p("apply-fixture", apply_fixture)
    s.add_argument("--fixture", required=True)
    args = ap.parse_args()
    try:
        select_pair(args)
        args.fn(args)
    except Fail as e:
        sys.exit(str(e))


if __name__ == "__main__":
    main()

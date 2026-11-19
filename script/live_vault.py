#!/usr/bin/env python3
"""The live vault on mainnet: deploy it, put money in, read it, take money out.

  python3 script/live_vault.py deploy --share-cap <shares>     # hook + pool + helper, reusing the live reference
  python3 script/live_vault.py deposit --usdc 20               # wraps the WETH the range needs, deposits both
  python3 script/live_vault.py status
  python3 script/live_vault.py withdraw                        # every share, in kind

Every transaction is signed by the project keystore through Foundry. `LIVE_RPC` points at another
node (an anvil fork for a rehearsal: then `LIVE_UNLOCKED=0xf39F…` signs with that unlocked account),
`LIVE_DIR` at another folder for the addresses.
"""
import argparse
import json
import math
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
LIVE = pathlib.Path(os.environ.get("LIVE_DIR", str(ROOT / "script" / "live")))
VAULT_FILE = LIVE / "vault.json"
RPC = os.environ.get("LIVE_RPC", "https://ethereum-rpc.publicnode.com")
UNLOCKED = os.environ.get("LIVE_UNLOCKED")
ACCOUNT = ["--account", "uhi11-hookathon", "--password-file",
           str(pathlib.Path.home() / ".config" / "uhi11-hookathon" / "keystore.pass")]
SIGNER = ["--from", UNLOCKED, "--unlocked"] if UNLOCKED else ACCOUNT
WETH = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
USDC = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
POOL_MANAGER = "0x000000000004444c5dc75cB358380D2e3dE08A90"
# The reference the live probes measured: nine venues, 3 within 50 bps (script/live/deployment.json).
LIVE_REFERENCE = "0x034e11d2edE32c789AD6BB6Bc325700f67AfD3cb"
MAX = str(2**256 - 1)


def sh(args, env=None):
    r = subprocess.run(args, capture_output=True, text=True, cwd=ROOT, env={**os.environ, **(env or {})})
    if r.returncode != 0:
        raise RuntimeError(f"{' '.join(args[:3])}: {r.stderr.strip()[-2000:]}")
    return r.stdout.strip()


def call(to, sig, *args):
    return sh(["cast", "call", to, sig, *map(str, args), "--rpc-url", RPC])


def num(s):
    return int(s.split()[0])


def send(to, sig, *args, value=None):
    extra = ["--value", value] if value else []
    out = sh(["cast", "send", to, sig, *map(str, args), *extra, "--rpc-url", RPC, *SIGNER, "--json"])
    r = json.loads(out)
    if r.get("status") not in ("0x1", 1, "1"):
        raise RuntimeError(f"{sig} reverted: {r.get('transactionHash')}")
    print(f"{sig.split('(')[0]}: {r['transactionHash']} gas {int(r['gasUsed'], 16)}")
    return r


def me():
    return UNLOCKED or sh(["cast", "wallet", "address", *ACCOUNT])


def vault():
    return json.loads(VAULT_FILE.read_text())


def pool_sqrt_price(hook):
    pool_id = call(hook, "poolId()(bytes32)")
    slot = sh(["cast", "keccak", sh(["cast", "abi-encode", "f(bytes32,uint256)", pool_id, "6"])])
    word = int(call(POOL_MANAGER, "extsload(bytes32)(bytes32)", slot), 16)
    tick = (word >> 160) & 0xFFFFFF
    return word & ((1 << 160) - 1), tick - (1 << 24) if tick >= 1 << 23 else tick


# ---------------------------------------------------------------- commands


def shares_for_usd(usd, half_width=600):
    """The shares a deposit worth `usd` gets in a fresh range of `half_width` ticks, at Uniswap v3's price."""
    v3_sqrt = int(call("0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640",
                       "slot0()(uint160,int24,uint16,uint16,uint16,uint8,bool)").splitlines()[0].split()[0])
    s = v3_sqrt / 2**96
    b = s * 1.0001 ** (half_width / 2)
    return int(usd / 2 * 1e6 * s * b / (b - s))


def deploy(args):
    share_cap = args.share_cap or shares_for_usd(args.cap_usd)
    print(f"share cap: {share_cap} (about {args.cap_usd} USD)" if not args.share_cap else f"share cap: {share_cap}")
    env = {"DEPLOY_MAINNET": "true", "REFERENCE": args.reference, "SHARE_CAP": str(share_cap)}
    signer = ["--unlocked", "--sender", UNLOCKED] if UNLOCKED else [*ACCOUNT, "--sender", me()]
    out = sh(["forge", "script", "script/Deploy.s.sol", "--rpc-url", RPC, "--broadcast", *signer], env=env)
    hook = next(l.split()[-1] for l in out.splitlines() if "CuratedVaultHook:" in l)
    helper_out = sh(["forge", "create", "src/periphery/RebalanceHelper.sol:RebalanceHelper", "--rpc-url", RPC,
                     "--broadcast", *(["--unlocked", "--from", UNLOCKED] if UNLOCKED else ACCOUNT),
                     "--constructor-args", hook])
    helper = next(l.split()[-1] for l in helper_out.splitlines() if l.startswith("Deployed to"))
    d = {"CuratedVaultHook": hook, "RebalanceHelper": helper, "PropAmmReference": args.reference,
         "poolId": call(hook, "poolId()(bytes32)"), "shareCap": share_cap,
         "chainId": int(sh(["cast", "chain-id", "--rpc-url", RPC]))}
    LIVE.mkdir(parents=True, exist_ok=True)
    VAULT_FILE.write_text(json.dumps(d, indent=2) + "\n")
    print(json.dumps(d, indent=2))


def liquidity_for_usdc(hook, usdc_raw):
    """Shares (the liquidity of the range) that `usdc_raw` of currency0 pays for, and the WETH they need."""
    sqrt_price, _ = pool_sqrt_price(hook)
    s = sqrt_price / 2**96
    a = 1.0001 ** (num(call(hook, "tickLower()(int24)")) / 2)
    b = 1.0001 ** (num(call(hook, "tickUpper()(int24)")) / 2)
    liquidity = usdc_raw * s * b / (b - s)
    return int(liquidity), int(liquidity * (s - a))


def deposit(args):
    d = vault()
    hook = d["CuratedVaultHook"]
    usdc_raw = int(args.usdc * 1e6)
    shares, weth_raw = liquidity_for_usdc(hook, usdc_raw)
    shares = int(shares * 0.995)  # rounding in the vault is up; leave it room under the amounts sent
    supply = num(call(hook, "totalSupply()(uint256)"))
    if supply:  # pro rata on what the vault holds, not on the range alone
        total0, total1 = (num(x) for x in call(hook, "totalAssets()(uint256,uint256)").splitlines())
        shares = int(supply * usdc_raw / total0 * 0.995)
        weth_raw = total1 * shares // supply + 1
    print(f"deposit: {shares} shares for up to {args.usdc} USDC and {weth_raw / 1e18:.6f} WETH")
    if args.dry_run:
        return
    weth_held = num(call(WETH, "balanceOf(address)(uint256)", me()))
    if weth_held < weth_raw * 1.01:
        send(WETH, "deposit()", value=str(int(weth_raw * 1.01) - weth_held))  # wraps ETH
    for token in (USDC, WETH):
        if num(call(token, "allowance(address,address)(uint256)", me(), hook)) < 2**200:
            send(token, "approve(address,uint256)", hook, MAX)
    send(hook, "deposit(uint256,uint256,uint256,address)", shares, int(usdc_raw * 1.01), int(weth_raw * 1.01), me())
    status(args)


def status(_):
    d = vault()
    hook = d["CuratedVaultHook"]
    sqrt_price, tick = pool_sqrt_price(hook)
    total0, total1 = (num(x) for x in call(hook, "totalAssets()(uint256,uint256)").splitlines())
    price = 1e12 / ((sqrt_price / 2**96) ** 2) if sqrt_price else 0
    print(json.dumps({
        "hook": hook, "pool_tick": tick, "pool_price_usdc_per_eth": round(price, 2),
        "range": [num(call(hook, "tickLower()(int24)")), num(call(hook, "tickUpper()(int24)"))],
        "usdc": total0 / 1e6, "weth": total1 / 1e18, "value_usdc": round(total0 / 1e6 + total1 / 1e18 * price, 2),
        "shares": num(call(hook, "totalSupply()(uint256)")), "mine": num(call(hook, "balanceOf(address)(uint256)", me())),
        "share_cap": num(call(hook, "shareCap()(uint256)")), "nonce": num(call(hook, "nonce()(uint256)")),
        "curator": call(hook, "curator()(address)"),
    }, indent=2))


def withdraw(args):
    hook = vault()["CuratedVaultHook"]
    shares = num(call(hook, "balanceOf(address)(uint256)", me())) if args.shares is None else args.shares
    send(hook, "withdraw(uint256,uint256,uint256,address)", shares, 0, 0, me())
    status(args)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(required=True)
    p = sub.add_parser("deploy")
    p.add_argument("--reference", default=LIVE_REFERENCE)
    p.add_argument("--share-cap", type=int, help="most shares the vault may hold")
    p.add_argument("--cap-usd", type=float, default=300, help="the cap as a value, when --share-cap is not given")
    p.set_defaults(f=deploy)
    p = sub.add_parser("deposit")
    p.add_argument("--usdc", type=float, required=True, help="USDC to put in; the WETH is what the range needs")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(f=deposit)
    sub.add_parser("status").set_defaults(f=status)
    p = sub.add_parser("withdraw")
    p.add_argument("--shares", type=int, help="default: every share this wallet holds")
    p.set_defaults(f=withdraw)
    args = ap.parse_args()
    try:
        args.f(args)
    except RuntimeError as e:
        sys.exit(str(e))


if __name__ == "__main__":
    main()

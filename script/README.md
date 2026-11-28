# Scripts

## `demo/`

The vault in three scenes on forks of mainnet, printed as text: `./script/demo/run.sh`. See
`demo/README.md`.

## `fetch_fixture.py`

Captures Titan's state overrides for the block being built and writes a fixture for the fork tests.
Python 3 with `requests`; public endpoints only.

```
python3 script/fetch_fixture.py
```

## `scan_mined_state.py`

For each block given, takes every venue's two-sided 1 WETH quote with an `eth_call` at that block
(the state after it, its own number and timestamp) and applies the reference's aggregation. Needs an
archive RPC. `scans/` holds two runs.

```
python3 script/scan_mined_state.py --from 26341801 --to 26349001 --count 60 --out day.json
python3 script/scan_mined_state.py --from 26300351 --to 26301247 --step 8 --out hour.json
```

## `Deploy.s.sol`

Deploys the price reference (five router venues), the vault hook at a mined CREATE2 address, and its
USDC/WETH 0.05% pool on a local fork of mainnet. The pool starts at Uniswap v3's price unless
`INIT_SQRT_PRICE_X96` is set. The script refuses any chain id but 31337, so the fork has to be started
with that id. Anvil's first account is unlocked; no key is involved.

```
anvil --fork-url <archive or full mainnet RPC> --chain-id 31337
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --unlocked \
  --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
```

The sender becomes owner of the hook, and curator unless `CURATOR` is set. The reference has no
owner: its venues and parameters are the ones it is deployed with. The
caps (`DEVIATION_CEILING_BPS`, `SHORTFALL_CEILING_BPS`, …) and the venue list (`VENUES`,
comma-separated) have defaults in the script and environment overrides.

On a plain fork the venues hold the previous block's state and refuse to quote, so a rebalance is
refused with `NoReference` until their state is fresh; deposits, swaps and withdrawals work.

`RECENTER=true` deploys the recentering vault instead: the same hook with `recenter`, reading the
reference through a new `BlockReference` (`BLOCK_REFERENCE` reuses one; a read that may store needs
about 3.8 million gas left with the five default venues, `BLOCK_REFERENCE_MIN_GAS` overrides it). `RECENTER_HALF_WIDTH` sets the
half-width of the ranges it places (default `INIT_HALF_WIDTH`, 600) and `RECENTER_MIN_DRIFT` how far
the reference must move from the range's centre first (default half the half-width). Without
`RECENTER` the deployment is the one above.

## `Deploy.s.sol`, any pair

`runAggregator()` deploys vault 2.1 (reference, block reference, hook, pool) for the pair `PAIR` names:
`USDC_WETH` (default), `WETH_USDT`, `USDC_WBTC`, `USDC_CBBTC` or `CUSTOM`. A preset is the table in `pair()`: base and
quote token, the makers (at the address each answers `quote` and `swap` at), the Uniswap v3 pool the vault is priced
against and falls back to, the hookless v4 pool (or none), the pool that prices one token in WETH (zero when the base is WETH), the dust the first swap
of a block sells to each maker, and the reference's base amount and venue gas. Any of `BASE`, `QUOTE`, `MAKERS`
(comma-separated), `V3_POOL`, `V4_FEE`, `V4_TICK_SPACING`, `ETH_POOL`, `DUST_BASE`, `DUST_QUOTE`, `REFERENCE_BASE_AMOUNT`, `REFERENCE_VENUE_GAS`,
`AGG_TOLERANCE_BPS` (20) and `AGG_QUORUM` (3) replaces its field; `CUSTOM` starts empty. The script checks that each
v3 pool is the factory's (`getPool(token0, token1, fee())`) and that the vault's pool is of the pair.

| `PAIR` | base / quote | makers | v3 pool | hookless v4 pool (fee / tick spacing) | ETH pool |
|--------|--------------|--------|---------|---------------------------------------|----------|
| `USDC_WETH` | WETH / USDC | Goliath, Bebop, El Zorro, Kipseli, Tempest | USDC/WETH 0.05% `0x88e6...5640` | none | none |
| `WETH_USDT` | WETH / USDT | Goliath, Tempest, Stelaxis, Jolt, Fermi | WETH/USDT 0.05% `0x11b8...97F6` | none | none |
| `USDC_WBTC` | WBTC / USDC | Jolt, Stelaxis, Kipseli | WBTC/USDC 0.3% `0x99ac...Bc35` | 3000 / 60 | USDC/WETH 0.05% |
| `USDC_CBBTC` | cbBTC / USDC | Fermi, Kipseli, Metric | cbBTC/USDC 0.3% `0x4548...9E49` | 3000 / 60 | USDC/WETH 0.05% |

The second baseline venue. Each vault is priced against, and falls back to, the better of its Uniswap v3 pool and, when
the preset names one, a hookless Uniswap v4 pool of the same two ERC-20s (`V4_FEE`, `V4_TICK_SPACING`; a tick spacing of 0
is none; a v4 pool of native ETH is out of scope). Both are quoted for the whole input inside the swap, and the fresh path
must beat the larger quote. The script checks that the v4 pool has liquidity in range (StateView `getLiquidity`) and the
hook checks that it is initialised. `PathFilled` names the venue that filled (0 makers, 1 v3, 2 v4) and both quotes, and
the constructor emits `V4BaselineSet`. On 26 Nov 2026 (V4 Quoter against the v3 QuoterV2, same block) `USDC_WETH` has ERC-20 hookless v4 pools with liquidity at
0.05%/10 and 0.02%/4 (0.01%/1 and 0.3%/60 hold next to nothing), and none pays as much as the v3 0.05% pool: 8 bps
less for $100, 120 bps less for $1,000, about 9% less for $10,000, because their liquidity sits in a narrow range (the deep
v4 pools of that pair are native-ETH ones, out of scope). `WETH_USDT` has no hookless ERC-20 v4 pool with liquidity. Both
have no second venue. For `USDC_WBTC` the v4 0.3% pool is within 0 to 30 bps of the v3 one, usually below it; it is a
second venue for the blocks where it is not. For `USDC_CBBTC` it is the pair's depth: 5% to 6% more than the v3 0.3% pool
at $10,000 and far more at $100,000. `V4_TICK_SPACING=0` drops it.

The gate (`EDGE_BPS` times the swap's value in wei against `PREMIUM_GAS` times the gas price) takes the value from the
WETH side of the swap when the base is WETH. For `USDC_WBTC` and `USDC_CBBTC` it converts the swap's USDC amount to
wei at the spot price of the ETH pool (`slot0`), and values a WBTC or cbBTC input at what Uniswap v3 pays for it in USDC.
The hook emits `EthPoolSet` once, in its constructor, with the pool and which token it prices.

Simulate a pair without sending anything (reads the fork URL only):

```
DEPLOY_MAINNET=true PAIR=USDC_WBTC forge script script/Deploy.s.sol --sig "runAggregator()" \
  --fork-url <mainnet RPC> --sender <any address>
```

### Second pair

`script/aggregator_run.py deploy --env PAIR=USDC_CBBTC --libraries <path:Name:address> ...` runs the same
script for another pair and passes `--libraries` to forge for each library already on chain (repeatable);
`deployment` accepts any USDC pair's pool key. The FlashProbe of the pair is deployed by
`send_flash_probe.py deploy --pair usdc-cbbtc --hook <the new hook>` (constructor: hook, v3 pool, v4 fee, v4 tick spacing).

`AggregatorLib` is the same bytecode for every pair, so it is deployed once. `forge script` deploys it with CREATE2
and links it, and skips the deployment when that address already holds code, so a second run of the script finds it.
To name it explicitly, which also keeps the run from depending on the compiler's output being identical, pass it:

```
PAIR=USDC_WBTC forge script script/Deploy.s.sol --sig "runAggregator()" --rpc-url <RPC> ... \
  --libraries src/libraries/AggregatorLib.sol:AggregatorLib:<address of the deployed library>
```

With `--libraries` the simulation lists no `AggregatorLib` transaction (checked with the dry run of `USDC_WBTC` and of
`USDC_CBBTC`: five transactions with the library, four without). `PositionLib`, `RebalanceLib` and `RecenterLib` are
linked the same way, by their own `--libraries` entries.

## `scorecard_capture.py`, `scorecard_run.py`, `scorecard_report.py`

The scorecard of vault 2.1 against the best Uniswap route, after gas, on the state a builder expected for a block.
`scorecard_capture.py` writes Titan's state overrides for the block it is building into `test/fixtures/scorecard/`
(read-only, public endpoints); `scorecard_run.py` runs `test/Scorecard.fork.t.sol` over every fixture not yet in
`rows.jsonl` (forks only, nothing is sent); `scorecard_report.py` turns the rows into the markdown report, with the
definitions of "best Uniswap alternative", "after gas" and the gas price scenarios at the top of its docstring.

```
python3 script/scorecard_capture.py --every 5 --hours 12
python3 script/scorecard_run.py --rpc <mainnet RPC>
python3 script/scorecard_report.py --out scorecard.md
SCORECARD_FIXTURE=test/fixtures/scorecard/titan_<block>.json forge test --match-contract Scorecard -vv   # one fixture by hand
```

## `public_swaps.py`

Public-mempool swaps through the aggregator vault, one at a time, to measure which builders fill them. Each is an
ordinary Universal Router `execute` sent to public nodes, alternating USDC in and WETH in. A swap that lands in a
block without the makers' updates reverts with `NoFreshPrice()` and pays its gas. The log keeps, per swap, the
builder, the makers' updates before it in the block and what it paid against Uniswap v3's price
(`script/live/public_swaps.jsonl`, or `public_swaps_v21.jsonl` with `LIVE_TAG=v21`).

```
python3 script/public_swaps.py run --n 6 --usdc-in 1 --weth-in 0.0006 --max-fee 0.35gwei --max-spend 0.0035
python3 script/public_swaps.py report
```

## `probe/`

Probes that send real transactions, each reading a keystore through `cast` (the key is never read by the script).
Each script's docstring has its arguments.

| Script | What it does |
|--------|--------------|
| `send_poke_probe.py` | One `PokeProbe.poke` through a public mempool, a private Titan transaction or a Titan bundle. |
| `poke_ab.py`, `verify_poke_probe.py` | The A/B of a call that reverts without fresh makers against one that does not, and the decoding of each transaction. |
| `send_unlock_probe.py`, `verify_unlock_probe.py` | The `UnlockProbe`: dust sales inside `PoolManager.unlock`, and what came before it in its block. |
| `send_flash_probe.py` | The `FlashProbe`, for any pair (`--pair usdc-weth` by default, `usdc-cbbtc`; `--hook` or `PROBE_HOOK`): a round trip of $1,000 to $10,000 through a vault 2.1 hook inside one `unlock`, as a Titan bundle that reverts unless the makers fill (the first leg must pay more than the better of Uniswap v3 and the hookless v4 pool) and the loss is bounded. The way back is sold on the better of the two. `verify <tx>` reads the pair from the probe. |
| `live_probe.py` | The first probe: whether the reference forms inside a real transaction, sent through Titan and the public mempool alternately. |

### USDC/cbBTC on mainnet

`script/probe/cbbtc_mainnet.sh <step>` is the sequence for the second pair, one command per step (read it before running
a step: each sends transactions): `deploy` (the USDC_CBBTC stack, `LIVE_TAG=cbbtc`, the four libraries already on chain,
waits for a base fee of at most 0.1 gwei), `probe`, `buy` (`send_flash_probe.py buy-base`: the wallet's USDC and 0.0014
WETH for cbBTC on Uniswap v3 through SwapRouter02, best pool by an on-chain quote, a 100 bp floor under it, two approvals
and one `multicall`), `fund` (0.00007 cbBTC), `run` ($1,000 cbBTC in, `--max-loss-usd 3.5`, max fee 0.2 gwei, a Titan
bundle), `verify <tx>`, `sweep`. Rehearsed on one anvil fork with the wallet's balances (0.0050 ETH, 2.37 USDC, 0.0014
WETH): 14.64M gas in all, 0.00146 ETH at 0.1 gwei, 0.0018 ETH at the tips the steps pay. The setup steps were run on a
fork of the head and their state diffs replayed on a fork of the fixture's parent block, because Titan's overrides need
the block number and the parent state to be the real ones.

## `Swap.s.sol`

A swap through the Universal Router on a pool of the vaults; the Swap page does the same from a wallet.

## `curator.py`

A reference curator for one vault. It keeps the range centred on the market: Binance's mid off-chain,
held to the makers' reference by the vault on-chain. When the pool leaves the middle half of the range
or the range's centre drifts more than 100 bps from the market, it signs (EIP-712, through `cast wallet
sign`) a range around the market with the inventory swap that fits it, checks the signature against
the vault's own `hashIntent` and curator, and hands it to the keeper. Every decision is logged with
the numbers it was taken on.

```
python3 script/curator.py --vault <hook> --rpc-url <node> --once --dry-run      # decide, print
python3 script/curator.py --vault <hook> --rpc-url <node> --keeper http://127.0.0.1:8787 --via wake
python3 script/test_curator.py                                                  # the policy's tests
```

## `live_vault.py`

The live vault: `deploy` (the hook, its pool and the helper, reusing the reference the live probes
measured, with a share cap worth about 300 USD by default), `deposit --usdc <amount>` (wraps the WETH the
range needs), `status`, `withdraw`. Signs with the project keystore; `LIVE_RPC`, `LIVE_UNLOCKED` and
`LIVE_DIR` rehearse it on an anvil fork.

## `aggregator_run.py`

The mainnet run of the aggregator vaults, after `runAggregator()`: `deployment` reads the addresses
from the broadcast file, `approve` and `deposit` are ordinary transactions, `recenter` and `swap` go to
Titan's builder as a bundle, block after block, until included (a bundle with a reverting transaction is
left out of the block and costs nothing), and `verify` decodes the swap. Everything is signed through
`--keystore` and `--password-file`; the key is never read.

```
python3 script/aggregator_run.py deploy --env RECENTER_HALF_WIDTH=300 --env RECENTER_MIN_DRIFT=0 \
    --env RECENTER_POOL_BOUND=300                      # simulates; add --broadcast to send
python3 script/aggregator_run.py deployment            # writes script/live/aggregator.json
python3 script/aggregator_run.py info                  # pool, vault, wallet, is a recentre due
python3 script/aggregator_run.py approve               # the missing approvals
python3 script/aggregator_run.py deposit --usdc 2.8 --weth 0.0045
python3 script/aggregator_run.py recenter              # bundle [Universal Router swap, recenter()]; --wake wallet: [wakeAndRead, recenter()]
python3 script/aggregator_run.py swap --weth-in 0.001  # a swap bundle on its own
python3 script/aggregator_run.py verify <swap tx>
```

`recenter` bundles the Universal Router swap first, whose own wake forms the reading `recenter()` then takes: one wake
instead of two, and its swap is the test swap (`verify` that transaction). `--wake wallet` sends `wakeAndRead` instead.
`--dry-run` prints the signed transactions
without sending. `LIVE_RPC`, `LIVE_CHAIN_ID` and `LIVE_DIR` point it at an anvil fork, where `--route
local --mine` hands the transactions to the node.

`test/AggregatorLive.fork.t.sol` runs the same sequence on a fork at the block Titan built on
`test/fixtures/titan_26478532.json`, and logs the gas of each step.

`runAggregator()` deploys its own `PropAmmReference` (Goliath, Bebop, El Zorro, Kipseli, Tempest; quorum 3;
`AGG_TOLERANCE_BPS`, default 20) unless `REFERENCE` names one; the live vault keeps its reference. A woken
reading needs every venue of the reference to fill the dust sale, so the venues are the ones that do.
Fees: tip 0.05 gwei for the public transactions, 0.15 gwei for the bundles, max fee 0.45 gwei.

## Mainnet order

`LIVE_TAG=v21` points `aggregator_run.py` and `public_swaps.py` at vault 2.1. Vault 2's files
(`script/live/aggregator.json`, `public_swaps.jsonl`, `broadcast/`) are then left alone: 2.1 writes
`script/live/aggregator_v21.json`, `public_swaps_v21.jsonl`, `aggregator_run_v21.log` and forge's records in
`broadcast-v21/`. The deploy reuses the live `PropAmmReference` and `BlockReference`; `Deploy.s.sol` does not deploy
a new block reference when `BLOCK_REFERENCE` is set. `LIVE_TAG=final` keeps the final hook's files apart in the same way
(`aggregator_final.json`, `public_swaps_final.jsonl`, `aggregator_run_final.log`, `broadcast-final/`), and its deploy
creates a new `PropAmmReference` and `BlockReference`.

The gate is `notional * EDGE_BPS / 1e4 >= PREMIUM_GAS * tx.gasprice`, with `PREMIUM_GAS` 1,300,000. The production
value is `EDGE_BPS=4` (the default), which the final hook uses. The first vault 2.1 deployment used `EDGE_BPS=10000`,
so that swaps of one dollar would try the makers:

| EDGE_BPS | smallest swap that tries the makers at 0.2 gwei | at 0.35 gwei | at 0.5 gwei |
|----------|------|------|------|
| 4 (production) | 0.65 ETH | 1.14 ETH | 1.63 ETH |
| 500 | 0.0052 ETH (~$8.6) | 0.0091 ETH (~$15) | 0.013 ETH (~$22) |
| 10000 | 0.00026 ETH (~$0.43) | 0.00046 ETH (~$0.75) | 0.00065 ETH (~$1.08) |

With 500, a swap of one dollar does not try the makers at 0.2 to 0.5 gwei (fork: 303k gas, straight to v3).
`PREMIUM_GAS` stays at its default; `REFERENCE_VENUE_GAS` is 200,000 for `USDC_WETH` (the heaviest maker quote measured is 148k) and `SWAP_GAS_RESERVE` defaults to `minReadGas + 1,600,000` = 3,831,746.

1. Read the wallet (read only): `export LIVE_TAG=final` and `cast balance <wallet> --rpc-url <RPC>`.

2. Deploy. It waits for a base fee under `--max-base-fee`, polling every 12 s, then broadcasts. The final hook:

       export LIVE_TAG=final
       python3 script/aggregator_run.py deploy --broadcast --max-base-fee 0.1gwei --tip 0.02gwei --max-fee 0.2gwei \
         2>&1 | tee -a script/live/aggregator_run_final.log

   Gas 14.57M in five transactions of block 26,501,767 (`AggregatorLib` 4.51M, `PropAmmReference` 1.78M,
   `BlockReference` 2.50M, the hook 5.67M, `initializePool` 0.11M), 0.0014 ETH at 0.096 gwei; forge's estimate of
   19.8M is a limit. It printed `v3Config` with `edgeBps` 4, `premiumGas` 1300000 and `swapGasReserve` 3831746.

   The first vault 2.1 hook:

       export LIVE_TAG=v21
       python3 script/aggregator_run.py deploy --broadcast --max-base-fee 0.3gwei --tip 0.05gwei --max-fee 0.4gwei \
         --env EDGE_BPS=10000 2>&1 | tee -a script/live/aggregator_run_v21.log

   Gas 9.72M (`AggregatorLib` 3.97M, the hook 5.64M, `initializePool` 0.11M; forge's estimate of 13.4M is a limit).
   It writes `aggregator_v21.json` and prints `v3Config` (`edgeBps` 10000, `premiumGas` 1300000, `swapGasReserve`
   5805555, `v3Pool` 0x88e6...5640). If the script died after broadcasting, `python3 script/aggregator_run.py
   deployment` rebuilds the file from `broadcast-v21/`.

3. Read back: `python3 script/aggregator_run.py deployment` and `info` (free; `info` says whether a recentre is due).

4. Approvals (the vault's two; the rest are skipped when present):

       python3 script/aggregator_run.py approve --max-fee 0.35gwei 2>&1 | tee -a script/live/aggregator_run_v21.log

5. Deposit:

       python3 script/aggregator_run.py deposit --usdc 1.5 --weth 0.0009 --max-fee 0.35gwei 2>&1 | tee -a script/live/aggregator_run_v21.log

6. Recentre only if `info` says it is due: `python3 script/aggregator_run.py recenter --route titan --max-fee 0.35gwei`.

7. Swaps, public mempool, Universal Router, gas limit from `eth_estimateGas`, alternating USDC in and WETH in:

       python3 script/public_swaps.py run --n 6 --usdc-in 1 --weth-in 0.0006 --max-fee 0.35gwei --max-spend 0.0035 \
         2>&1 | tee -a script/live/aggregator_run_v21.log

   The limit is the node's estimate (about 6.43M, it carries the gas reserve; only gas used is paid), and the balance
   check needs limit times max fee in the wallet at send time. Gas used per swap, measured on the fork: gate skipped
   (v3 only) 0.30M; makers tried and stale, then v3: 0.91M; makers fresh and filling: 1.88M. `--max-spend` stops
   the run once it has spent that much ETH. Each swap is logged in `public_swaps_v21.jsonl` with the estimate, the
   gas used, `path` (makers, v3 or v4), `v3_quote` and `vs_v3_quote_bps`.

8. Verify each swap:

       python3 script/aggregator_run.py verify <tx hash> 2>&1 | tee -a script/live/aggregator_run_v21.log

   It reports the builder, the makers' updates placed before the transaction, the `PathFilled` path, the v3 quote
   for the whole input, the output against it, and the hookless Uniswap pool for comparison.

Rehearsal on an anvil fork, with no keystore:

    anvil --fork-url <RPC> --port 8546 --block-base-fee-per-gas 250000000
    export LIVE_RPC=http://127.0.0.1:8546 LIVE_TAG=final LIVE_PRIVATE_KEY=<an anvil key> \
           LIVE_DIR=<scratch dir>/live LIVE_BROADCAST_DIR=<scratch dir>/bc
    python3 script/aggregator_run.py deploy --broadcast --max-base-fee 5gwei

With `LIVE_RPC` set no other node is read or written, and `LIVE_PRIVATE_KEY` replaces the keystore.

The logs under `script/live/` and `script/probe/` are raw: tracebacks and failed attempts are left in them.

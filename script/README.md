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

## `Deploy.s.sol`, the aggregator vault for any pair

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

### A second pair over a library that is already deployed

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

The first mainnet run of the aggregator vault, after `runAggregator()`: `deployment` reads the addresses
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

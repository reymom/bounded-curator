# Bounded Curator

A Uniswap v4 hook for curated liquidity whose bounds are checked against the price proprietary AMMs
quote in the block being built. UHI11 Hookathon, project HK-UHI11-1277.

## What is here

- `src/CuratedVaultHook.sol`: the hook, which is also the vault of its one pool. Deposits of both
  tokens mint shares of a single concentrated position that only the hook can own; withdrawals burn
  shares for the pro rata position and idle balances, in kind. A curator signs EIP-712 intents and
  anyone can submit one through `rebalance` or `tryRebalance`. An intent names the new range, how it
  is held to the price reference, an optional swap of part of the inventory, a deadline and a nonce.
  `tryRebalance` records a refusal as an event (once per intent and block) instead of reverting,
  when the refusal says something about the block: no reference, a range or a pool price off it,
  a swap nobody quoted or filled. An intent that is expired, names an invalid range, swaps more
  than the vault has, or comes after the block's rebalances are used up reverts on both paths.
  - Idle balances: the vault keeps its own account of the tokens it holds outside the position
    (what deposits paid towards them, collected fees, what a rebalance left over or swapped for)
    and prices and pays shares from that account, not from its token balances. Tokens sent to the
    vault are in its balance and in nobody's shares; nothing takes them in, because a function
    that did would let anyone set the price of a share. A vault whose only shares are the 1,000
    locked ones starts over on the next deposit.
  - Permissions: `beforeInitialize` (one pool, initialised by the hook) and `beforeAddLiquidity` (the
    hook is the only liquidity provider). No swap callbacks, no remove-liquidity callback, no
    return deltas.
  - The reference is read only inside a rebalance. Swaps and withdrawals never depend on it.
  - No reference in the block means the rebalance is refused and the position stays where it is.
  - The range: its centre within a bound of the reference mid (`Centre`), or the reference inside it
    with a margin at both ends (`Inside`).
  - The pool's own price: no rebalance executes while it is further from the reference than the
    deployment allows, whatever range the intent asks for. A range around a pushed price is traded
    against where it stands; a range clear of it is one-sided and is bought through on the way
    back. Whoever submits the intent can trade the pool to the reference first. The price is read
    after the reference has called its venues and again after a swap's venue was called, and held
    to the same bound each time: a venue that trades the pool within the bound changes nothing,
    one that pushes it out gets the intent refused (`PoolOffReference`, `PoolPriceMoved`).
  - That bound (`poolDeviationCeilingBps`) cannot be deployed above the pool's fee, nor above
    `insideMarginBps`. A price pushed further than the fee from the reference can be traded back
    at a profit through liquidity a rebalance places at the pushed price, and the more the
    rebalance concentrates the more it pays: on the test vault (5 bps fee, range narrowed twelve
    times) a push of 10 bps paid, and 5 bps or less always lost. With a 5 bps pool the bound is at
    most 5 bps, so an intent often needs the pool traded to the reference in the same transaction:
    `RebalanceHelper` below does that.
  - The inventory swap: after removing liquidity the hook sells the signed amount to the venue
    behind the reference that quotes that exact size best, by calling the venue directly. If that
    venue reverts, delivers short or leaves the pool's price out of bounds, its fill is undone
    and the next best is tried, up to three. Each must deliver its own quote less the shortfall
    the curator signed, measured on the vault's own balances, and no floor may sit further below
    the reference mid than the deployment allows. The pool's price is never the benchmark and the
    vault never swaps against its own pool. When no venue fills, the whole rebalance is undone.
  - Fixed at deployment, above any signature: minimum range width, rebalances per block, the least
    time between two rebalances, the distance bounds for the range and for the pool's price, the
    largest shortfall a curator may sign for, the largest distance of a swap's floor below the
    reference mid, how many venues must quote a swap's size, and the reference itself with its
    venues and parameters.
  - Not fixed: the curator. The owner of the vault names a new one (`proposeCurator`) and it
    takes over (`appointCurator`, callable by anyone) once the deployment's `curatorDelay` has
    passed, two days in the tests and the script. Until then the old curator signs and depositors
    can withdraw. A curator, whoever names it, signs within the bounds above and cannot widen them.
- `src/libraries/RebalanceLib.sol`: the checks of an intent, the floor arithmetic, and the venue
  swaps with their balance and pool-price checks.
- `src/libraries/PositionLib.sol`: what the vault does inside the PoolManager's lock (deposit,
  withdrawal, the removal and the re-adding of a rebalance, fee collection), the account of the
  idle balances, and the position arithmetic (the principal of a position by the pool's own
  `SqrtPriceMath`, the liquidity two balances buy without reverting for any range or price).
  Both are external libraries the hook calls by delegatecall, which keeps the hook under the
  contract size limit.
- `src/libraries/ReferencePrice.sol`: the reference mid (quote per base, raw units, 1e18 scale) as a
  pool `sqrtPriceX96` in either token order, and the distance between two pool prices in basis points.
- `src/PropAmmReference.sol`: the price reference. It asks each configured venue for a two-sided quote
  through the `quote(tokenIn, tokenOut, amountIn)` entrypoint the venues of LambdaClass's PropAMMRouter
  share, takes the median of the venues' mids, discards venues further than `maxDeviationBps` from it,
  and repeats that around the median of those left until none is discarded. It requires `minVenues`
  survivors, and returns their median, the best bid, the best ask and the number of venues used.
  `bestQuote` and `tryReadWithQuote` add the three best quotes for an exact size among the
  surviving venues. Venue calls are gas-capped and a venue that reverts or answers nonsense is dropped.
  The venues, the quorum, the tolerance and the gas cap are constructor arguments. The contract has
  no owner and no function that changes them: another venue set is another reference, and a vault
  for it is another vault.
- `src/periphery/RebalanceHelper.sol`: for whoever submits an intent while the pool rests a few
  basis points off the reference, where arbitrage no longer pays and the vault does not yet
  rebalance. In one transaction it reads the reference, swaps on the pool through the PoolManager
  with a price limit derived from it (the reference itself, or a chosen number of basis points
  from it on the pool's side) and an input capped by the caller, then calls `rebalance`. The
  caller pays for the trade and keeps what it buys. The helper has no role in the vault: the vault
  reads the reference and the pool again and applies every check, and a refusal reverts the trade
  with it. The price limit lies between the pool's price and the reference, so the helper cannot
  trade the pool away from the reference.
- `script/demo/`: the vault in three scenes on forks of mainnet, printed as text (see "Demo" below).
- `script/Deploy.s.sol`: deploys reference, hook and pool on a local fork (see `script/README.md`).
- `script/scan_mined_state.py`: which venues quote on mined blocks and whether the reference forms,
  by plain `eth_call`; results of two scans in `script/scans/`.
- `script/fetch_fixture.py`: captures the state the venues quote on. Their prices only exist in the
  block being built; Titan's builder serves them as state overrides (`titan_getPammVenues`). The script
  merges them and writes a fixture for the fork tests.
- `test/fixtures/titan_26431093.json`: one captured fixture (target block 26,431,093).

Tests:

- `test/CuratedVaultHook.t.sol`: the hook on a local PoolManager with a mock reference: deposits and
  withdrawals (tokens sent to the vault before the first deposit, or onto a supply of dust, or
  through the pool as fees; a deposit whose liquidity does not fit a signed 128-bit number), the
  bound, signatures (replay, deadline, wrong signer, chain and contract binding, ERC-1271), the
  delayed replacement of the curator, the caps, ranges hundreds of thousands of ticks wide, a
  missing reference, a pushed pool price (every range is refused, the push-widen-return trade
  loses, a push inside the bound around a narrowing loses, a price at the edge of the new
  range), reentrancy.
- `test/CuratedVaultHook.swap.t.sol`: the inventory swap with a mock venue: the floor arithmetic, a
  fill at the quote, under-delivery, a lying return value, the ceiling on the curator's tolerance,
  a venue or a reference that moves the pool's price during a quote or a fill (within the bound:
  executed; beyond it: refused), the `Inside` bound mode, the refusal record.
- `test/CuratedVaultHook.reference.t.sol`: the hook over a real `PropAmmReference` and mock venues:
  the vault's owner with a curator of their own cannot move the reference; a venue the reference
  drops and that trades the pool on every call does not stop a rebalance; a best quoter that
  never fills, or fills short, is passed over for the next; no venue filling is a refusal; a
  fallback quoting far below the reference is not tried.
- `test/CuratedVaultHook.fuzz.t.sol` and `test/CuratedVaultHook.invariant.t.sol`: share accounting
  under random deposits, donations, swaps, rebalances and withdrawals; a deposit of any size up to
  2^256 reverts or pays for its shares; the position arithmetic over every range, price and
  amount; every depositor can always exit; the idle account equals the vault's balance less
  exactly what was sent to it; no rebalance lowers the vault's value at the reference mid by more
  than the deployment's ceiling on what it swapped.
- `test/CuratedVaultHook.fork.t.sol`: the hook on a mainnet fork (the deployed PoolManager, a new
  USDC/WETH pool) with the reference reading five venues: an intent on the reference executes, one
  40 bps off is refused, a pushed pool price refuses every intent until it is traded back, and
  without the venues' state the rebalance is refused while swaps and withdrawals work. With a
  swap: it fills at the best venue at the quote, the curator's tolerance is clamped by the
  ceiling, and a venue that quotes best and under-delivers is passed over for a real one.
- `test/RebalanceHelper.t.sol`: the helper on a local PoolManager: a pool 8 bps off either side (a
  plain rebalance is refused, the helper's executes), a trade that stops inside the bound, the
  caller's caps, and the vault's checks through it: an intent around a pushed price, a target that
  leaves the pool pushed, a cap too small, a moved or missing reference, signature, deadline,
  nonce and rate limit all refuse as they do without it, and the trade is undone. Fuzzed: the
  price limit is never further from the reference than asked, and a call either reverts with the
  vault's refusal and changes nothing or leaves the pool within the vault's bound and no further
  from the reference than it was.
- `test/RebalanceHelper.fork.t.sol`: the same on the mainnet fork, where the helper and the vault
  both read the five venues in one transaction: the pool 8 bps off, with and without an inventory
  swap; a pushed pool; a block without quotes.
- `test/Deploy.fork.t.sol`: the deployment script on the fork.
- `test/MinedState.fork.t.sol`: the reference and the hook on mined mainnet state, nothing
  overridden (see "Mined state" below): two blocks where the reference forms and a swapping
  rebalance executes against a real venue, one where it does not, the place of two router swaps
  inside their blocks, and two blocks either side of 29 October 2026, 20:24 UTC.
- `test/ReferencePrice.t.sol`: the price conversion, known values and fuzz.
- `test/PropAmmReference.t.sol`: the reference with mock venues (outliers, half the venues quoting
  together, quorum, reverting and misbehaving venues, nothing to reconfigure).
- `test/PropAmmReference.fork.t.sol`: the reference against the nine router venues on a mainnet fork,
  with the fixture's overrides applied and without them.

## Mined state

The Titan fixture is the state a builder was preparing for the next block. `test/MinedState.fork.t.sol`
and `script/scan_mined_state.py` use mined blocks instead: a fork (or an `eth_call`) at block N reads
the state after all of N's transactions with N's own number and timestamp, which is what a
transaction at the bottom of block N would have read. One test replays a block up to the
transaction of LambdaClass's router instead, and reads at that position.

What was measured (`script/scans/`, nine venues, tolerance 50 bps, quorum 3):

| Sample | Blocks | Some venue quotes | Two or more | Reference forms |
|---|---|---|---|---|
| 4-5 Nov 2026, 60 blocks sampled uniformly | 60 | 30 | 15 | 5 |
| 29 Oct 2026 19:00-20:24 UTC, every 8th block | 53 | 25 | 10 | 2 |
| 29 Oct 2026 20:24-22:00 UTC, every 8th block | 60 | 2 | 2 | 0 |

- At the bottom of a mined block the reference forms rarely: in 5 of 60 ordinary blocks. Most
  venues' updates are not in a given block, or no longer stand at its end.
- At the place of a router swap inside a block (three replayed, all with three venues updated
  above the swap): three venues quote in block 26,345,301, two in 26,345,457, one in 26,348,672.
- Where it forms, everything works on real state: the venues quote to a contract they have never
  seen, and the hook rebalances and swaps against them (at the end of blocks 26,348,262 and
  26,300,679, and at the router's place in 26,345,301).
- After 20:24 UTC on 29 October no venue quotes in any sampled block from 20:34 on. The venues fail
  with the same stale-update errors as in an ordinary block without updates, so one block alone does
  not show makers leaving; the count over the hour does.
- Not measured here: which updates a builder would land ahead of the hook's own transaction. Mined
  history holds the updates that landed for the transactions that were there. The next section
  measures it live.

## Live on mainnet

Probes deployed from the project's wallet ask the nine venues for two-sided quotes inside real
transactions (`script/live_probe.py`; every row in `script/live/probes.jsonl`).

| Transaction | Sent | Reference formed |
|---|---|---|
| reads the venues | 20 (10 through Titan's RPC, 10 public) | 1 |
| reads through LambdaClass's router (`quoteVenueV1`) | 12 | 0 |
| a Titan bundle: a router quote, then the read | 5 | 0 |
| the read as a Titan bundle offered every block, kept only if it forms | 80 blocks | 3, after 57, 22 and 1 blocks |
| sells 0.00005 WETH to each venue, then reads (`src/probe/WakeProbe.sol`) | 4 included | 3: every Titan-built block, 7 venues fresh; none in the one Quasar built |

A maker can have its quote land in every block, or only when a taker in the block trades against
its pool, and then the latest quote is placed just before that taker (Titan's maker documentation).
A transaction that only reads is no taker. One that sells a little to each maker first is, and the
makers' prices are there for the rest of it. `RebalanceHelper.wakeAndRebalance` does that ahead of a
rebalance: the sales are the keeper's, at the makers' own prices (the 23 probe sales sold 0.00115 WETH
for 2.076 USDC, 1,805.5 per WETH, against reference mids of 1,805.1 to 1,806.4), and a sale that fails
or delivers short is skipped and undone. So far it holds in Titan's blocks only, about half of all
blocks on 19 November (relayscan.io), and on a small sample.

## Demo

```
./script/demo/run.sh
```

prints three scenes with the numbers of the run: an intent on the reference executing with its
inventory sold to the best-quoting maker at or above the floor; a pushed pool price that the
reference does not follow, the intents refused and the pool traded back; and the hour of 29 October
2026 in which the makers stopped quoting, on mined state. Nothing is broadcast. What it needs and
the cache it fills are in `script/demo/README.md`.

## Keeper

`keeper/` is a Rust service that holds a curator's signed intents and submits each one, block after
block, until it executes: the curator signs once and the waiting for a block with a reference is the
keeper's. It takes intents over HTTP, checks the EIP-712 signature against the vault's curator, and
sends one single-transaction bundle per block to Titan's builder, which leaves a transaction that
would revert out of the block, so a refused attempt costs nothing. It decodes the vault's refusals
to tell an intent that can still execute from one that cannot, and can submit through
`RebalanceHelper` when an intent asks for the pool to be traded back first. It has run against a
vault deployed by `script/Deploy.s.sol` on a local fork and has not sent a transaction to mainnet.
See `keeper/README.md`.

```
cd keeper && cargo test
```

## Run

```
git submodule update --init --recursive
forge test                                  # everything
forge test --no-match-contract Fork         # unit tests only, no network
forge test --match-contract Fork -vv        # fork tests, with the quotes and gas they log
forge build --sizes                         # the hook is 18.7 kB of the 24.6 kB limit, the libraries 10.0 and 7.3 kB
```

The fixture's fork tests pin block 26,431,092 and need an archive RPC until Foundry has cached that block.
The default is a public endpoint that rate-limits: a first run can fail with HTTP 429, and running it
again completes, because every run adds to the cache. `MAINNET_RPC_URL` sets another endpoint.
`test/MinedState.fork.t.sol` pins six more blocks and replays two of them transaction by transaction,
which took four or five runs to cache from the public endpoint.

To capture a new fixture (Python 3 with `requests`):

```
python3 script/fetch_fixture.py
```

and point `FIXTURE` in the two fork test files at the new one. The tests that pin this
fixture's numbers will need the new ones.

## Credits

- The venue interface (`src/interfaces/IPropAMM.sol`) takes its signatures from LambdaClass's
  [propamm-router-contracts](https://github.com/lambdaclass/propamm-router-contracts) (MIT),
  `src/interfaces/IPropAMM.sol` at commit `eb8adc7` (`quote` and `swap`). The override recipe the
  fixture script follows is the one in that repository's README.
- Uniswap [v4-core](https://github.com/Uniswap/v4-core) at `59d3ecf` and
  [v4-periphery](https://github.com/Uniswap/v4-periphery) at `3779387`: `BaseHook`, `HookMiner`,
  `LiquidityAmounts` and the core libraries, used as dependencies.
- OpenZeppelin Contracts 5.0.2 (the copy v4-core vendors): `ERC20`, `EIP712`, `SignatureChecker`,
  `SafeERC20`, `Math`.

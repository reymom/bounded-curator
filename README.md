# Bounded Curator

A Uniswap v4 hook for curated liquidity whose bounds are checked against the price proprietary AMMs
quote in the block being built. UHI11 Hookathon, project HK-UHI11-1277.

## What is here

- `src/CuratedVaultHook.sol`: the hook, which is also the vault of its one pool. Deposits of both
  tokens mint shares of a single concentrated position that only the hook can own; withdrawals burn
  shares for the pro rata position and idle balances, in kind. A curator signs EIP-712 intents and
  anyone can submit one through `rebalance` or `tryRebalance`. An intent names the new range, how it
  is held to the price reference, an optional swap of part of the inventory, a deadline and a nonce.
  `tryRebalance` records a refusal as an event (once per intent and block) instead of reverting.
  - Permissions: `beforeInitialize` (one pool, initialised by the hook) and `beforeAddLiquidity` (the
    hook is the only liquidity provider). No swap callbacks, no remove-liquidity callback, no
    return deltas.
  - The reference is read only inside a rebalance. Swaps and withdrawals never depend on it.
  - No reference in the block means the rebalance is refused and the position stays where it is.
  - The range: its centre within a bound of the reference mid (`Centre`), or the reference inside it
    with a margin at both ends (`Inside`). Liquidity is not placed around a pool price that is off
    the reference.
  - The inventory swap: after removing liquidity the hook sells the signed amount to the venue
    behind the reference that quotes that exact size best, by calling the venue directly. The fill
    must be at least that quote less the shortfall the curator signed, measured on the vault's own
    balances. The pool's price is never the benchmark and the vault never swaps against its own
    pool. A swap that fails or falls short undoes the whole rebalance.
  - Fixed at deployment, above any signature: minimum range width, rebalances per block, the
    distance bounds for the range and for the pool's price, the largest shortfall a curator may
    sign for, the largest distance of a swap's floor below the reference mid, and how many venues
    must quote a swap's size.
- `src/libraries/RebalanceLib.sol`: the checks of an intent, the floor arithmetic and the venue swap
  with its balance check. An external library the hook calls by delegatecall, which keeps the hook
  under the contract size limit.
- `src/libraries/ReferencePrice.sol`: the reference mid (quote per base, raw units, 1e18 scale) as a
  pool `sqrtPriceX96` in either token order, and the distance between two pool prices in basis points.
- `src/PropAmmReference.sol`: the price reference. It asks each configured venue for a two-sided quote
  through the `quote(tokenIn, tokenOut, amountIn)` entrypoint the venues of LambdaClass's PropAMMRouter
  share, takes the median of the venues' mids, discards venues further than `maxDeviationBps` from it,
  requires `minVenues` survivors, and returns the mid, the best bid, the best ask and the number of
  venues used. `bestQuote` and `tryReadWithQuote` add the best quote for an exact size among the
  surviving venues. Venue calls are gas-capped and a venue that reverts or answers nonsense is dropped.
- `script/Deploy.s.sol`: deploys reference, hook and pool on a local fork (see `script/README.md`).
- `script/fetch_fixture.py`: captures the state the venues quote on. Their prices only exist in the
  block being built; Titan's builder serves them as state overrides (`titan_getPammVenues`). The script
  merges them and writes a fixture for the fork tests.
- `test/fixtures/titan_26431093.json`: one captured fixture (target block 26,431,093).

Tests:

- `test/CuratedVaultHook.t.sol`: the hook on a local PoolManager with a mock reference: deposits and
  withdrawals, the bound, signatures (replay, deadline, wrong signer, chain and contract binding,
  ERC-1271), the caps, a missing reference, a pushed pool price, reentrancy.
- `test/CuratedVaultHook.swap.t.sol`: the inventory swap with a mock venue: the floor arithmetic, a
  fill at the quote, under-delivery, a lying return value, the ceiling on the curator's tolerance,
  the `Inside` bound mode, the refusal record.
- `test/CuratedVaultHook.fuzz.t.sol` and `test/CuratedVaultHook.invariant.t.sol`: share accounting
  under random deposits, swaps, rebalances and withdrawals; every depositor can always exit; no
  rebalance lowers the vault's value at the reference mid by more than the deployment's ceiling on
  what it swapped.
- `test/CuratedVaultHook.fork.t.sol`: the hook on a mainnet fork (the deployed PoolManager, a new
  USDC/WETH pool) with the reference reading five venues: an intent on the reference executes, one
  40 bps off is refused, a pushed pool price does not move the bound, and without the venues' state
  the rebalance is refused while swaps and withdrawals work. With a swap: it fills at the best
  venue at the quote, the curator's tolerance is clamped by the ceiling, and a venue that
  under-delivers makes the rebalance refuse.
- `test/Deploy.fork.t.sol`: the deployment script on the fork.
- `test/ReferencePrice.t.sol`: the price conversion, known values and fuzz.
- `test/PropAmmReference.t.sol`: the reference with mock venues (outliers, quorum, reverting and
  misbehaving venues).
- `test/PropAmmReference.fork.t.sol`: the reference against the nine router venues on a mainnet fork,
  with the fixture's overrides applied and without them.

## Run

```
git submodule update --init --recursive
forge test                                  # everything
forge test --no-match-contract Fork         # unit tests only, no network
forge test --match-contract Fork -vv        # fork tests, with the quotes and gas they log
forge build --sizes                         # the hook is 22.2 kB of the 24.6 kB limit, the library 8.8 kB
```

The fork tests pin block 26,431,092 and need an archive RPC until Foundry has cached that block.
The default is a public endpoint that rate-limits: a first run can fail with HTTP 429, and running it
again completes, because every run adds to the cache. `MAINNET_RPC_URL` sets another endpoint.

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

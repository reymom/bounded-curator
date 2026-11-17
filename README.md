# Bounded Curator

A Uniswap v4 hook for curated liquidity whose bounds are checked against the price proprietary AMMs
quote in the block being built. UHI11 Hookathon, project HK-UHI11-1277.

## What is here

- `src/CuratedVaultHook.sol`: the hook, which is also the vault of its one pool. Deposits of both
  tokens mint shares of a single concentrated position that only the hook can own; withdrawals burn
  shares for the pro rata position and idle balances, in kind. A curator signs EIP-712 intents
  (target ticks, largest distance from the reference, deadline, nonce) and anyone can submit one
  through `rebalance` or `tryRebalance`. The hook checks the signature, reads the price reference,
  converts its mid to the pool's price, and moves the position only if the new range is centred within
  the bound. `tryRebalance` records a refusal as an event instead of reverting.
  - Permissions: `beforeInitialize` (one pool, initialised by the hook) and `beforeAddLiquidity` (the
    hook is the only liquidity provider). No swap callbacks, no remove-liquidity callback, no
    return deltas.
  - The reference is read only inside a rebalance. Swaps and withdrawals never depend on it.
  - No reference in the block means the rebalance is refused and the position stays where it is.
  - Fixed at deployment, above any signature: minimum range width, rebalances per block, the largest
    distance between a range's centre and the reference, and the largest distance between the pool's
    own price and the reference at which liquidity may be placed around the pool's price.
- `src/libraries/ReferencePrice.sol`: the reference mid (quote per base, raw units, 1e18 scale) as a
  pool `sqrtPriceX96` in either token order, and the distance between two pool prices in basis points.
- `src/PropAmmReference.sol`: the price reference. It asks each configured venue for a two-sided quote
  through the `quote(tokenIn, tokenOut, amountIn)` entrypoint the venues of LambdaClass's PropAMMRouter
  share, takes the median of the venues' mids, discards venues further than `maxDeviationBps` from it,
  requires `minVenues` survivors, and returns the mid, the best bid, the best ask and the number of
  venues used. Venue calls are gas-capped and a venue that reverts or answers nonsense is dropped.
- `script/fetch_fixture.py`: captures the state the venues quote on. Their prices only exist in the
  block being built; Titan's builder serves them as state overrides (`titan_getPammVenues`). The script
  merges them and writes a fixture for the fork tests.
- `test/fixtures/titan_26431093.json`: one captured fixture (target block 26,431,093).

Tests:

- `test/CuratedVaultHook.t.sol`: the hook on a local PoolManager with a mock reference: deposits and
  withdrawals, the bound, signatures (replay, deadline, wrong signer, chain and contract binding,
  ERC-1271), the caps, a missing reference, a pushed pool price, reentrancy.
- `test/CuratedVaultHook.fuzz.t.sol` and `test/CuratedVaultHook.invariant.t.sol`: share accounting
  under random deposits, swaps, rebalances and withdrawals; every depositor can always exit.
- `test/CuratedVaultHook.fork.t.sol`: the hook on a mainnet fork (the deployed PoolManager, a new
  USDC/WETH pool) with the reference reading five venues: an intent on the reference executes, one
  40 bps off is refused, a pushed pool price does not move the bound, and without the venues' state
  the rebalance is refused while swaps and withdrawals work.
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
forge build --sizes                         # the hook is 22.2 kB of the 24.6 kB limit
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

- The venue interface (`src/interfaces/IPropAMM.sol`) is the `quote` signature of LambdaClass's
  [propamm-router-contracts](https://github.com/lambdaclass/propamm-router-contracts) (MIT),
  `src/interfaces/IPropAMM.sol` at commit `eb8adc7`. The override recipe the fixture script follows is
  the one in that repository's README.
- Uniswap [v4-core](https://github.com/Uniswap/v4-core) at `59d3ecf` and
  [v4-periphery](https://github.com/Uniswap/v4-periphery) at `3779387`: `BaseHook`, `HookMiner`,
  `LiquidityAmounts` and the core libraries, used as dependencies.
- OpenZeppelin Contracts 5.0.2 (the copy v4-core vendors): `ERC20`, `EIP712`, `SignatureChecker`,
  `SafeERC20`.

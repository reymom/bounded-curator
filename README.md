# Bounded Curator

A Uniswap v4 hook for curated liquidity whose bounds are checked against the price proprietary AMMs
quote in the block being built. UHI11 Hookathon, project HK-UHI11-1277.

## What is here

- `src/PropAmmReference.sol`: the price reference. It asks each configured venue for a two-sided quote
  through the `quote(tokenIn, tokenOut, amountIn)` entrypoint the venues of LambdaClass's PropAMMRouter
  share, takes the median of the venues' mids, discards venues further than `maxDeviationBps` from it,
  requires `minVenues` survivors, and returns the mid, the best bid, the best ask and the number of
  venues used. Venue calls are gas-capped and a venue that reverts or answers nonsense is dropped.
- `script/fetch_fixture.py`: captures the state the venues quote on. Their prices only exist in the
  block being built; Titan's builder serves them as state overrides (`titan_getPammVenues`). The script
  merges them and writes a fixture for the fork tests.
- `test/fixtures/titan_26431093.json`: one captured fixture (target block 26,431,093).
- `test/PropAmmReference.t.sol`: unit tests with mock venues (outliers, quorum, reverting and
  misbehaving venues).
- `test/PropAmmReference.fork.t.sol`: the reference against the nine router venues on a mainnet fork,
  with the fixture's overrides applied and without them.

The hook itself is not here yet. `v4-core` and `v4-periphery` are installed for it.

## Run

```
git submodule update --init --recursive
forge test                                  # everything
forge test --no-match-contract Fork         # unit tests only, no network
forge test --match-contract Fork -vv        # fork tests, with the quotes and gas they log
```

The fork tests pin block 26,431,092 and need an archive RPC until Foundry has cached that block.
The default is a public endpoint that rate-limits: a first run can fail with HTTP 429, and running it
again completes, because every run adds to the cache. `MAINNET_RPC_URL` sets another endpoint.

To capture a new fixture (Python 3 with `requests`):

```
python3 script/fetch_fixture.py
```

and point `FIXTURE` in `test/PropAmmReference.fork.t.sol` at the new file. The test that pins this
fixture's numbers will need the new ones.

## Credits

- The venue interface (`src/interfaces/IPropAMM.sol`) is the `quote` signature of LambdaClass's
  [propamm-router-contracts](https://github.com/lambdaclass/propamm-router-contracts) (MIT),
  `src/interfaces/IPropAMM.sol` at commit `eb8adc7`. The override recipe the fixture script follows is
  the one in that repository's README.
- Uniswap [v4-core](https://github.com/Uniswap/v4-core) at `59d3ecf` and
  [v4-periphery](https://github.com/Uniswap/v4-periphery) at `3779387`.

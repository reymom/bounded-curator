# Demo

The vault in three scenes, printed as text, on forks of mainnet. Nothing is broadcast and no key is
involved: every scene runs inside `forge script`'s own EVM.

```
./script/demo/run.sh          # all three scenes
./script/demo/run.sh 2        # one scene: 1, 2 or 3
```

Needs Foundry, `git` and a POSIX shell. The script initialises the submodules if they are missing.
It is the same as `forge script script/demo/Demo.s.sol --tc Demo` (with `SCENE=2` for one scene),
with forge's own lines removed from the output.

## The scenes

1. **The honest curator.** On the state Titan's builder was preparing for block 26,431,093 (the
   committed fixture, `test/fixtures/titan_26431093.json`): the reference and the vault are
   deployed, a depositor pays in, the five makers' quotes and the reference are read, the curator
   signs an intent around the reference that also sells 5 WETH, and the vault sells it to the maker
   quoting that size best, at or above the floor. The fill is printed against the mid.
2. **The push.** Same block and vault. A swap of 40,000 USDC pushes the pool's price 1.3%; the
   reference, read again, has not moved. An intent around the pushed price is refused
   (`RangeOffReference`), and so is one around the reference while the pool is pushed
   (`PoolOffReference`). A keeper then trades the pool back and submits the second intent in one
   transaction, through `RebalanceHelper`, and keeps what the push lost.
3. **The Binance hour.** Mined state of 29 October 2026, nothing overridden. At block 26,300,679
   (20:06:11 UTC) five of nine makers quote, the reference forms and a rebalance with a swap
   executes. At block 26,300,871 (20:44:35 UTC, twenty minutes after a Binance hot wallet was
   drained) no maker quotes: there is no reference, every rebalance is refused, the pool still
   trades and the depositor withdraws everything in kind. A fork holds one block, so the vault of
   the second half is the same deployment made again on that block, with its pool at the price of
   Uniswap v3's pool.

Every number printed is computed in the run: quotes come from the venues' contracts, fills from the
vault's `InventorySwapped` event, prices from the PoolManager.

## The cache

The scenes pin blocks 26,431,092, 26,300,679 and 26,300,871 and need an archive RPC until Foundry
has cached them (`~/.foundry/cache/rpc/mainnet/`). The default endpoint in `foundry.toml` is public
and rate-limits: with a cold cache a run can stop on HTTP 429. Each run adds to the cache, so
`run.sh` simply tries again, up to six times (`DEMO_ATTEMPTS`); a cold start takes a few minutes
and a warm one about half a minute. `MAINNET_RPC_URL` sets another endpoint. Running the fork tests
once (`forge test --match-contract Fork`) warms the same blocks.

## Files

- `Demo.s.sol`: the scenes. They reuse the fork tests' setup (`test/utils/`), with what happens
  printed instead of asserted; the assertions that remain make the script fail if a scene does not
  go as told.
- `Fmt.sol`: numbers as text.
- `run.sh`: runs the script, retries on a cold cache, prints only the scenes.

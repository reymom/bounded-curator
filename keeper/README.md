# Keeper

A service that holds a curator's signed rebalance intents for one `CuratedVaultHook` and submits
each, block after block, until it executes. The curator signs once and hands the intent over; the
waiting is the keeper's.

A rebalance needs the price reference, and the reference exists only in blocks where enough makers
have written quotes. A free-retry bundle at Titan's builder waited 57, 22 and 1 blocks for it
(`script/live/probes.jsonl`). The keeper does that retrying: one bundle per block with the single
rebalance transaction, which the builder leaves out of any block where it would revert. A failed
attempt costs nothing.

The keeper has no role in the vault. It is one of the "anyone" that can submit a signed intent, and
the vault applies every check it has to what the keeper sends.

## Run

```
cd keeper
cp keeper.example.toml keeper.toml      # then set rpc_url, chain_id, vault, the keystore paths
cargo run --release -- --config keeper.toml
```

It starts only if the node is on the configured chain, the vault has its pool, and the helper (when
one is configured) is bound to that vault. Intents are kept in a JSON-lines file; after a restart
the pending ones are picked up where they were.

Logs go to stderr. `RUST_LOG=keeper=debug` shows every attempt.

## Configuration

A TOML file, with every key overridable as `KEEPER_<KEY>` in the environment. The environment
alone is enough. `keeper.example.toml` lists every key.

| Key | Default | |
|---|---|---|
| `rpc_url` | required | The node the keeper reads from |
| `chain_id` | required | Checked against the node |
| `vault` | required | The `CuratedVaultHook` |
| `helper` | none | Its `RebalanceHelper` |
| `route` | `titan` | `titan`, `public` or `direct`, see below |
| `titan_url` | `https://rpc.titanbuilder.xyz` | Where bundles go |
| `keystore` | required | Foundry keystore file of the keeper's key |
| `password_file` | required | File holding the keystore's password |
| `priority_fee_gwei` | 0.3 | Priority fee per gas |
| `max_fee_gwei` | 1.0 | Max fee per gas; nothing is sent while the base fee is above it |
| `gas_limit` | 3,000,000 | Of a plain `rebalance` or `tryRebalance` |
| `gas_limit_trade_back` | 3,000,000 | Of `tradeBackAndRebalance` |
| `gas_limit_wake` | 4,500,000 | Of `wakeAndRebalance` |
| `gas_limit_wake_trade_back` | 5,000,000 | Of `wakeTradeBackAndRebalance` |
| `poll_interval_ms` | 2,000 | How often to look for a new block |
| `store` | `keeper-intents.jsonl` | The intents file |
| `listen` | `127.0.0.1:8787` | The API's address |
| `public_retry_blocks` | 5 | `public` route: blocks between two attempts of an intent |
| `helper_max_amount0_in`, `helper_max_amount1_in` | 0 | Most the keeper pays in one helper trade |
| `wake_venues` | seven mainnet makers | Whom a wake sells to; `[]` for no wakes |
| `wake_sell_base` | true | Sell the reference's base token (WETH), or its quote token |
| `wake_amount` | 50000000000000 | Sold to each maker: 0.00005 WETH |
| `wake_min_amount_out` | 85000 | Least accepted for it: 0.085 USDC, a floor of 1,700 USDC per WETH |

The key is read from the keystore at start and held in memory by the signer. The keeper does not
log, print or write the key or the password, and a failed decryption reports only the keystore's
path.

## API

`POST /intents` takes the vault's `RebalanceIntent` with its Solidity field names, the curator's
signature and the vault's address:

```json
{
  "vault": "0x6410e8aec04fa6148a1f4d774d9e14437e076800",
  "intent": {
    "tickLower": 200970, "tickUpper": 201570, "boundMode": 0, "maxDeviationBps": 30,
    "swapZeroForOne": false, "swapAmountIn": "0", "maxShortfallBps": 0,
    "deadline": 1794877859, "nonce": "0"
  },
  "signature": "0x…65 bytes",
  "via": { "kind": "tradeBack", "targetDeviationBps": 0, "maxAmount1In": "50000000000000000000" }
}
```

`boundMode` is 0 for `Centre` and 1 for `Inside`. 256-bit numbers are decimal or `0x` strings.
`via` says which call carries the intent; without it, a plain `rebalance`. See below.

The intent is accepted (201, with its record) when all of these hold, and refused (400, with
`{"error": …}`) otherwise:

- the vault is the one this keeper serves;
- the EIP-712 digest computed here equals the vault's own `hashIntent` of the same fields;
- the signature is the vault's current curator's: recovered as OpenZeppelin's `ECDSA` does (65
  bytes, `v` of 27 or 28, low `s`), or accepted by the curator's `isValidSignature` when the
  curator is a contract;
- the nonce is not below the vault's (a later nonce is held until the vault reaches it);
- the deadline is after the latest block's timestamp.

The digest is the intent's identity: the `hash` of the record, the path of its status, and the
`intentHash` of the vault's events. Handing the same intent in again returns the record already
held (200).

`GET /intents/{hash}` returns the record:

```json
{
  "hash": "0x1e8d…cd9a",
  "status": {
    "state": "executed", "txHash": "0x…", "block": 26431107, "byKeeper": true,
    "gasUsed": 645618, "effectiveGasPrice": 432000000, "wokenMask": null
  },
  "attempts": 58,
  "gasUsed": 645618,
  "gasCostWei": "278906976000000",
  "lastTargetBlock": 26431107,
  "waitingOn": null,
  "txHashes": [],
  "receivedAt": 1795094182, "receivedBlock": 26431103,
  "vault": "0x…", "intent": { … }, "signature": "0x…", "via": { "kind": "rebalance" }
}
```

`status.state` is one of:

- `pending`: held and offered every block. `waitingOn` says why it has not executed, as far as the
  keeper can tell: the vault's refusal when the transaction is simulated on the latest mined state
  (`NoReference`, `PoolOffReference`, …). The builder's state for the next block is not the mined
  one, so on the Titan route this is a hint and the bundle is sent regardless.
- `executed`: a transaction emitted the vault's `Rebalanced` for this intent. `byKeeper` is false
  when it was somebody else's transaction. `gasUsed` and `effectiveGasPrice` (wei per gas) are the
  executing transaction's, from its receipt; `wokenMask` is the helper's `Woken` mask when it went
  through a wake, bit i set when the sale to the i-th venue filled.
- `refused`: `reason` holds a refusal that no later block changes.
- `expired`: the latest block's timestamp reached the deadline.

The record's own `gasUsed` and `gasCostWei` add up every mined transaction of the keeper for the
intent: the executing one, and on the `public` route the refused ones before it.

`GET /intents` lists every record in the order received; `?status=pending` (or `executed`,
`refused`, `expired`) filters. `GET /health` reports the keeper's address, the vault, the route,
the configured wake, the number of pending intents and the loop's last pass.

`GET /stats` sums the store up (here, the fork test's run):

```json
{
  "total": 6, "pending": 0, "executed": 5, "executedByKeeper": 5, "refused": 1, "expired": 0,
  "medianBlocksWaited": 1, "p90BlocksWaited": 3, "maxBlocksWaited": 3,
  "attempts": 7, "gasUsed": 5642975, "gasCostWei": "1805656314592500", "gasCostEth": "0.0018056563145925"
}
```

Blocks waited run from the head at which an intent was accepted to the block it executed in, over
the executed intents (nearest-rank percentiles, `null` while none has executed). The gas figures
cover the keeper's own mined transactions; what the helper's trades and sales moved is not in them.

There is no authentication. An intent is only accepted with the curator's signature, and the most
a helper trade can spend is capped in the configuration, not by the request. The default address is
loopback; put it behind whatever the deployment uses before exposing it.

## What ends an intent

Each pass, for each pending intent:

1. If one of the keeper's transactions for it was mined with the vault's `Rebalanced` event:
   `executed`.
2. If the vault's nonce is past the intent's: `executed` by another transaction when the vault's
   logs since the intent arrived hold its `Rebalanced`, otherwise `refused` (`InvalidNonce`: the
   curator invalidated it, or another intent with the same nonce executed).
3. If the latest block's timestamp has reached the deadline: `expired`.
4. Otherwise the transaction is simulated and the vault's custom error decoded:

| Simulation says | Then |
|---|---|
| `InvalidSignature`, `InvalidRange`, `RangeTooNarrow` | `refused`: in the signed intent or immutable, no block changes it |
| `InvalidNonce` with the vault ahead | a block arrived during the pass: nothing now, and rule 1 or 2 settles it on the next pass |
| `Expired` | `expired` |
| `InvalidNonce` with the vault behind, `SwapExceedsInventory` | wait, send nothing: a deposit or an earlier intent changes it, the next block's quotes do not |
| `NoReference`, `RangeOffReference`, `PoolOffReference`, `NoSwapQuote`, `QuoteOffReference`, `SwapBelowFloor`, `SwapFailed`, `PoolPriceMoved`, `RateLimited`, anything undecoded | depends on the block: attempt, by the route's rule |
| executes | attempt |

These rules are `src/machine.rs` and `src/refusal.rs`, with no I/O in them.

## Routes

**`titan`** (default). Per block, per pending intent: sign the transaction with the keeper's current
account nonce, send `eth_sendBundle` with `txs: [raw]` and `blockNumber: head + 1` to Titan's RPC,
and after the block look for the receipt. The transaction is not listed in `revertingTxHashes`, so
a block in which the vault would refuse it does not include the bundle. Titan's RPC returns no
transaction hash; the keeper uses keccak256 of the raw transaction. The same signed transaction is
offered to every block until the keeper's account nonce changes. Several pending intents share the
account nonce, so one of them lands per block, which is also the vault's limit in the repo's
deployment.

**`public`**, for comparison. The same intent as a `tryRebalance` transaction through the node's
mempool. A refusal the vault finds after reading the reference is mined, recorded as the vault's
`Refused` event and pays gas, which is why this route spaces attempts `public_retry_blocks` apart,
sends one transaction at a time, and sends nothing a simulation shows reverting. Off unless
`route = "public"`.

**`direct`**, for a local anvil. `eth_sendRawTransaction` of a plain `rebalance`, only when a
simulation on the pending block executes. The configuration refuses this route on any chain id but
31337, and so does the sending function itself. Anvil has no bundles; this route exists for the
integration test.

## How an intent is sent: `via`

Each intent carries the call that takes it to the vault:

| `via.kind` | Transaction |
|---|---|
| `rebalance` (default) | `vault.rebalance(intent, signature)` |
| `tradeBack` | `helper.tradeBackAndRebalance(intent, signature, targetDeviationBps, maxAmount0In, maxAmount1In)` |
| `wake` | `helper.wakeAndRebalance(intent, signature, wake)` |
| `wakeTradeBack` | `helper.wakeTradeBackAndRebalance(intent, signature, wake, targetDeviationBps, maxAmount0In, maxAmount1In)` |

The kinds are the variants of `Via` in `src/intent.rs`, and `Chain::call_data` in `src/chain.rs`
builds the call for each. Another helper function is one more variant and one more arm there; the
retry rules, the routes and the store do not look inside. A kind this build does not know is
refused at the door.

### The trade back

The vault refuses a rebalance while its pool's price is further from the reference than the
deployment allows (5 bps in the repo's deployment), and a pool rests a few basis points off more
often than not. An intent handed in with `tradeBack` is sent as
`RebalanceHelper.tradeBackAndRebalance` instead: one transaction that trades the pool to within
`targetDeviationBps` of the reference and rebalances. When the pool is already that close the
helper trades nothing.

The keeper pays for that trade from its own balance and keeps what it buys, so:

- the keeper's address must hold the tokens and have approved the helper for them;
- `helper_max_amount0_in` and `helper_max_amount1_in` cap what one trade may take. The request's
  `maxAmount0In` and `maxAmount1In` can lower them and cannot raise them. With both caps at zero
  the keeper refuses `tradeBack` intents.

### The wake

A maker's quote lands in a block only ahead of a transaction that trades against that maker. A
transaction that only reads the makers mostly finds nothing: measured on mainnet on 19 November
2026, the reference formed for 1 read-only transaction in 20, and in 3 of 3 Titan-built blocks for
a transaction that first sold a little to each maker. `wake` and `wakeTradeBack` send the intent
through the helper's functions that make those sales first.

The keeper pays for the sales, so the wake is its configuration: `wake_venues`, `wake_sell_base`,
`wake_amount` and `wake_min_amount_out`. A request may narrow it and never widen it:

```json
"via": { "kind": "wake", "venues": ["0x7704…5FDE", "0x4367…f551"], "amount": "25000000000000", "minAmountOut": "45000" }
```

- `venues`: some of the configured ones, in the order to sell to them. Others are refused.
- `amount`: at most the configured one.
- `minAmountOut`: at least the configured price for the amount sold (`wake_min_amount_out` scaled
  to `amount`, rounded up). Left out, it is that.
- The side sold is not the request's to choose.

`wakeTradeBack` takes the same fields and the trade back's. The keeper's address must hold the
token sold and have approved the helper for it. A sale that fails is skipped by the helper; when
the vault refuses, the whole transaction reverts and the sales with it.

`wake_min_amount_out` is the keeper's protection against a maker filling far off the market. The
default floor of 1,700 USDC per WETH is a placeholder: set it a few percent under the market before
a run, and move it when the market moves.

A wake cannot be simulated. The quotes it brings exist only in the builder's block, so on mined
state the helper call reverts with `NoReference` almost always. On the Titan route the keeper sends
it every block regardless, until the deadline, and stops only on what no block changes (signature,
spent nonce, range). On the `public` and `direct` routes a helper call is sent only when it
simulates, which for a wake means rarely: wakes belong on the Titan route.

## Tests

```
cargo test                                               # no network
cargo test --test anvil_fork -- --ignored --nocapture    # needs anvil, forge and an archive RPC
```

- `tests/eip712.rs`: the type hash, two struct hashes, the domain separator and two digests against
  values computed with `cast` on a vault deployed by `script/Deploy.s.sol`, a signature against
  `cast wallet sign`, and what `recover` refuses. `test/KeeperVectors.t.sol` asserts the same
  struct hashes and the digest's construction in Solidity.
- `tests/data/anvil1.keystore.json` is the keystore of Anvil's first account, whose private key is public
  and well known; the keeper's signer tests and `tests/anvil_fork.rs` use it, and it holds no funds that matter.
- `src/refusal.rs`, `src/machine.rs`, `src/config.rs`, `src/store.rs`, `src/signer.rs`: error
  decoding against `cast sig` selectors, the retry rules route by route, the environment
  overrides, a restart of the store, a Foundry keystore.
- `src/wake.rs`, `src/stats.rs`, `tests/calls.rs`: the narrowing rule, the percentiles and cost
  sums, and for each `via` kind the target, selector, decoded arguments and gas limit of the
  transaction it becomes.
- `tests/anvil_fork.rs` starts anvil on the fixture's fork block, runs `script/Deploy.s.sol` with
  the pool 8 bps off the makers' price, deploys the helper, deposits, replays Titan's state
  overrides, and runs the keeper:
  1. `direct` route. A plain intent waits on `NoReference` while the chain's clock is before the
     makers' block, then on `PoolOffReference`. A second intent sent `via` `tradeBack` executes in one
     transaction. The first is then refused for its spent nonce.
  2. The keeper is stopped with an intent pending and started again on the same file; the intent
     executes.
  3. `titan` route against a stand-in for the builder's RPC that first drops bundles and then
     mines them on anvil. One bundle per block, each for the next block, the same single
     transaction, no `revertingTxHashes`; the intent is `executed` in the block its last bundle
     targeted.
  4. A `wake` and a `wakeTradeBack` intent through the same route, with the default seven venues.
     On this fork the makers' quotes are fresh without the sales, so this tests the call path and
     not the effect: the right function and gas limit, the helper's `Woken` mask in the record,
     the keeper's WETH down by the amount times the sales that filled, the gas and price of the
     receipt in the record, and `/stats` over the whole run.

  The fork endpoint is `MAINNET_RPC_URL`, or the public default of `foundry.toml`, which
  rate-limits; what anvil fetched is cached under `~/.foundry/cache` when it stops, so a second
  run is quicker. No transaction leaves the machine: anvil only reads from the endpoint.

## Not there yet

The keeper has never sent a transaction to mainnet. Before it does:

- A vault and its helper deployed on mainnet, their addresses in the configuration, and the
  keeper's address funded with ETH for gas. For wakes and trade backs it also has to hold the
  tokens it sells and have approved the helper for them; the keeper does neither by itself.
- `wake_min_amount_out` set from the market. The default is a placeholder.
- The Titan route was exercised against a stand-in. The request has the shape `script/live_probe.py`
  used live (`txs`, `blockNumber`), but this code has not talked to Titan's RPC.
- The gas limits and the fees are fixed in the configuration, per kind of call. On the fork test a
  plain rebalance used 645,618 gas, a trade back with a rebalance 1,025,284, a wake of seven
  venues (five filled) with a rebalance 1,534,226, and the wake with both 1,792,309, with five
  venues behind the reference. A limit has to cover the sales and the reference's reads, twice with a
  trade back, and the fee has to win a place in the builder's block.
- The wake has run on a fork where the quotes were fresh anyway. That the keeper's own wake
  transaction brings the makers' quotes into a Titan block is measured for the probe contract, not
  for this code.
- Only Titan's blocks can include the bundle. Other builders need their own endpoints and their
  own check of how they treat a reverting bundle.
- A bundle that was not included gives no reason. `waitingOn` comes from a simulation on mined
  state, which is not the state the builder had.
- The keeper's balances for helper trades and sales are not checked or reported. `/stats` counts
  gas; what a trade back or the sales moved is in the helper's `TradedBack` event and the token
  transfers.
- No authentication, rate limit or cancellation on the API. A curator cancels on chain, with
  `invalidateNonce`, and the keeper then marks the intent refused.
- One vault per process, one key, one node. If the node lags or lies, so does the keeper.

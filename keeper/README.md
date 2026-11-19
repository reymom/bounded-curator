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
| `gas_limit` | 3,000,000 | Of every transaction |
| `poll_interval_ms` | 2,000 | How often to look for a new block |
| `store` | `keeper-intents.jsonl` | The intents file |
| `listen` | `127.0.0.1:8787` | The API's address |
| `public_retry_blocks` | 5 | `public` route: blocks between two attempts of an intent |
| `helper_max_amount0_in`, `helper_max_amount1_in` | 0 | Most the keeper pays in one helper trade |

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
  "status": { "state": "executed", "txHash": "0x…", "block": 26431107, "byKeeper": true },
  "attempts": 58,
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
  when it was somebody else's transaction.
- `refused`: `reason` holds a refusal that no later block changes.
- `expired`: the latest block's timestamp reached the deadline.

`GET /intents` lists every record in the order received; `?status=pending` (or `executed`,
`refused`, `expired`) filters. `GET /health` reports the keeper's address, the vault, the route,
the number of pending intents and the loop's last pass.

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

## Tests

```
cargo test                                               # no network
cargo test --test anvil_fork -- --ignored --nocapture    # needs anvil, forge and an archive RPC
```

- `tests/eip712.rs`: the type hash, two struct hashes, the domain separator and two digests against
  values computed with `cast` on a vault deployed by `script/Deploy.s.sol`, a signature against
  `cast wallet sign`, and what `recover` refuses. `test/KeeperVectors.t.sol` asserts the same
  struct hashes and the digest's construction in Solidity.
- `src/refusal.rs`, `src/machine.rs`, `src/config.rs`, `src/store.rs`, `src/signer.rs`: error
  decoding against `cast sig` selectors, the retry rules route by route, the environment
  overrides, a restart of the store, a Foundry keystore.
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

  The fork endpoint is `MAINNET_RPC_URL`, or the public default of `foundry.toml`, which
  rate-limits; what anvil fetched is cached under `~/.foundry/cache` when it stops, so a second
  run is quicker. No transaction leaves the machine: anvil only reads from the endpoint.

## Not there yet

The keeper has never sent a transaction to mainnet. Before it does:

- A vault and its helper deployed on mainnet, their addresses in the configuration, and the
  keeper's address funded with ETH for gas.
- The Titan route was exercised against a stand-in. The request has the shape `script/live_probe.py`
  used live (`txs`, `blockNumber`), but this code has not talked to Titan's RPC.
- `gas_limit` and the fees are fixed in the configuration. On the fork test a plain rebalance
  used 645,618 gas and a trade back with a rebalance 1,025,284, with five venues behind the
  reference; the limit has to cover the reference's reads, twice with the helper, and the fee has
  to win a place in the builder's block.
- Only Titan's blocks can include the bundle. Other builders need their own endpoints and their
  own check of how they treat a reverting bundle.
- A bundle that was not included gives no reason. `waitingOn` comes from a simulation on mined
  state, which is not the state the builder had.
- The keeper's balances for helper trades are not checked or reported, and what a trade cost is
  only in the helper's `TradedBack` event.
- No authentication, rate limit or cancellation on the API. A curator cancels on chain, with
  `invalidateNonce`, and the keeper then marks the intent refused.
- One vault per process, one key, one node. If the node lags or lies, so does the keeper.

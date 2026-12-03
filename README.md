# Bounded Curator

![Replay of mainnet block 26,502,249, built by Titan: the updates of four makers at positions 66 to 69, the swap of 5.88 WETH at position 70, 9,974.97 USDC with the hook against 9,966.66 from Uniswap's v3 0.05% pool, +8.35 bps](docs/media/replay.gif)

Bounded Curator is a Uniswap v4 pool whose hook is also its vault, and the hook curates each swap between the propAMM makers of Ethereum and Uniswap. In `beforeSwap` it quotes Uniswap (v3 and, for the pairs that have one, a hookless v4 pool) and takes the better quote as the baseline. If a gas gate passes, it sells dust to each maker so that a cooperating builder places the makers' price updates directly before the swap, reads the fresh prices and fills through the best maker. If that does not beat the baseline, the attempt is undone and the swap gets Uniswap's price, so a swap's output is at least Uniswap's quote taken inside the same transaction, before gas. Uniswap could not reach these makers before because a maker's price exists on-chain only when a block builder places the maker's quote update in front of a transaction that trades with that maker, and the hook's own dust sale is that trade. Uniswap's aggregator hooks cover many venues but not propAMMs, for exactly this reason: a hook that only reads a maker in a block where nobody has traded with it finds a refusal. An ordinary swap through Uniswap's own Universal Router, with standard calldata and the gas estimate of the wallet, gets the makers' fresh price in blocks built by Titan, Quasar and BuilderNet, and Uniswap's own price everywhere else.

The project started inside the cohort's theme, active management and curation. Vault 1 was a curated vault: a curator moved the LPs' position with signed intents, and only within a bound of the makers' price read in the same block. On mainnet aggregators sent it swaps at a price older than the makers', and its LPs ended behind Uniswap v3 (History has the numbers). So the curator moved from the position to the swap: the hook curates each swap between the makers and Uniswap, bounded below by Uniswap's quote, and its own liquidity is still a vault, a position that only recenters to the makers' same-block price and whose depositors receive 1 bp of what the makers pay. The final hook's vault holds no deposits on mainnet, so its swaps fill through the makers or through Uniswap.

UHI11 Hookathon, project HK-UHI11-1277.

## Results

- Final hook, mainnet, block [26,502,249](https://etherscan.io/block/26502249): a swap of 5.8803 WETH (about $10,000) paid 9,974.996 USDC against 9,966.677 from Uniswap's best pool at the parent block, +8.35 bps, about $8.32 ([`0xac633a64…9085eb`](https://etherscan.io/tx/0xac633a64552aec02fc3983e7d23ac15861d6f1d339a88a21b8fa7f16c89085eb)). It was a Titan bundle, not a public-mempool swap.
- USDC/cbBTC pool, mainnet, block [26,516,735](https://etherscan.io/block/26516735): a swap of 0.01685828 cbBTC (about $1,000) paid 1,000.674 USDC against 996.673 from Uniswap's best pool, +40.15 bps, about $4.00 ([`0x1c398e40…285209`](https://etherscan.io/tx/0x1c398e40ef621fd93d9466cebe92f4e0a1df1160bf8d932f445ec6f521285209)). Also a Titan bundle, offered in about 920 blocks before one included it.
- Fork scorecard, not mainnet receipts: measured on a fork, 788 states that Titan expected over eight days (25 Nov to 3 Dec), the hook against the best Uniswap alternative chosen after gas. The median after gas at the base fee, USDC in / WETH in, is +4.40, +4.30 bps at $10,000 (the hook pays more in 82%, 81% of the states) and +10.90, +10.85 bps at $50,000 (94%, 92%); with the production gate, the mean gain is about $4.7 per $10,000 swap and $53 per $50,000 swap. <!-- numbers: scorecard -->
- Public mempool: six swaps of 1 USDC and 0.0006 WETH through vault 2.1, each with the gas limit that a public node returns from `eth_estimateGas`. All six paid at least the v3 quote taken inside the same transaction, none reverted, and four went through the makers. The final hook's first public swap paid exactly the v3 quote taken inside the transaction.

Links:

- [Site](https://reymom.github.io/bounded-curator/)
- [Video](https://youtu.be/5jz--GHshL8)
- [The final hook on Etherscan](https://etherscan.io/address/0x7e8372eedA9938b8f851abBf436af788E77CE888)

## How it works

Vault 2.1 takes exact-input swaps (exact output reverts). In `beforeSwap` it first quotes the whole input on Uniswap v3's USDC/WETH 0.05% pool and, for the pairs that have one, on a hookless v4 pool, and the better of the two is the baseline. The final USDC/WETH pool has no v4 baseline, because Uniswap's hookless v4 ETH/USDC pool trades native ETH and not WETH, so its baseline is v3 0.05%; the USDC/cbBTC pool has both. An economic gate follows: the maker path is tried only if the swap is large enough to cover the attempt at the gas price of this transaction, `notional * EDGE_BPS / 10,000 >= PREMIUM_GAS * tx.gasprice`, with `EDGE_BPS` 4 and `PREMIUM_GAS` 1,300,000 in production. When the gate says yes, the hook also requires a gas reserve. The maker path then runs in a call the hook makes to itself, which sells dust to each maker of the price reference, reads the reference of the block and fills with the best maker, and reverts unless the total output beats the baseline quote. The revert undoes the dust sales and every leg, and the whole input goes to the baseline venue, which is also what happens when the gate says no or when the builder did not place the updates. The vault's own liquidity, a position that recenters on the reference, trades only against a reading formed in the same block, and its depositors receive `s` = 1 bp of what the makers pay.

```
Universal Router swap (exact input)
  beforeSwap
    quote the whole input on v3 and, if the pair has one, a hookless v4 pool  ->  baseline
    gate: notional * 4 bp >= 1.3M gas * tx.gasprice ?   no  ->  baseline venue
    self-call, undone unless the total output beats the baseline:
        dust sale to each maker   (the builder places their updates in front)
        read the block's reference (five makers, quorum of three)
        the vault's curve fills where its price is better, the best maker fills the rest, less 1 bp
    undone  ->  whole input on the baseline venue
```

## Integration

This section is for routers and wallets. The values are those of the final hook's pool, from `script/live/aggregator_final.json` and `web/src/config.ts`.

### Swap

| Field | Value |
|---|---|
| `currency0` | USDC, [`0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48`](https://etherscan.io/address/0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48) |
| `currency1` | WETH, [`0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2`](https://etherscan.io/address/0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2) |
| `fee` | 500 |
| `tickSpacing` | 10 |
| `hooks` | [`0x7e8372eedA9938b8f851abBf436af788E77CE888`](https://etherscan.io/address/0x7e8372eedA9938b8f851abBf436af788E77CE888) |
| Pool id | `0xd55495c9d46e77a36fddedd45726fe77fd2000a96b23851d0d2d5b925ffe0554` |
| Universal Router | [`0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af`](https://etherscan.io/address/0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af) |
| Permit2 | [`0x000000000022D473030F116dDEE9F6B43aC78BA3`](https://etherscan.io/address/0x000000000022D473030F116dDEE9F6B43aC78BA3) |

The swap is exact input (exact output reverts), sent as `execute(commands, inputs, deadline)` on the Universal Router with the single command `V4_SWAP` (`0x10`) and the actions `SWAP_EXACT_IN_SINGLE`, `SETTLE_ALL`, `TAKE_ALL` (`0x060c0f`), with empty `hookData`. The encoding the Swap page sends is `encodeSwapCalldata` in `web/src/lib/swapEncode.ts`, and `script/Swap.s.sol` does the same from Foundry. The Swap page asks for an ERC-20 approval of the input token to Permit2 and a Permit2 allowance for the Universal Router, and sets `amountOutMinimum` from the better v3 quote less the slippage (50 bps by default). The gas limit is the wallet's own estimate, about 4.3M for this hook because it carries the gas reserve, and only the gas used is paid. When the gate opens, the swap needs that reserve (3,831,746 gas) left at `beforeSwap`, or it reverts with `GasReserveNotMet` instead of falling back; the wallet's estimate covers it. `isLive()` is false while the vault has no liquidity in range, which is the case on mainnet, and swaps work all the same.

### Quote

A plain `eth_call`, a wallet estimate or Uniswap's V4 Quoter finds stale makers and returns the baseline output, so a router that quotes this pool that way sees Uniswap's price and never the makers'. To see the maker price, a router has to simulate with the state overrides that Titan publishes for the block it is building, which is what the Swap page does. It posts the JSON-RPC method `titan_getPammVenues` to `https://eu.data.titanbuilder.xyz/data` (`swapConfig.titan` in `web/src/config.ts`), keeps the venues of the newest slot and merges their `stateOverride` maps. This is `fetchMakerState` in `web/src/lib/swapQuote.ts`:

```ts
export async function fetchMakerState(): Promise<MakerState> {
  const r = await titanCall('titan_getPammVenues')
  if (r.error || !r.result) throw new Error('Titan endpoint: ' + (r.error ?? 'no result'))
  const venues = (r.result as { venues: Array<{ slot: number; blockNumber: number; maker: string; stateOverride: Overrides }> }).venues
  if (!venues.length) throw new Error('Titan endpoint returned no venues')
  const slot = Math.max(...venues.map((v) => v.slot))
  const newest = venues.filter((v) => v.slot === slot)
  return {
    overrides: mergeOverrides(newest),
    slot,
    target: BigInt(Math.max(...newest.map((v) => v.blockNumber))),
    makers: [...new Set(newest.map((v) => v.maker))].sort(),
  }
}
```

The quote is then the V4 Quoter's `quoteExactInputSingle` for the pool key above, called with `eth_call` on the parent of the block being built (`target - 1`), with the merged overrides as the state override and a block override that sets the number and the timestamp of the block being built. These are the first lines of `ethCall` in the same file, where `makers` is the state returned above:

```ts
async function ethCall(to: string, data: Hex, tag: string, makers?: MakerState): Promise<QuoteResult> {
  const params: unknown[] = [{ to, data, gas: '0x' + (30_000_000).toString(16) }, tag]
  if (makers) params.push(makers.overrides, { number: '0x' + makers.target.toString(16), time: '0x' + (swapConfig.genesis + swapConfig.slotSeconds * makers.slot).toString(16) })
  const r = await rpcRaw('eth_call', params)
```

`swapConfig.genesis` is 1606824023 and `swapConfig.slotSeconds` is 12. The RPC has to accept a state override and a block override in `eth_call`; the list the site uses is `config.rpcs` in `web/src/config.ts`. The same call without the overrides is the plain quote, and `quoteAll` runs both next to the two v3 quotes. The quote under Titan's state is a simulation of one builder's expected block: in a block without the makers' updates the swap pays the baseline.

## The bound

A swap's output is at least the baseline quote taken inside the same transaction, before gas. The baseline is the better of the hook's quotes of Uniswap v3 and, for the pairs that have one, a hookless v4 pool, for the whole input. Gas is outside the bound: an attempt uses more gas than a direct Uniswap swap, as Limits says. An invariant test targets it, `test/AggregatorVaultHook.bound.invariant.t.sol`, on a local PoolManager with the mock v3 pool, the mock makers and a hookless v4 pool, once with both venues and once with v3 alone. Its handler swaps in both directions at random sizes and at gas prices from zero to 200 gwei, while the makers move between tighter and wider than Uniswap, lose their quorum, stop quoting after the dust sale, revert every sale or misbehave, the two Uniswap pools move, blocks pass and somebody else reads the reference first; before each swap it takes the baseline itself, with a swap of each venue that it undoes, and counts the swaps that pay less. Each configuration runs 64 sequences of 256 calls with no violation, and `forge test -vv` prints the path counts of the last sequence, which change from run to run: in one run the vault with both venues had 55 swaps, 21 filled through the makers and 34 by the baseline (16 on v3, 18 on v4, 5 of them turned away by the gas gate), and the vault with v3 alone had 58, 31 through the makers and 27 on v3. The tests below also assert the bound, by comparing the swap's output with what the test itself gets from a direct Uniswap swap of the same input at the same state, and most of the fork tests also assert that the hook's quote equals that output.

`test/AggregatorVaultHook.v3.t.sol`:

- `testFuzz_neverLessThanTheV3Quote`. Fuzz on a local PoolManager with a mock v3 pool and mock makers, over v3's fee, the makers' spread, the size, the direction and whether the makers were read first: the output is at least what v3 pays, and when it is equal the first maker's balances are unchanged.

`test/AggregatorMultiPair.fork.t.sol`:

- `test_fresh_theFreshPathFillsWhereTheMakersBeatTheBetterPoolAndThatPoolFillsWhereTheyDoNot`. Fork with Titan's overrides, for WETH/USDT, USDC/WBTC and USDC/cbBTC, both directions at about $1,000 and $10,000: the output is at least what the better Uniswap pool pays, more when the makers fill, and equal with the dust sales undone when they do not.
- `test_stale_swapPaysTheBetterOfTheTwoUniswapPoolsAndTheVaultDoesNotMove`. Fork with stale makers: the output equals what the better Uniswap pool pays, and the vault does not move.
- `test_v4_theFreshPathMustBeatTheBetterOfTheTwo`. Fork, the pairs with a v4 venue: once the v4 pool is moved to pay more than the makers, the attempt is undone and the output equals what the v4 pool pays.

`test/AggregatorVault21.fork.t.sol`:

- `test_stale_swapPaysWhatUniswapV3PaysAndTheVaultDoesNotMove`, `test_stale_universalRouterSwapPaysWhatUniswapV3Pays`. Fork, USDC/WETH with stale makers, through the PoolManager and through the Universal Router: the output equals what a v3 swap pays.
- `test_fresh_makersBeatUniswapV3_theFreshPathFills`. Fork, USDC/WETH with Titan's overrides: the output is more than what a v3 swap pays.
- `test_fresh_makersWorseThanUniswapV3_theFrameIsUndoneAndUniswapV3Fills`. Fork, v3 moved to pay more than the makers: the attempt is undone and the output equals what a v3 swap pays.

`test/AggregatorVaultHook.v4.t.sol`:

- `test_venue_theFreshPathMustBeatTheHooklessPoolToo`. Local, mock makers: once the hookless pool pays more than the makers, it fills and no maker is paid.

`test/AggregatorVaultHook.attacks.t.sol`:

- `test_wake_noReadingAfterTheDust_theDustIsUndoneAndUniswapV3Fills`. Local: the dust is sold and no reference forms, the dust sale is undone and the output equals what v3 pays for the whole input.

## Mainnet

For realistic sizes I sent two swaps of $1,000 and one of $10,000 through the first vault 2.1 pool, one of $10,000 through the final hook's pool, and one of $1,000 through a USDC/cbBTC pool of the final code, with the input borrowed from the PoolManager inside one `unlock` and sold back on Uniswap in the same transaction, reverting unless the first leg paid more than the baseline quote, the hook's quote of Uniswap taken inside the transaction. These five were Titan bundles, not public-mempool swaps, retried each block so that a stale block cost nothing.

| Direction | Size | Transaction | Block, builder | First leg against the baseline quote | Round trip | Gas |
|---|---|---|---|---|---|---|
| WETH in | 0.5948 WETH (about $1,000) | [`0xeec6db0d…c9e856`](https://etherscan.io/tx/0xeec6db0dd4879d90747cc3d955d0fe8365c2c1bc42774ab792ece78e5cc9e856) | [26,494,103](https://etherscan.io/block/26494103), Titan | +3.53 bps (998.778 against 998.425 USDC) | lost 6.9 bps | 1,681,620 |
| USDC in | 1,000 USDC | [`0x5c243f2d…b6e115`](https://etherscan.io/tx/0x5c243f2dd21c4abba613e579cec6309e7ced21dbe08a16cfdf7b60b4bdb6e115) | [26,494,104](https://etherscan.io/block/26494104), Titan | +5.63 bps (0.595721 against 0.595385 WETH) | lost 4.8 bps | 1,674,778 |
| USDC in | 10,000 USDC | [`0x74c10cc3…f6bd42`](https://etherscan.io/tx/0x74c10cc39f6749915e0d79e451b960e97c977dec57b76935d409952d3af6bd42) | [26,495,331](https://etherscan.io/block/26495331), Titan | +9.48 bps (5.933831 against 5.928212 WETH) | lost 5.2 bps | 1,821,852 |
| WETH in, final hook | 5.8803 WETH (about $10,000) | [`0xac633a64…9085eb`](https://etherscan.io/tx/0xac633a64552aec02fc3983e7d23ac15861d6f1d339a88a21b8fa7f16c89085eb) | [26,502,249](https://etherscan.io/block/26502249), Titan | +8.35 bps (9,974.996 against 9,966.677 USDC) | lost 5.3 bps | 1,939,571 |
| cbBTC in, USDC/cbBTC pool | 0.01685828 cbBTC (about $1,000) | [`0x1c398e40…285209`](https://etherscan.io/tx/0x1c398e40ef621fd93d9466cebe92f4e0a1df1160bf8d932f445ec6f521285209) | [26,516,735](https://etherscan.io/block/26516735), Titan | +40.15 bps (1,000.674 against 996.673 USDC) | lost 32.0 bps | 2,399,059 |

The final hook, this repository's code with the production gate, was deployed at block [26,501,767](https://etherscan.io/block/26501767). Its first swap sold 0.0006 WETH from the public mempool with the gas limit returned by `eth_estimateGas` (4,333,636). The gate sent it to v3, and it paid exactly the v3 quote taken inside the transaction, 1.020468 USDC, with 300,832 gas: [`0x218c122f…3bab94`](https://etherscan.io/tx/0x218c122fa93a529303f021d5f7db6979789821bce07095dcef9df1f2813bab94), block [26,501,773](https://etherscan.io/block/26501773), Titan. The $10,000 swap through it, the fourth row of the table above, filled through the makers: four maker updates sit at positions 66 to 69 of the block, directly before the swap at 70, and at the parent block v3 0.05% was again the best of Uniswap's three pools for that input (v3 0.01% paid 9,955.080 USDC and v4's hookless pool 9,941.692), so the makers' path beat the best Uniswap price by 8.35 bps, about $8.32.

The USDC/cbBTC pool runs the final hook's code with three makers, Fermi, Kipseli and Metric, and takes as baseline the better of Uniswap's v3 0.3% pool and its hookless v4 0.3% pool. Its $1,000 swap sold cbBTC and filled through Kipseli: updates of the three makers sit at positions 28 to 31 of the block, directly before the swap at 32, and at the parent block the hookless v4 pool was Uniswap's best for that input (v3 0.3% paid 988.258 USDC and v3 0.05% 686.876), so the makers' path beat the best Uniswap price by 40.15 bps, about $4.00. The bundle was offered in about 920 blocks before one included it, and a fork check at block 26,515,895 found the makers' path below the v4 pool, so I read the wait as the makers not beating Uniswap in most of those blocks (inferred).

In the $10,000 swap through the first hook, the third row, the updates of four makers sit at positions 14 to 17 of the block, directly before the swap at 18. At the parent block, v3 0.05% was the best of Uniswap's three pools for that input (v3 0.01% paid 5.924251 WETH and v4's hookless pool 5.912702), so the makers' path beat the best Uniswap price by 9.48 bps, about $9.47 at 1,684.70 USD/ETH. At that block's gas price of 0.097 gwei, the attempt's extra gas over a direct v3 swap, about 1.5M, cost about $0.25 (inferred from the measured gas).

Vault 2.1 was tested with six public-mempool swaps of 1 USDC and 0.0006 WETH in alternation, each with the gas limit that a public node returns from `eth_estimateGas`. All six paid at least the v3 quote taken inside the same transaction, none reverted, and four went through the makers, with their updates directly before the swap.

| Swap | Block | Builder | Path | Output against the v3 quote | Gas used | Gas estimate |
|---|---|---|---|---|---|---|
| [`0x3b781afb…6dea5a`](https://etherscan.io/tx/0x3b781afb178ba6aca996789c20936cf2fcbcb8c01cb27795a500104c8c6dea5a) | [26,493,906](https://etherscan.io/block/26493906) | BuilderNet | makers | +1.24 bps | 1,606,710 | 6,446,182 |
| [`0xcc6aef04…043222`](https://etherscan.io/tx/0xcc6aef049b8c3bfe61f4b0adb41b41824f0c56e52c327e2bb265f27c7f043222) | [26,493,909](https://etherscan.io/block/26493909) | Titan | makers | +1.44 bps | 1,632,589 | 6,459,652 |
| [`0x24876dfd…5e3ff3`](https://etherscan.io/tx/0x24876dfd2bb913fd41c969b27c64ae97e8d837c618e2aefdb9eb20ee705e3ff3) | [26,493,911](https://etherscan.io/block/26493911) | BuilderNet | v3 | +0.00 bps | 1,344,388 | 6,488,869 |
| [`0x0102b485…7ee612`](https://etherscan.io/tx/0x0102b4853a34b7eb21629737f24d6a24ae3fd4c21c4d806d0baa1a20f97ee612) | [26,493,913](https://etherscan.io/block/26493913) | Titan | v3 | +0.00 bps | 912,354 | 6,436,838 |
| [`0xa303c5e4…4a9a43`](https://etherscan.io/tx/0xa303c5e41641e3f7e69da4907bf72c8f1a4c10be00c82bdd835f7721484a9a43) | [26,493,915](https://etherscan.io/block/26493915) | Titan | makers | +7.15 bps | 1,596,424 | 6,450,516 |
| [`0x7ccd4843…80570b`](https://etherscan.io/tx/0x7ccd484360091e22ff1cfd4e73250ace9315d99eb3f7805ea4913d16a580570b) | [26,493,916](https://etherscan.io/block/26493916) | Quasar | makers | +0.50 bps | 1,562,559 | 6,489,646 |

The two swaps that took v3 are the fallback at work: the builder placed two updates seven positions earlier in the first, and none in the second. A $1 swap uses more gas than it gains, so this table shows the mechanism and no economic result.

## Scorecard

Nothing in this section is a mainnet receipt: each number is measured on a fork or simulated with Titan's state. The scorecard takes the state overrides that Titan expects for the block it is building, forks mainnet at the parent block, applies them, and runs the same swap through the deployed vault 2.1 bytecode and through Uniswap v3 0.05%, v3 0.01% and v4's hookless native ETH/USDC pool, all via the Universal Router, with the gas of each route counted cold.

<!-- numbers: scorecard of 25 Nov to 3 Dec, 788 states; test/fixtures/scorecard/report.md -->
Measured on a fork, 788 states between 18:27 UTC on 25 Nov and 13:33 UTC on 3 Dec, taken every few minutes the first night and every ten minutes after (base fee 0.04 to 73.61 gwei, ETH 1,477 to 1,721 USD), the hook against the best Uniswap alternative chosen after gas. The hook is the first vault 2.1 deployment (`0x1Ad1…6888`), whose baseline is v3 0.05% and whose demo gate tries the makers at any size; the production gate is applied afterwards, in the report. Median in bps, USDC in / WETH in, and in brackets the share of states in which the hook pays more:

| Size | Maker path filled | Before gas | After gas, base fee | After gas, 1 gwei | After gas, 5 gwei |
|---|---|---|---|---|---|
| $1,000 | 75%, 76% | +0.74, +0.69 | -1.62, -1.79 | -26.58, -27.30 | -137.10, -140.49 |
| $10,000 | 86%, 84% | +4.81, +4.85 | +4.40, +4.30 (82%, 81%) | +2.04, +1.89 (65%, 65%) | -8.66, -9.12 |
| $50,000 | 94%, 92% | +10.95, +10.92 | +10.90, +10.85 (94%, 92%) | +10.37, +10.32 (93%, 92%) | +8.09, +7.97 (89%, 87%) |

None of the 4,728 hook swaps reverted. With the production gate a router sends the swap through the hook only when the gate says so, and the best Uniswap pool otherwise. At the base fee that is 762 of 788 states at $10,000 and 777 at $50,000, for a mean gain of about $4.7 per $10,000 swap and $53 per $50,000 swap; at 1 gwei about $2.3 and $51; at 5 gwei the $10,000 swaps stay on Uniswap and the $50,000 ones gain about $40. The gate also bounds the worst case: on 3 Dec the base fee reached 73.61 gwei, and a hook tried at every state would have lost up to 115 bps at $10,000 after gas, while through the gate the worst state is -5.26 bps. At $1,000 the gate is too loose: at the base fee it sends 601 of 788 swaps to the hook, which then loses about 0.7 bps on average. The gate assumes an edge of 4 bps, while the makers' median at $1,000 is under 1 bp before gas, so a lower `EDGE_BPS` or a higher `PREMIUM_GAS` would keep small swaps on Uniswap. Part of that loss is the hook's baseline, v3 0.05% only, which is not Uniswap's best pool for most small swaps (v3 0.01% is). The states are not independent draws of a market: they carry the conditions of those eight days, including a sharp fall of ETH on 3 Dec. The data, the report and the scripts that produce them are in `test/fixtures/scorecard/` and `script/scorecard_*.py`.

Simulated with Titan's state, the quote of the maker path was sampled every 5 minutes over 12 hours of the night of 25 to 26 Nov (144 samples per size) against the best of v3 0.05%, v3 0.01% and v4's hookless pool. The median is +0.09 / -0.86 bps at $170 (USDC in / WETH in), +1.29 / +0.35 at $1,000, +6.28 / +4.78 at $10,000 and +13.11 / +12.16 at $50,000. The maker path loses to Uniswap's best pool in 48% to 60% of the samples at $170, 11% to 14% at $10,000 and 3% to 7% at $50,000. v3 0.01% is Uniswap's best pool for most swaps of $1,000 and below, and v3 0.05% in every sample from $10,000. This is a quote, and my own $1 fills came out below it because the dust is half of a $1 swap.

For the other pairs, both sources are before gas and after fees. The simulated column is the median of 72 snapshots over 12 hours of that night, the best single maker against the best single Uniswap pool. The fork column runs the hook with Titan's overrides for one block, 26,493,826, against the better of v3 and the hookless v4 pool of the pair, so it can differ a lot from the median, as the USDT row shows.

| Pair, sold token | $1,000 simulated | $1,000 fork | $10,000 simulated | $10,000 fork |
|---|---|---|---|---|
| WETH/USDT, WETH | +3.4 | +29 | +8.7 | +34 |
| WETH/USDT, USDT | +4.5 | 0 (Uniswap fills) | +9.5 | 0 (Uniswap fills) |
| USDC/WBTC, WBTC | +10.6 | +46 | +33.3 | +47 |
| USDC/WBTC, USDC | +12.4 | +9 | +29.9 | +11 |
| USDC/cbBTC, cbBTC | +38.1 | +48 | +55.2 | +56 |
| USDC/cbBTC, USDC | +33.3 | +20 | +41.8 | +29 |

On the USDC/cbBTC hook deployed on 28 Nov, fork runs with Titan's overrides at five blocks of that morning gave +49.5 to +59.1 bps at $1,000 and +58.2 to +67.8 at $10,000 with cbBTC sold, and +12.1 to +22.0 at $1,000 with USDC sold; with $10,000 of USDC sold the makers did not beat the v4 pool in any of the five, so the swap took Uniswap's price. Uniswap's pools did not move across those blocks, so the five are not independent.

The last figure is a counterfactual. In the 12 hours of that night (blocks 26,493,610 to 26,497,172), Uniswap's three ETH/USDC pools took 11,940 swaps, $34.8M. For each swap of up to $50,000 I took the nearest 5-minute simulated edge against Uniswap's best pool, the gate at that block's base fee plus 0.05 gwei, and a probability of 0.745 that the swap lands with the makers' updates, the share of blocks built by Titan, Quasar and BuilderNet in that window (2,653 of 3,563). A router that sent a swap through the hook only when its expected value was positive would have given the swappers about $7,412 more on $14.2M of routed volume, 5.2 bps, three quarters of it in swaps of $10,000 to $50,000. The same model gives $5,281 at 1 gwei and $1,316 at 5 gwei. It is an upper bound: the edge is sampled, the probability is a share of blocks and not a measured inclusion rate per swap, and the replay does not check that the makers' depth absorbs the flow. The 91 swaps above $50,000 ($11.8M) are left out.

## Limits

Gas is the first limit. A fill on mainnet used 1.56M to 2.40M gas (1.94M through the final hook) and an attempt that fell back 0.9M to 1.3M, against roughly 150k for a v3 swap and 0.3M for a swap that the gate sends straight to v3, so at 0.34 gwei the attempt costs about $0.85 more than v3, and the maker improvement pays for it from about $2,000 to $3,000 of input (inferred from the measured gas, not measured as a break-even). At 5 gwei the fork scorecard only shows a gain at $50,000. The estimate a wallet shows for the final hook is about 4.3M gas, because the reserve is 3,831,746 (the 2,231,746 the reference needs to read, plus 1,600,000 for the rest of the path) and `eth_estimateGas` returns the lowest limit that succeeds; the first vault 2.1 hook, with a reserve of 5,805,555, showed about 6.4M. Only the gas used is paid.

The makers' prices arrive only from cooperating builders. The three that placed them in the tests built 77% of the blocks of one 8-hour window, and a builder can stop at any time; Eureka placed none in two tries. The first vault 2.1 hook on mainnet used a demo gate, `EDGE_BPS` 10,000, so that swaps of $1 would try the makers. The final hook uses the production value 4, which sends a swap below roughly 0.65 ETH at 0.2 gwei to the baseline, as its first $1 swap did. The mainnet evidence at size is five Titan bundles, two of $1,000 and one of $10,000 through the first hook, one of $10,000 through the final one and one of $1,000 through the USDC/cbBTC pool, and no public-mempool swap above a few dollars. A router does not see the price by itself: a plain simulation, a wallet estimate or Uniswap's V4 Quoter finds stale makers and returns the baseline output at more gas, so a router has to simulate with Titan's public state overrides to see the maker price, which is what the Swap page does. Also, the dust sale is visible in the code and anyone can copy it, so there is no moat.

## History

Vault 1 was a curated vault, routable by aggregators, which held a concentrated position and rebalanced on the makers' reference. In 31 hours it received 72 external swaps, $72.40 in total, and its liquidity providers ended 0.455 USDC below v3 (0.63% of the volume, 0.420 of it in Titan blocks), which I read as arbitrage against the makers' fresher price; the pool held about $40, so the amounts are cents and the sign is what was measured. Vault 2 replaced the curator's signed intents with a permissionless recentre and a swap path that fills from the makers, and it reverted without fresh makers, so no simulation could produce an output or a gas figure. Vault 2.1 adds the baseline, the gate, the undone self-call and the fallback, so a simulation returns what Uniswap pays and a swap gets at least the baseline quote of its own transaction, before gas.

The first tests used vault 2, the same hook without the baseline: it fills from the makers or reverts with `NoFreshPrice`. They were public-mempool swaps of about $1 through the Universal Router. The first seven were sent with a gas limit of 3M, which was my mistake: the block reference needs 3,755,555 gas left to read, so with that limit a swap reverts even when the makers are fresh, and a builder has no reason to place updates for it. At a limit of 6M, 12 swaps were included and 10 filled, each with the El Zorro, Kipseli and Tempest updates directly before it: Titan 2 of 2, Quasar 6 of 6, BuilderNet 2 of 2 and Eureka 0 of 2 (reverted, about 650k gas each). Against v3's mid at the moment of sending, the ten fills have a median of -2.45 bps, in a range of -21.4 to +5.0, and v3 itself charges 5 bps of fee. All of these were public mempool.

| Swap | Block | Builder | Result | Output against v3's mid at sending |
|---|---|---|---|---|
| [`0x9028a561…7b3af2`](https://etherscan.io/tx/0x9028a561879a0925cd0aab19f06e0307ac09189b8bef1fc181e4080c237b3af2) | [26,484,691](https://etherscan.io/block/26484691) | Titan | filled | -21.4 bps |
| [`0x41046401…a300c1`](https://etherscan.io/tx/0x410464017689ffd92850346d2836eea1a005c79ef6540b4bd099ea433ba300c1) | [26,484,692](https://etherscan.io/block/26484692) | Quasar | filled | -2.5 bps |
| [`0x2a4d977e…8dadd4`](https://etherscan.io/tx/0x2a4d977e3176b631bfe0aef23c7139b8752a29e4689488cbd2723d130e8dadd4) | [26,484,694](https://etherscan.io/block/26484694) | Eureka | reverted, 663,565 gas | none |
| [`0x8a428099…33920f`](https://etherscan.io/tx/0x8a428099214facf09915256d1b82ce90a24b06a73ff36e07d1ccc881a733920f) | [26,484,695](https://etherscan.io/block/26484695) | BuilderNet | filled | +2.3 bps |
| [`0x1a708512…b80a3e`](https://etherscan.io/tx/0x1a7085123755c020f7050d5d47570e06498a7ebb7b03dacdd0cf08710bb80a3e) | [26,484,696](https://etherscan.io/block/26484696) | Quasar | filled | -6.3 bps |
| [`0xf99e905c…a27e45`](https://etherscan.io/tx/0xf99e905c74963eadc4ea0de1711d6a29694c4b0c67d283111f95162a3aa27e45) | [26,484,697](https://etherscan.io/block/26484697) | Quasar | filled | -2.4 bps |
| [`0xa11504ba…b1d135`](https://etherscan.io/tx/0xa11504ba2b7f5c333b78942c6febb14ab0fee23c4ccad9ed6f284e1fefb1d135) | [26,484,698](https://etherscan.io/block/26484698) | Quasar | filled | -9.7 bps |
| [`0xd2a346a5…1ea089`](https://etherscan.io/tx/0xd2a346a5af71c8a8c1fc9aef5b9e687530eed8c199951bda30b17fbebb1ea089) | [26,484,699](https://etherscan.io/block/26484699) | Quasar | filled | +5.0 bps |
| [`0xe574c20b…051272`](https://etherscan.io/tx/0xe574c20b7c3ad68328664c50d3e97cecf50aae2003f78dd9b4e6c91970051272) | [26,484,700](https://etherscan.io/block/26484700) | Eureka | reverted, 648,122 gas | none |
| [`0x474cd161…4f1dd2`](https://etherscan.io/tx/0x474cd16164c6580705648dcecb14cb2c7b188982403d867bca66b080f04f1dd2) | [26,484,702](https://etherscan.io/block/26484702) | BuilderNet | filled | +2.2 bps |
| [`0x3cbb16cc…465f8f`](https://etherscan.io/tx/0x3cbb16cc26269f516958af59bc4971cb30c68e8fed12a0338d515c3def465f8f) | [26,488,041](https://etherscan.io/block/26488041) | Titan | filled | -4.8 bps |
| [`0xfbdcd444…431088`](https://etherscan.io/tx/0xfbdcd4443ec7e1176df43e25c8cd334da1fdf72f1f74f471fb9ff8f2f5431088) | [26,488,042](https://etherscan.io/block/26488042) | Quasar | filled | +0.4 bps |

## Partners

No partner integrations.

## Contracts

Ethereum mainnet.

| What | Address |
|---|---|
| Vault 2.1 hook, final, `AggregatorVaultHook` (pool `0xd55495c9…fe0554`, USDC/WETH, fee 500; built from commit b68aec3, production gate `EDGE_BPS` 4) | [`0x7e8372eedA9938b8f851abBf436af788E77CE888`](https://etherscan.io/address/0x7e8372eedA9938b8f851abBf436af788E77CE888) |
| Final `AggregatorLib` | [`0xb4B46C50E6285752363B1D960a64295ED8bf6ce8`](https://etherscan.io/address/0xb4B46C50E6285752363B1D960a64295ED8bf6ce8) |
| Final `PropAmmReference` (five makers, quorum 3) | [`0xC46d04905567e8756406e8A588AA8259025E568e`](https://etherscan.io/address/0xC46d04905567e8756406e8A588AA8259025E568e) |
| Final `BlockReference` | [`0x25716d5D22B6A0a934B6A90D514d2A54A62aE38D`](https://etherscan.io/address/0x25716d5D22B6A0a934B6A90D514d2A54A62aE38D) |
| Vault 2.1 hook, first, `AggregatorVaultHook` (pool `0x843064e1…4ff407`, USDC/WETH, fee 500; built from commit 5e9f939, before the v4 baseline and the any-pair version, with the demo gate `EDGE_BPS` 10000) | [`0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888`](https://etherscan.io/address/0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888) |
| First vault 2.1 `AggregatorLib` | [`0x8d8109d44b35ca8b483fd52ad424f80bec9a0458`](https://etherscan.io/address/0x8d8109d44b35ca8b483fd52ad424f80bec9a0458) |
| Vault 2 hook, `AggregatorVaultHook` | [`0xE5cdD7431Cf1395AE287c2BE1876b76d14322888`](https://etherscan.io/address/0xE5cdD7431Cf1395AE287c2BE1876b76d14322888) |
| `PropAmmReference` (five makers, quorum 3), shared by vault 2 and the first vault 2.1 hook | [`0xF7372E7D53711f837579a5a917a7E7cB33bF3195`](https://etherscan.io/address/0xF7372E7D53711f837579a5a917a7E7cB33bF3195) |
| `BlockReference`, shared by the same two | [`0x7F5fF16b91007E393aC4dF2d3fd747fF1a61f024`](https://etherscan.io/address/0x7F5fF16b91007E393aC4dF2d3fd747fF1a61f024) |
| Vault 1 hook, `CuratedVaultHook` | [`0x21d478D40e5DF9b22AEf0559F82eA0F5f6c66800`](https://etherscan.io/address/0x21d478D40e5DF9b22AEf0559F82eA0F5f6c66800) |
| Vault 1 `RebalanceHelper` | [`0xf89cBe92A34efbAaE3855e76d609b845AA7C90Ba`](https://etherscan.io/address/0xf89cBe92A34efbAaE3855e76d609b845AA7C90Ba) |
| `UnlockProbe` (dust sales inside `PoolManager.unlock`) | [`0xA3Fe41551ed96aC6593D7Aca66b7c8BA8eF9681f`](https://etherscan.io/address/0xA3Fe41551ed96aC6593D7Aca66b7c8BA8eF9681f) |
| `PokeProbe` with `pokeAtLeast` | [`0xd3dB504622f3af4Fdf1dD9B35315003bAaEeaff7`](https://etherscan.io/address/0xd3dB504622f3af4Fdf1dD9B35315003bAaEeaff7) |
| `FlashProbe`, first hook | [`0x09957a4d4F49fabC8dB5AcfB272B000CC7439a0f`](https://etherscan.io/address/0x09957a4d4F49fabC8dB5AcfB272B000CC7439a0f) |
| `FlashProbe`, final hook | [`0x4857B60d8e2e1D1Aa3003c8687aB539e1ce00eC0`](https://etherscan.io/address/0x4857B60d8e2e1D1Aa3003c8687aB539e1ce00eC0) |
| USDC/cbBTC hook, `AggregatorVaultHook` (pool `0x715c7452…5fc186`, USDC/cbBTC, fee 500; final code, three makers) | [`0x33283A1c278C514BABaA68742531Aea13952e888`](https://etherscan.io/address/0x33283A1c278C514BABaA68742531Aea13952e888) |
| USDC/cbBTC `PropAmmReference` (three makers, quorum 3) | [`0xDb34c323bB29FeD77FFC0857D846DA513D5659C5`](https://etherscan.io/address/0xDb34c323bB29FeD77FFC0857D846DA513D5659C5) |
| USDC/cbBTC `BlockReference` | [`0xD22ec605535d878a7fE1d6D1222808508Ae97B91`](https://etherscan.io/address/0xD22ec605535d878a7fE1d6D1222808508Ae97B91) |
| `FlashProbe`, USDC/cbBTC hook | [`0xeb114f40dc693F295a8Fe590f7Cc9e56a9fE1C1c`](https://etherscan.io/address/0xeb114f40dc693F295a8Fe590f7Cc9e56a9fE1C1c) |

## Repository

`src/` has the contracts: `AggregatorVaultHook` with `AggregatorLib` (vaults 2 and 2.1), `CuratedVaultHook` and `RecenteringVaultHook` (vault 1), `PropAmmReference` and `BlockReference` (the reference), `periphery/` and `probe/`. `test/` has the unit, fuzz, invariant and fork tests, with the Titan fixtures under `test/fixtures/`. `script/` has the deployment, the live runs, the scorecard and the probes, documented in `script/README.md`, and `script/demo/run.sh` prints a three-scene demo on forks. `keeper/` is the Rust service that submits the signed intents of vault 1; its `anvil1.keystore.json` is Anvil's public test account. `web/` is the site, with three pages (Home, Results, Swap), and `broadcast/`, `broadcast-v21/` and `broadcast-final/` hold Foundry's deployment records.

```
git submodule update --init --recursive
forge test -j1                              # 530 passed, 1 skipped (the scorecard, which needs SCORECARD_FIXTURE)
forge test -j1 --no-match-contract Fork     # unit tests only, no network
forge build --sizes                         # AggregatorVaultHook is 24,570 bytes of the 24,576 limit
```

The fork tests pin past blocks and need an archive endpoint in `MAINNET_RPC_URL`; the default is a public one that rate-limits, so a first run can fail with HTTP 429 and the next completes from the cache. The keeper has its own tests (`cd keeper && cargo test`).

The Swap page quotes Uniswap v3, the pool's plain quote and its quote under Titan's state, and sends the swap through the Universal Router from an injected wallet. To run it:

```
cd web && npm install && npm run dev        # then open the printed address, route #swap
```

It points at the vault 2.1 hook, and `?hook=0x...` in the address changes that. The measurements above come from `script/public_swaps.py`, `aggregator_run.py` and the probes in `script/probe/`, and every transaction is a row in `script/live/*.jsonl` or `script/probe/*.jsonl`. The logs next to them are raw: tracebacks and failed attempts are left in.

## Credits

- LambdaClass [propamm-router-contracts](https://github.com/lambdaclass/propamm-router-contracts) (MIT), commit `eb8adc7`: the `IPropAMM` and router interfaces (`src/interfaces/IPropAMM.sol`, `src/probe/RouterProbe.sol`) and the credit check of a venue leg, from `_dispatchVenue` in `src/PropAMMRouter.sol`.
- Uniswap [v4-hooks-public](https://github.com/Uniswap/v4-hooks-public) (MIT), commit `c45509f`: the event, the v3 leg, `_conductSwap` and the v2 and v3 aggregators in `AggregatorLib`, from `UniswapV3Aggregator.sol`, `UniswapV2Aggregator.sol` and `IAggregatorHook`.
- Uniswap [v4-periphery](https://github.com/Uniswap/v4-periphery) (MIT), commit `3779387e5d296f39df543d23524b050f89a62917`: the revert-quote pattern of `V4Quoter` (`_quoteExactInputSingle`, `QuoterRevert`) in `AggregatorLib`, and `BaseHook`, `HookMiner` and `LiquidityAmounts` as dependencies.
- Uniswap [v4-core](https://github.com/Uniswap/v4-core) at `59d3ecf`, and OpenZeppelin Contracts 5.0.2 (the copy v4-core vendors), as dependencies.

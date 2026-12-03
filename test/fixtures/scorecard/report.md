# Vault 2.1 scorecard: executions of the deployed hook against the best Uniswap route

Every number in this file is [M-fork]: an execution of the deployed bytecode on a fork, not an on-chain receipt.

## Method

For each state, a fixture was captured from Titan's public `titan_getPammVenues`: the state overrides of the makers that Titan expected for the block it was building. A Foundry fork is made at the parent block, the overrides are applied, the block number and time are set to the target block's, and the live vault 2.1 hook (`0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888`, the bytecode on mainnet, its pool and the vault's own balances as they stood) is swapped through the Universal Router by an ordinary account. From the same snapshot, the same swap runs through Uniswap v3 USDC/WETH 0.05%, v3 0.01% and v4's hookless native ETH/USDC pool (fee 500, spacing 10; WETH is unwrapped before and wrapped after so that it delivers WETH like the others), each through the Universal Router. Sizes are $1k, $10k and $50k in the input token at that state's v3 price, in both directions. The hook runs with the demo gate it was deployed with (EDGE_BPS 10000: any size tries the makers); the production gate is applied afterwards, in this report, from the rule in `AggregatorLib._worthTrying`.

Gas is that of the call, with each route's touched accounts and storage marked cold (a first pass under state-diff recording finds them) so that routes do not warm each other, plus 21,000 and the calldata. Gas price scenarios: the fork block's base fee, 1 gwei, 5 gwei; ETH is priced at the state's v3 price. The difference is in basis points of the best alternative's gross output; after gas, the best alternative is chosen after gas for each gas price.

What this does not test: whether a given builder would place the makers' updates in front of our swap (P17/P18 measure that), the makers' behavior on states other than the one Titan expected, and the block's other transactions. A fixture is the state a real builder expected for that block; in the real block the swap may land with other transactions around it, or without the makers' updates, in which case the hook pays what Uniswap v3 pays plus its own overhead.

Sample: 788 states (blocks 26493984 to 26549938, 2026-11-25 18:27 to 2026-12-03 13:33 UTC); ETH 1477 to 1721 USD, base fee 0.04 to 73.61 gwei [M-fork]. States are not independent draws of a market: they are taken every few minutes, every ten minutes after the first night, so the share and the percentiles carry those days' conditions.

Hook swaps that reverted: 0 of 4728 [M-fork] (counted as the whole input lost, gas paid).

## Maker path

| direction | size | states | maker path filled [M-fork] | hook gas median [M-fork] | best alternative gas median [M-fork] |
|---|---|---|---|---|---|
| USDC in, WETH out | $1,000 | 788 | 594/788 (75%) | 1,823,917 | 157,268 |
| USDC in, WETH out | $10,000 | 788 | 674/788 (86%) | 1,846,514 | 168,098 |
| USDC in, WETH out | $50,000 | 788 | 740/788 (94%) | 1,903,554 | 224,050 |
| WETH in, USDC out | $1,000 | 788 | 600/788 (76%) | 1,865,897 | 156,666 |
| WETH in, USDC out | $10,000 | 788 | 659/788 (84%) | 1,915,950 | 167,606 |
| WETH in, USDC out | $50,000 | 788 | 727/788 (92%) | 1,985,252 | 223,713 |

## Hook against the best Uniswap alternative

Difference in bps [M-fork]; positive means the hook pays more. Columns: median, p10, p90, share of states where the hook wins, worst.

### before gas

| direction | size | median [M-fork] | p10 [M-fork] | p90 [M-fork] | hook wins [M-fork] | worst [M-fork] |
|---|---|---|---|---|---|---|
| USDC in, WETH out | $1,000 | +0.74 | -1.84 | +4.19 | 60% | -76.72 |
| USDC in, WETH out | $10,000 | +4.81 | +0.00 | +10.78 | 85% | -62.12 |
| USDC in, WETH out | $50,000 | +10.95 | +2.66 | +17.81 | 94% | -0.87 |
| WETH in, USDC out | $1,000 | +0.69 | -1.61 | +4.09 | 59% | -50.62 |
| WETH in, USDC out | $10,000 | +4.85 | +0.00 | +10.34 | 84% | -37.44 |
| WETH in, USDC out | $50,000 | +10.92 | +1.56 | +17.86 | 92% | +0.00 |

### after gas at base fee

| direction | size | median [M-fork] | p10 [M-fork] | p90 [M-fork] | hook wins [M-fork] | worst [M-fork] |
|---|---|---|---|---|---|---|
| USDC in, WETH out | $1,000 | -1.62 | -11.12 | +1.85 | 26% | -1062.56 |
| USDC in, WETH out | $10,000 | +4.40 | -0.23 | +10.42 | 82% | -106.48 |
| USDC in, WETH out | $50,000 | +10.90 | +2.62 | +17.76 | 94% | -23.11 |
| WETH in, USDC out | $1,000 | -1.79 | -11.43 | +1.57 | 24% | -1094.55 |
| WETH in, USDC out | $10,000 | +4.30 | -0.27 | +9.89 | 81% | -115.28 |
| WETH in, USDC out | $50,000 | +10.85 | +1.51 | +17.58 | 92% | -22.85 |

### after gas at 1 gwei

| direction | size | median [M-fork] | p10 [M-fork] | p90 [M-fork] | hook wins [M-fork] | worst [M-fork] |
|---|---|---|---|---|---|---|
| USDC in, WETH out | $1,000 | -26.58 | -29.23 | -21.21 | 0% | -89.90 |
| USDC in, WETH out | $10,000 | +2.04 | -2.69 | +8.05 | 65% | -63.45 |
| USDC in, WETH out | $50,000 | +10.37 | +2.08 | +17.28 | 93% | -1.41 |
| WETH in, USDC out | $1,000 | -27.30 | -30.03 | -22.42 | 0% | -65.22 |
| WETH in, USDC out | $10,000 | +1.89 | -2.86 | +7.57 | 65% | -38.91 |
| WETH in, USDC out | $50,000 | +10.32 | +0.95 | +17.25 | 92% | -0.63 |

### after gas at 5 gwei

| direction | size | median [M-fork] | p10 [M-fork] | p90 [M-fork] | hook wins [M-fork] | worst [M-fork] |
|---|---|---|---|---|---|---|
| USDC in, WETH out | $1,000 | -137.10 | -143.21 | -123.40 | 0% | -148.33 |
| USDC in, WETH out | $10,000 | -8.66 | -13.70 | -2.86 | 3% | -68.79 |
| USDC in, WETH out | $50,000 | +8.09 | -0.20 | +15.10 | 89% | -3.58 |
| WETH in, USDC out | $1,000 | -140.49 | -147.47 | -125.65 | 0% | -156.82 |
| WETH in, USDC out | $10,000 | -9.12 | -14.43 | -3.83 | 2% | -44.78 |
| WETH in, USDC out | $50,000 | +7.97 | -1.45 | +14.90 | 87% | -3.15 |

## Routing through the hook only when the production gate says so

Gate: notional (wei) x 4 / 10,000 >= 1,300,000 x gas price [M-fork]. The router decides from the swap and the gas price, before the block; when the gate says yes the result is the hook's (maker path or its Uniswap v3 fallback, as executed), when it says no the router takes the best Uniswap alternative after gas. Net gain is against always taking the best Uniswap alternative, after gas, in bps of the trade and in USD per trade, averaged over all states of that size and direction.

### Gas price: base fee

| direction | size | gate says yes [M-fork] | mean net bps [M-fork] | median net bps [M-fork] | worst net bps [M-fork] | mean net USD per trade [M-fork] | always-hook mean bps [M-fork] |
|---|---|---|---|---|---|---|---|
| USDC in, WETH out | $1,000 | 601/788 | -0.67 | -0.09 | -11.58 | -0.07 | -9.70 |
| USDC in, WETH out | $10,000 | 762/788 | +4.72 | +4.40 | -2.52 | +4.72 | +4.02 |
| USDC in, WETH out | $50,000 | 777/788 | +10.75 | +10.90 | -3.16 | +53.65 | +10.65 |
| WETH in, USDC out | $1,000 | 601/788 | -0.77 | -0.31 | -8.90 | -0.08 | -9.90 |
| WETH in, USDC out | $10,000 | 762/788 | +4.62 | +4.28 | -5.26 | +4.61 | +3.99 |
| WETH in, USDC out | $50,000 | 777/788 | +10.51 | +10.85 | -3.21 | +52.45 | +10.41 |

### Gas price: 1 gwei

| direction | size | gate says yes [M-fork] | mean net bps [M-fork] | median net bps [M-fork] | worst net bps [M-fork] | mean net USD per trade [M-fork] | always-hook mean bps [M-fork] |
|---|---|---|---|---|---|---|---|
| USDC in, WETH out | $1,000 | 0/788 | +0.00 | +0.00 | +0.00 | +0.00 | -25.96 |
| USDC in, WETH out | $10,000 | 788/788 | +2.38 | +2.04 | -63.45 | +2.37 | +2.38 |
| USDC in, WETH out | $50,000 | 788/788 | +10.32 | +10.37 | -1.41 | +51.54 | +10.32 |
| WETH in, USDC out | $1,000 | 0/788 | +0.00 | +0.00 | +0.00 | +0.00 | -26.76 |
| WETH in, USDC out | $10,000 | 788/788 | +2.27 | +1.89 | -38.91 | +2.27 | +2.27 |
| WETH in, USDC out | $50,000 | 788/788 | +10.06 | +10.32 | -0.63 | +50.23 | +10.06 |

### Gas price: 5 gwei

| direction | size | gate says yes [M-fork] | mean net bps [M-fork] | median net bps [M-fork] | worst net bps [M-fork] | mean net USD per trade [M-fork] | always-hook mean bps [M-fork] |
|---|---|---|---|---|---|---|---|
| USDC in, WETH out | $1,000 | 0/788 | +0.00 | +0.00 | +0.00 | +0.00 | -133.68 |
| USDC in, WETH out | $10,000 | 0/788 | +0.00 | +0.00 | +0.00 | +0.00 | -8.51 |
| USDC in, WETH out | $50,000 | 788/788 | +8.11 | +8.09 | -3.58 | +40.51 | +8.11 |
| WETH in, USDC out | $1,000 | 0/788 | +0.00 | +0.00 | +0.00 | +0.00 | -137.39 |
| WETH in, USDC out | $10,000 | 0/788 | +0.00 | +0.00 | +0.00 | +0.00 | -9.04 |
| WETH in, USDC out | $50,000 | 788/788 | +7.76 | +7.97 | -3.15 | +38.73 | +7.76 |

## Which alternative was best

Share of states (all sizes and directions) in which each alternative was best after gas at the base fee [M-fork].

| alternative | share |
|---|---|
| Uniswap v3 0.05% | 75% [M-fork] |
| Uniswap v3 0.01% | 25% [M-fork] |
| v4 native ETH/USDC | 0% [M-fork] |


# Gate fit on the scorecard rows

What a row is: one execution on the fork of the block before a target block, with Titan's overrides for the makers,
for one direction and size ($1k, $10k, $50k) at that state's v3 price. It holds the live hook's output and gas
(the hook with `EDGE_BPS` 10000, so it always tried the makers first) and the output and gas of v3 0.05%, v3 0.01% and
v4 native ETH/USDC through the Universal Router. `fresh` says the maker path won; when it did not, the hook's row is the
failed try plus the Uniswap v3 fallback (1.8M gas median), so it does not measure the path of a gate that says no.
171 states, 1,026 rows, base fee 0.04 to 0.40 gwei (median 0.06).

Skip gas. For a gate that says no, the live hook was run on 8 of the states with the gas price set so that its gate
shuts: through the hook the swap uses 340k to 350k gas at $1k, 360k to 420k at $10k and 470k at $50k (v3 0.05% directly:
150k to 220k). Those per-cell medians are the skip gas below. The skipped swap pays v3 0.05% (the live hook has no v4
venue); the best Uniswap venue is chosen after gas among the three alternatives, as `scorecard_report.py` does.

Evaluation: for a gas price and a gate (edge, premium, floor), a row takes the hook's row when
`notional >= floor and notional * edge / 1e4 >= premium * gasprice`, else the skip path. Result = hook (or skip) after
gas minus the best Uniswap alternative after gas, in bps of the best alternative's gross output; mean over the 171 states.
Gas prices: the row's own base fee, 0.5, 1, 2, 5 gwei. Grid: edge 1 to 100 bps, premium 100k to 3M gas. Only the ratio
`premium / edge` matters at a given gas price (the gate is `notional >= premium * 1e4 / edge * gasprice`).

Two ways to score a skipped swap:

- A. it fills through the hook on v3 0.05% (what the contract does), with the skip gas above;
- B. the router sends it to the best Uniswap pool, result 0 (what `scorecard_report.py` calls the gated result).

## Break-even

Gas price at which trying the makers equals skipping, A: $1k 0.17 gwei, $10k 2.2 gwei, $50k 24 gwei. Divided into the
median notional (0.59, 5.9, 29.5 ETH) that is `premium * 1e4 / edge` of 3.5e9, 2.7e9 and 1.2e9 wei per wei of gas price:
the current gate, 3.25e9, sits on the first two. The best linear gate on the grid by the mean over the five gas
scenarios is edge 5 / premium 1.3M in A (+1.529 against +1.501 for the current one) and edge 3 / premium 1.6M in B
(+4.217 against +4.200); anything with the ratio 2.0e9 to 2.7e9 is within 0.03 bps of it.

## Does a linear gate separate $1k from $10k

At 0.5 gwei and above, yes, in both frames: the current gate skips $1k (threshold 1.6 ETH at 0.5 gwei) and tries
$10k. At the sample's own base fee (0.04 to 0.4 gwei, threshold 0.1 to 1.3 ETH) it also tries $1k states in 143 of 171:
in A that is right (-1.33 bps against -3.45 skipping, because the hook's fallback has no v3 0.01% pool and the best
alternative is often it), in B it loses 0.5 to 0.65 bps against the 0 of skipping. To skip $1k at those gas prices a linear
gate needs a ratio above 1e10, and then it skips $10k at 2 gwei and $50k above 3 gwei, which are worth +0.0 to +10 bps
there. So for B no linear gate separates them at low gas prices; for A none is needed. The size floor is the fix for B.

## Floor

A floor of 1 ETH (`MIN_NOTIONAL_FINNEY` 1000) lies between $1k (0.59 ETH) and $10k (5.9 ETH): any value from 0.6 to
5.9 ETH gives the same rows. B: $1k goes from -0.65 / -0.53 to 0.00 at the base fee, everything else is unchanged,
mean over the six cells at the base fee +5.28 to +5.48. A: $1k at the base fee goes from -1.33 / -1.09 to -3.45 / -3.19,
the mean over the five gas scenarios from +1.501 to +1.360. The floor is therefore the right call only if a swap the
gate turns away would otherwise go to the best Uniswap pool; if it would arrive at the hook anyway it costs about
2 bps at $1k when gas is nearly free. Zero turns it off. It does not change what $10k and $50k pay.

## Tables

### Frame A. A skipped swap fills through the hook on Uniswap v3 0.05% (measured skip gas)

Mean after-gas result per swap against the best Uniswap venue, bps of the trade. Columns: USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean of 6.

**Gas price: row base fee (0.04-0.40 gwei, median 0.06)**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -1.46 | +5.29 | +11.15 | -1.52 | +4.97 | +11.44 | +4.98 |
| never try | -3.45 | -0.03 | -0.01 | -3.19 | -0.04 | -0.01 | -1.12 |
| current: edge 4, premium 1.3M | -1.33 | +5.29 | +11.15 | -1.09 | +4.97 | +11.44 | +5.07 |
| best linear on the grid | -1.32 | +5.29 | +11.15 | -1.19 | +4.97 | +11.44 | +5.06 |
| current + floor 1 ETH | -3.45 | +5.29 | +11.15 | -3.19 | +4.97 | +11.44 | +4.37 |

**Gas price: 0.5 gwei**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -12.56 | +4.17 | +10.93 | -12.96 | +3.81 | +11.21 | +0.77 |
| never try | -4.61 | -0.15 | -0.04 | -4.40 | -0.20 | -0.04 | -1.58 |
| current: edge 4, premium 1.3M | -4.61 | +4.17 | +10.93 | -4.40 | +3.81 | +11.21 | +3.52 |
| best linear on the grid | -4.61 | +4.17 | +10.93 | -4.40 | +3.81 | +11.21 | +3.52 |
| current + floor 1 ETH | -4.61 | +4.17 | +10.93 | -4.40 | +3.81 | +11.21 | +3.52 |

**Gas price: 1 gwei**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -26.31 | +2.79 | +10.65 | -27.12 | +2.36 | +10.92 | -4.45 |
| never try | -6.06 | -0.30 | -0.08 | -5.91 | -0.41 | -0.08 | -2.14 |
| current: edge 4, premium 1.3M | -6.06 | +2.79 | +10.65 | -5.91 | +2.36 | +10.92 | +2.46 |
| best linear on the grid | -6.06 | +2.79 | +10.65 | -5.91 | +2.36 | +10.92 | +2.46 |
| current + floor 1 ETH | -6.06 | +2.79 | +10.65 | -5.91 | +2.36 | +10.92 | +2.46 |

**Gas price: 2 gwei**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -53.82 | +0.02 | +10.10 | -55.45 | -0.52 | +10.35 | -14.89 |
| never try | -8.96 | -0.61 | -0.17 | -8.94 | -0.82 | -0.17 | -3.28 |
| current: edge 4, premium 1.3M | -8.96 | -0.61 | +10.10 | -8.94 | -0.82 | +10.35 | +0.19 |
| best linear on the grid | -8.96 | +0.02 | +10.10 | -8.94 | -0.52 | +10.35 | +0.34 |
| current + floor 1 ETH | -8.96 | -0.61 | +10.10 | -8.94 | -0.82 | +10.35 | +0.19 |

**Gas price: 5 gwei**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -136.42 | -8.27 | +8.43 | -140.54 | -9.18 | +8.62 | -46.23 |
| never try | -17.73 | -1.52 | -0.42 | -18.14 | -2.04 | -0.42 | -6.71 |
| current: edge 4, premium 1.3M | -17.73 | -1.52 | +8.43 | -18.14 | -2.04 | +8.62 | -3.73 |
| best linear on the grid | -17.73 | -1.52 | +8.43 | -18.14 | -2.04 | +8.62 | -3.73 |
| current + floor 1 ETH | -17.73 | -1.52 | +8.43 | -18.14 | -2.04 | +8.62 | -3.73 |

### Frame B. A skipped swap is routed to the best Uniswap pool directly (result 0 by definition)

Mean after-gas result per swap against the best Uniswap venue, bps of the trade. Columns: USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean of 6.

**Gas price: row base fee (0.04-0.40 gwei, median 0.06)**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -1.46 | +5.29 | +11.15 | -1.52 | +4.97 | +11.44 | +4.98 |
| current: edge 4, premium 1.3M | -0.65 | +5.29 | +11.15 | -0.53 | +4.97 | +11.44 | +5.28 |
| best linear on the grid | -0.44 | +5.29 | +11.15 | -0.25 | +4.97 | +11.44 | +5.36 |
| current + floor 1 ETH | +0.00 | +5.29 | +11.15 | +0.00 | +4.97 | +11.44 | +5.48 |

**Gas price: 0.5 gwei**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -12.56 | +4.17 | +10.93 | -12.96 | +3.81 | +11.21 | +0.77 |
| current: edge 4, premium 1.3M | +0.00 | +4.17 | +10.93 | +0.00 | +3.81 | +11.21 | +5.02 |
| best linear on the grid | +0.00 | +4.17 | +10.93 | +0.00 | +3.81 | +11.21 | +5.02 |
| current + floor 1 ETH | +0.00 | +4.17 | +10.93 | +0.00 | +3.81 | +11.21 | +5.02 |

**Gas price: 1 gwei**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -26.31 | +2.79 | +10.65 | -27.12 | +2.36 | +10.92 | -4.45 |
| current: edge 4, premium 1.3M | +0.00 | +2.79 | +10.65 | +0.00 | +2.36 | +10.92 | +4.45 |
| best linear on the grid | +0.00 | +2.79 | +10.65 | +0.00 | +2.36 | +10.92 | +4.45 |
| current + floor 1 ETH | +0.00 | +2.79 | +10.65 | +0.00 | +2.36 | +10.92 | +4.45 |

**Gas price: 2 gwei**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -53.82 | +0.02 | +10.10 | -55.45 | -0.52 | +10.35 | -14.89 |
| current: edge 4, premium 1.3M | +0.00 | +0.00 | +10.10 | +0.00 | +0.00 | +10.35 | +3.41 |
| best linear on the grid | +0.00 | +0.00 | +10.10 | +0.00 | +0.00 | +10.35 | +3.41 |
| current + floor 1 ETH | +0.00 | +0.00 | +10.10 | +0.00 | +0.00 | +10.35 | +3.41 |

**Gas price: 5 gwei**

| gate | USDC in $1k | USDC in $10k | USDC in $50k | WETH in $1k | WETH in $10k | WETH in $50k | mean |
|---|---|---|---|---|---|---|---|
| always try (gate open) | -136.42 | -8.27 | +8.43 | -140.54 | -9.18 | +8.62 | -46.23 |
| current: edge 4, premium 1.3M | +0.00 | +0.00 | +8.43 | +0.00 | +0.00 | +8.62 | +2.84 |
| best linear on the grid | +0.00 | +0.00 | +8.43 | +0.00 | +0.00 | +8.62 | +2.84 |
| current + floor 1 ETH | +0.00 | +0.00 | +8.43 | +0.00 | +0.00 | +8.62 | +2.84 |


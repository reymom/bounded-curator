# Vault 2.1 on mainnet: the run

Everything here targets vault 2.1 through `LIVE_TAG=v21`. Vault 2's files (`script/live/aggregator.json`,
`public_swaps.jsonl`, `broadcast/`) are not touched: 2.1 writes `script/live/aggregator_v21.json`,
`script/live/public_swaps_v21.jsonl`, `script/live/aggregator_run_v21.log` and forge's records in
`broadcast-v21/`. The deploy reuses the live `PropAmmReference` (`0xF737...3195`) and `BlockReference`
(`0x7F5f...f024`); `Deploy.s.sol` does not deploy a new block reference when `BLOCK_REFERENCE` is set
(test: `test_fork_deployAggregator_reusesTheGivenBlockReference`).

## The demo gate

The mainnet demo deployment uses a **demo `EDGE_BPS`, not the production 4**, so that small test swaps take the
maker path. The production value, from the measured edge, is `EDGE_BPS=4` (the default; the fork tests cover it).
The gate is `notional * EDGE_BPS / 1e4 >= PREMIUM_GAS * tx.gasprice`, `PREMIUM_GAS` = 1,300,000:

| EDGE_BPS | smallest swap that tries the makers at 0.2 gwei | at 0.35 gwei | at 0.5 gwei |
|----------|------|------|------|
| 4 (production) | 0.65 ETH | 1.14 ETH | 1.63 ETH |
| 500 | 0.0052 ETH (~$8.6) | 0.0091 ETH (~$15) | 0.013 ETH (~$22) |
| 10000 | 0.00026 ETH (~$0.43) | 0.00046 ETH (~$0.75) | 0.00065 ETH (~$1.08) |

With 500, a 1 USD swap does NOT try the makers at 0.2-0.5 gwei (measured on the fork: 303k gas, straight to v3).
For 1 USD swaps use **`EDGE_BPS=10000`** (below). Measured on the fork at 0.12 gwei: `EDGE_BPS=5000` tried the makers
on a 1 USDC swap, `EDGE_BPS=500` did not. `PREMIUM_GAS` (1,300,000) and `SWAP_GAS_RESERVE` (default
`minReadGas + 2,050,000` = 5,805,555) stay at their defaults.

## Before: state of the wallet (read only)

    export LIVE_TAG=v21
    cast balance 0x8dB6f549d141271e8c328836863ED4f94C34Ce9F --rpc-url https://ethereum-rpc.publicnode.com

On 25 Nov: 0.0191 ETH, 3.35 USDC, 0.00172 WETH. The Permit2 and Universal Router allowances (7 days left),
the Permit2 allowances and the BlockReference allowance of vault 2 exist already and are reused; only the two
vault approvals are new. The deposit below is sized to that balance.

## The sequence

Cost columns use the gas measured on the fork rehearsal (below). Spend cap for the whole run: 0.008 ETH.

1. **Deploy** (waits for a base fee <= 0.3 gwei, polling every 12 s, then broadcasts):

       export LIVE_TAG=v21
       python3 script/aggregator_run.py deploy --broadcast --max-base-fee 0.3gwei --tip 0.05gwei --max-fee 0.4gwei \
         --env EDGE_BPS=10000 2>&1 | tee -a script/live/aggregator_run_v21.log

   Gas 9.72M (AggregatorLib 3.97M, the hook 5.64M, initializePool 0.11M; forge's estimate of 13.4M is a limit).
   Cost 0.0019 ETH at 0.2 gwei, 0.0034 at 0.35. It writes `aggregator_v21.json` and prints `v3Config`.
   Check: `AggregatorVaultHook` printed, `v3Config` shows `edgeBps` 10000, `premiumGas` 1300000,
   `swapGasReserve` 5805555, `v3Pool` 0x88e6...5640, and `BlockReference` is 0x7F5f...f024. If the script died
   after broadcasting, `python3 script/aggregator_run.py deployment` rebuilds the file from `broadcast-v21/`.

2. **Read back**: `python3 script/aggregator_run.py deployment` and `info`. Free. Check the pool is in range and
   `v3Config` again; `info` also says whether a recentre is due (expect not).

3. **Approvals** (the vault's two, the rest are skipped when present):

       python3 script/aggregator_run.py approve --max-fee 0.35gwei 2>&1 | tee -a script/live/aggregator_run_v21.log

   Gas 56k + 46k = 0.10M: 0.00002 ETH at 0.2 gwei, 0.00004 at 0.35.

4. **Deposit** (the wallet holds about 3.3 USDC; the swaps need 1 USDC and 0.0006 WETH to alternate):

       python3 script/aggregator_run.py deposit --usdc 1.5 --weth 0.0009 --max-fee 0.35gwei 2>&1 | tee -a script/live/aggregator_run_v21.log

   Gas 362k: 0.00007 at 0.2, 0.00013 at 0.35. Check: `shares` > 0, `info` shows the vault holds about 1.5 USDC
   and 0.0009 WETH.

5. **Recentre** only if `info` says DUE (it does not on a fresh pool):
   `python3 script/aggregator_run.py recenter --route titan --max-fee 0.35gwei` (a Titan bundle, costs nothing until
   included; about 3M gas limit, see vault 2's log for the gas it took).

6. **Swaps** (public mempool, Universal Router, gas limit from `eth_estimateGas`, alternating USDC in / WETH in):

       python3 script/public_swaps.py run --n 6 --usdc-in 1 --weth-in 0.0006 --max-fee 0.35gwei --max-spend 0.0035 \
         2>&1 | tee -a script/live/aggregator_run_v21.log

   The limit is the node's estimate (about 6.43M, it carries the reserve; only gas used is paid). The balance check
   needs limit x max fee in the wallet (6.43M x 0.35 gwei = 0.0023 ETH) at send time. Gas used per swap, measured
   on the fork: gate skipped (v3 only) 0.30M; makers tried and stale, then v3: 0.91M; makers fresh and filling:
   1.88M (fork test). That is, per swap, 0.00006 / 0.00018 / 0.00038 ETH at 0.2 gwei and 0.00010 / 0.00032 /
   0.00066 at 0.35. `--max-spend` stops the run once it has spent 0.0035 ETH. Every swap is logged in
   `public_swaps_v21.jsonl` with the estimate, the gas used, which path filled (`path`: makers, v3 or v4), `v3_quote`
   and `vs_v3_quote_bps` (never below 0 if the claim holds).

7. **Verify** each swap (hash printed by step 6, also in the jsonl):

       python3 script/aggregator_run.py verify <tx hash> 2>&1 | tee -a script/live/aggregator_run_v21.log

   Reports the builder, the makers' updates placed before the transaction, the `PathFilled` path (makers, v3 or
   v4), the v3 quote for the whole input, the output against it, and the Uniswap hookless pool for comparison.
   Check: output >= the v3 quote; on `makers` the five makers' updates sit before the swap in the block.
   After the last one, `info`: the vault's `usdc`/`weth` should only have changed by the LPs' 1 bp share and
   the dust the fresh path sold to makers.

## Total, whole run (deploy, approvals, deposit, 6 swaps)

| | gas | 0.2 gwei | 0.35 gwei | 0.5 gwei |
|-|-----|---------|-----------|----------|
| setup (steps 1, 3, 4) | 10.18M | 0.0020 | 0.0036 | 0.0051 |
| 6 swaps, all gated off (v3 only) | 1.8M | 0.0004 | 0.0006 | 0.0009 |
| 6 swaps, all tried and stale | 5.5M | 0.0011 | 0.0019 | 0.0027 |
| 6 swaps, all filled by makers (worst) | 11.3M | 0.0023 | 0.0040 | 0.0057 |
| **worst case in total** | 21.5M | **0.0043** | **0.0075** | 0.0108 |

At 0.5 gwei the worst case is over 0.008 ETH, so the commands above cap the fee at 0.35 gwei (the effective
price is base fee + tip, the swaps tip 0.1 gwei, so they wait for a base fee under 0.25 gwei) and the swaps stop at
`--max-spend`.

## Rehearsal (anvil fork, no keystore)

    anvil --fork-url https://ethereum-rpc.publicnode.com --port 8546 --block-base-fee-per-gas 250000000
    export LIVE_RPC=http://127.0.0.1:8546 LIVE_TAG=v21 LIVE_PRIVATE_KEY=<an anvil key> \
           LIVE_DIR=/some/scratch/live LIVE_BROADCAST_DIR=/some/scratch/bc
    python3 script/aggregator_run.py deploy --broadcast --max-base-fee 5gwei --env EDGE_BPS=10000

With `LIVE_RPC` set no other node is read or written, and `LIVE_PRIVATE_KEY` replaces the keystore. Never set
either on the night.

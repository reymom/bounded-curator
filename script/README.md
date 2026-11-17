# Scripts

## `demo/`

The vault in three scenes on forks of mainnet, printed as text: `./script/demo/run.sh`. See
`demo/README.md`.

## `fetch_fixture.py`

Captures Titan's state overrides for the block being built and writes a fixture for the fork tests.
Python 3 with `requests`; public endpoints only.

```
python3 script/fetch_fixture.py
```

## `scan_mined_state.py`

For each block given, takes every venue's two-sided 1 WETH quote with an `eth_call` at that block
(the state after it, its own number and timestamp) and applies the reference's aggregation. Needs an
archive RPC. `scans/` holds two runs.

```
python3 script/scan_mined_state.py --from 26341801 --to 26349001 --count 60 --out day.json
python3 script/scan_mined_state.py --from 26300351 --to 26301247 --step 8 --out hour.json
```

## `Deploy.s.sol`

Deploys the price reference (five router venues), the vault hook at a mined CREATE2 address, and its
USDC/WETH 0.05% pool on a local fork of mainnet. The pool starts at Uniswap v3's price unless
`INIT_SQRT_PRICE_X96` is set. The script refuses any chain id but 31337, so the fork has to be started
with that id. Anvil's first account is unlocked; no key is involved.

```
anvil --fork-url <archive or full mainnet RPC> --chain-id 31337
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --unlocked \
  --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
```

The sender becomes owner of the hook, and curator unless `CURATOR` is set. The reference has no
owner: its venues and parameters are the ones it is deployed with. The
caps (`DEVIATION_CEILING_BPS`, `SHORTFALL_CEILING_BPS`, …) and the venue list (`VENUES`,
comma-separated) have defaults in the script and environment overrides.

On a plain fork the venues hold the previous block's state and refuse to quote, so a rebalance is
refused with `NoReference` until their state is fresh; deposits, swaps and withdrawals work.

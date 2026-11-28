#!/usr/bin/env bash
# The USDC/cbBTC mainnet sequence: the second pair's stack, its FlashProbe, a $1,000 cbBTC-in round trip.
#
#     script/probe/cbbtc_mainnet.sh <step>        steps in order: deploy probe buy fund run verify sweep
#
# Each step is one command, so it can be run, checked and, if it fails, run again by itself. A step that
# sends transactions does so only when it is run: read this file first. The wallet is the project keystore
# (never read here); with LIVE_RPC and LIVE_PRIVATE_KEY set, the same steps run on an anvil fork.
# Budget: base fee at most 0.1 gwei (the deploy waits for it), max fee 0.2 gwei, tip 0.02 gwei for the
# plain transactions and 0.05 for the bundle. Expected: about 0.0015 ETH of gas and a round-trip loss of
# about $1.3 to $2.3 (see script/README.md, "USDC/cbBTC on mainnet").
set -euo pipefail
cd "$(dirname "$0")/../.."

export LIVE_TAG=cbbtc
LIVE_DIR="${LIVE_DIR:-script/live}"
SEND="python3 script/probe/send_flash_probe.py"
PAIR="--pair usdc-cbbtc"
MAX_FEE=0.2gwei
TIP=0.02gwei
# The libraries already on mainnet (the final hook's); forge links them and does not deploy them.
LIBS=(
  --libraries src/libraries/AggregatorLib.sol:AggregatorLib:0xb4B46C50E6285752363B1D960a64295ED8bf6ce8
  --libraries src/libraries/PositionLib.sol:PositionLib:0xe3b2B50D359eCeCC5C12E7307f313d9D95b806B7
  --libraries src/libraries/RebalanceLib.sol:RebalanceLib:0xCF98170ad8A4042cA0d6Ef80dd5BF7906a11364F
  --libraries src/libraries/RecenterLib.sol:RecenterLib:0x21C363E9345FF09b6B763395563A89bD5F30C0d1
)
hook() { python3 -c "import json;print(json.load(open('$LIVE_DIR/aggregator_cbbtc.json'))['AggregatorVaultHook'])"; }
probe() { cat "$LIVE_DIR/cbbtc_probe.txt"; }

case "${1:-}" in
  deploy)  # four transactions, about 10.03M gas; waits for a base fee of at most 0.1 gwei
    python3 script/aggregator_run.py deploy --broadcast --max-base-fee 0.1gwei --tip $TIP --max-fee $MAX_FEE \
      --env PAIR=USDC_CBBTC "${LIBS[@]}" 2>&1 | tee -a "$LIVE_DIR/aggregator_run_cbbtc.log" ;;
  probe)   # about 1.67M gas
    mkdir -p "$LIVE_DIR"
    $SEND deploy $PAIR --hook "$(hook)" --broadcast --tip $TIP --max-fee $MAX_FEE | tee "$LIVE_DIR/cbbtc_probe.log"
    grep -o 'Deployed to: 0x[0-9a-fA-F]*' "$LIVE_DIR/cbbtc_probe.log" | cut -d' ' -f3 > "$LIVE_DIR/cbbtc_probe.txt"
    echo "probe: $(probe)" ;;
  buy)     # the wallet's USDC and WETH for cbBTC on Uniswap v3: two approvals and one multicall
    $SEND buy-base $PAIR --weth 0.0014 --broadcast --tip $TIP --max-fee $MAX_FEE ;;
  fund)    # the loss budget: 0.00007 cbBTC (7,000 raw), 1.5 times the worst shortfall measured on forks (4,729 raw)
    $SEND fund $PAIR --probe "$(probe)" --token base --amount 0.00007 --broadcast --tip $TIP --max-fee $MAX_FEE ;;
  run)     # a Titan bundle, retried block after block; only an included transaction pays gas
    $SEND run $PAIR --probe "$(probe)" --size-usd 1000 --dir cbbtc-in --max-loss-usd 3.5 --max-fee $MAX_FEE --tip 0.05gwei ;;
  verify)  # needs the transaction hash of the run
    $SEND verify "${2:?usage: cbbtc_mainnet.sh verify <tx hash>}" ;;
  sweep)   # what is left of the funding, back to the wallet
    $SEND sweep $PAIR --probe "$(probe)" --broadcast --tip $TIP --max-fee $MAX_FEE ;;
  *) sed -n 2,12p "$0"; exit 1 ;;
esac

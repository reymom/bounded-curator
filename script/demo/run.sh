#!/usr/bin/env bash
# The vault in three scenes on forks of mainnet. Nothing is broadcast. See script/demo/README.md.
#
#   ./script/demo/run.sh        all three scenes
#   ./script/demo/run.sh 2      one scene (1, 2 or 3)
set -uo pipefail
cd "$(dirname "$0")/../.."

command -v forge >/dev/null || { echo "forge not found: install Foundry (https://getfoundry.sh)" >&2; exit 1; }
[ -f lib/forge-std/src/Script.sol ] || git submodule update --init --recursive || exit 1

export SCENE="${1:-${SCENE:-0}}"
attempts="${DEMO_ATTEMPTS:-6}"

echo "Building, then running on forked state. A first run compiles and fetches the pinned" >&2
echo "blocks from the RPC endpoint, which takes a few minutes; later runs take seconds." >&2

for attempt in $(seq 1 "$attempts"); do
    if output="$(forge script script/demo/Demo.s.sol --tc Demo 2>&1)"; then
        # Only what the scenes print: the lines after forge's log header, without its indent.
        printf '%s\n' "$output" | sed -n '/^== Logs ==$/,$p' | sed -e '1d' -e 's/^  //' -e 's/ *$//' \
            | grep -v '^If you wish to simulate'
        exit 0
    fi
    # The public endpoint rate-limits. What a failed run fetched is cached, so the next gets further.
    echo "attempt $attempt of $attempts did not complete; trying again" >&2
    sleep 2
done

printf '%s\n' "$output" | tail -n 40 >&2
echo "The demo did not complete. With a cold cache the default public RPC can refuse requests" >&2
echo "(HTTP 429): run it again, or set MAINNET_RPC_URL to an archive endpoint." >&2
exit 1

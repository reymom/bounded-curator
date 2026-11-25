#!/usr/bin/env python3
"""Capture Titan fixtures at an interval, for the scorecard (test/Scorecard.fork.t.sol).

    python3 script/scorecard_capture.py --every 5 --hours 12
    python3 script/scorecard_capture.py --every 5 --count 6          # a short batch

Each fixture is what `fetch_fixture.py` writes: Titan's state overrides for the block it is building,
the makers' fresh state that a builder expected for that block. It goes to
test/fixtures/scorecard/titan_<block>.json. `index.json` there lists every capture (block, slot, time,
size). A block already captured is not written twice.

The raw files are about 30 KB each, so they are committed with the index; if a run produces files over
1 MB each, keep them out of git and commit the index only.

Read-only, public endpoints, no keys. Titan and the RPC are retried with backoff.
"""

import argparse
import json
import os
import sys
import time

import requests

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fetch_fixture as ff  # noqa: E402

OUT_DIR = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "test", "fixtures", "scorecard"))


def capture_retry(rpc_url, attempts=5):
    last = None
    for i in range(attempts):
        try:
            return ff.capture(rpc_url)
        except (requests.RequestException, RuntimeError, ValueError, KeyError) as e:
            last = e
            time.sleep(2 * (i + 1))
    print(f"capture failed: {last}", file=sys.stderr)
    return None


def load_index(path):
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    return []


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--every", type=float, default=5, help="minutes between captures")
    ap.add_argument("--hours", type=float, default=None, help="stop after this many hours")
    ap.add_argument("--count", type=int, default=None, help="stop after this many new fixtures")
    ap.add_argument("--rpc", default=os.environ.get("MAINNET_RPC_URL", ff.DEFAULT_RPC))
    ap.add_argument("--out-dir", default=OUT_DIR)
    args = ap.parse_args()
    if args.hours is None and args.count is None:
        ap.error("give --hours or --count")

    os.makedirs(args.out_dir, exist_ok=True)
    index_path = os.path.join(args.out_dir, "index.json")
    index = load_index(index_path)
    seen = {e["targetBlock"] for e in index}
    start = time.time()
    deadline = start + args.hours * 3600 if args.hours else float("inf")
    new = 0
    next_at = start
    while time.time() <= deadline and (args.count is None or new < args.count):
        fixture = capture_retry(args.rpc)
        if fixture and fixture["targetBlock"] not in seen:
            name = f"titan_{fixture['targetBlock']}.json"
            path = os.path.join(args.out_dir, name)
            with open(path, "w") as f:
                json.dump(fixture, f, indent=1)
                f.write("\n")
            index.append(
                {
                    "file": name,
                    "targetBlock": fixture["targetBlock"],
                    "forkBlock": fixture["forkBlock"],
                    "targetSlot": fixture["targetSlot"],
                    "targetTime": fixture["targetTime"],
                    "forkBaseFee": fixture["forkBaseFee"],
                    "capturedAt": fixture["capturedAt"],
                    "makers": len(fixture["makers"]),
                    "bytes": os.path.getsize(path),
                }
            )
            index.sort(key=lambda e: e["targetBlock"])
            with open(index_path, "w") as f:
                json.dump(index, f, indent=1)
                f.write("\n")
            seen.add(fixture["targetBlock"])
            new += 1
            print(f"{name}: {os.path.getsize(path)} bytes ({new} new, {len(index)} in index)", flush=True)
        elif fixture:
            print(f"block {fixture['targetBlock']} already captured", flush=True)
        if args.count is not None and new >= args.count:
            break
        next_at += args.every * 60
        pause = next_at - time.time()
        if pause > 0:
            if time.time() + pause > deadline:
                break
            time.sleep(pause)


if __name__ == "__main__":
    main()

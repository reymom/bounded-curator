#!/usr/bin/env python3
"""Run the scorecard fork test over every captured fixture and collect its rows.

    python3 script/scorecard_run.py                       # every fixture in test/fixtures/scorecard not yet in rows.jsonl
    python3 script/scorecard_run.py --rpc https://...     # fork endpoint (default MAINNET_RPC_URL, else foundry.toml's "mainnet")
    python3 script/scorecard_run.py --only titan_26493985.json

One `forge test --match-contract ScorecardForkTest` per fixture, with SCORECARD_FIXTURE set; the rows
(`SCOREROW {json}` lines) are appended to test/fixtures/scorecard/rows.jsonl. A fixture already in the file
is skipped, so the run resumes. A public endpoint that answers 429 is retried after a pause: the fork cache
keeps what each attempt fetched, so the next attempt gets further. Read-only: forks only, nothing is sent.
"""

import argparse
import glob
import json
import os
import re
import subprocess
import sys
import time

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
DIR = os.path.join(ROOT, "test", "fixtures", "scorecard")


def done_blocks(rows_path):
    seen = set()
    if os.path.exists(rows_path):
        with open(rows_path) as f:
            for line in f:
                if line.strip():
                    seen.add(json.loads(line)["targetBlock"])
    return seen


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rpc", default=None)
    ap.add_argument("--only", default=None)
    ap.add_argument("--attempts", type=int, default=6)
    ap.add_argument("--pause", type=int, default=30, help="seconds between attempts after a failed one")
    ap.add_argument("--cups", type=int, default=25, help="forge --compute-units-per-second, kept low for public nodes")
    args = ap.parse_args()

    rows_path = os.path.join(DIR, "rows.jsonl")
    seen = done_blocks(rows_path)
    files = sorted(glob.glob(os.path.join(DIR, "titan_*.json")))
    if args.only:
        files = [f for f in files if os.path.basename(f) == args.only]
    env = dict(os.environ)
    if args.rpc:
        env["MAINNET_RPC_URL"] = args.rpc
    failed = []
    for path in files:
        block = int(re.search(r"titan_(\d+)\.json", path).group(1))
        if block in seen:
            continue
        env["SCORECARD_FIXTURE"] = os.path.relpath(path, ROOT)
        rows = []
        for attempt in range(1, args.attempts + 1):
            p = subprocess.run(
                ["forge", "test", "--match-contract", "ScorecardForkTest", "-vv", "--compute-units-per-second", str(args.cups)],
                cwd=ROOT, env=env, capture_output=True, text=True,
            )
            rows = [json.loads(l.split("SCOREROW ", 1)[1]) for l in p.stdout.splitlines() if "SCOREROW " in l]
            if len(rows) == 6:
                break
            tail = (p.stdout + p.stderr).strip().splitlines()[-3:]
            print(f"{os.path.basename(path)} attempt {attempt}: {len(rows)} rows; {' | '.join(t[:200] for t in tail)}", file=sys.stderr)
            time.sleep(args.pause)
        if len(rows) == 6:
            with open(rows_path, "a") as f:
                for r in rows:
                    f.write(json.dumps(r, separators=(",", ":")) + "\n")
            print(f"{os.path.basename(path)}: 6 rows", flush=True)
        else:
            failed.append(os.path.basename(path))
    if failed:
        print("no rows for: " + ", ".join(failed), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Aggregate pi.nvim startup-bench runs (scripts/bench/startup.lua) into one table.

Usage: python3 scripts/bench/aggregate.py <run-dir> [<run-dir> ...]

Each run directory is searched for `run-*.json` (the single JSON line
`startup.lua` prints on stdout per run) and the sibling `run-*.err` (its stderr,
printed only when a run produced no usable line). Phases missing from a run are
`null` and are excluded from that phase's statistics instead of being counted as
zero — an absent phase and a fast phase must never look alike. `n` says how many
runs actually reported the phase.

Exit code: 0 when at least one run produced a usable measurement, 1 otherwise.
"""

import glob
import json
import os
import statistics
import sys

# (json path, indented label). Order defines the printed order — same order as
# the per-run table on stderr, so the two can be read side by side.
PHASES = (
    (("prompt_ms",), "prompt (t0 -> focus)"),
    (("ready_ms",), "ready (t0 -> state)"),
    (("module_load_ms",), "module_load (require pi*)"),
    (("setup_ms",), "setup (pi.setup)"),
    (("rebuild_ms",), "  rebuild (subsessions)"),
    (("get_or_create_ms",), "get_or_create"),
    (("spawn_ms",), "  spawn (Rpc:start)"),
    (("chat_new_ms",), "  chat_new (Chat.new)"),
    (("rpc", "get_state_ms"), "rpc get_state"),
    (("rpc", "get_commands_ms"), "rpc get_commands"),
    (("rpc", "get_available_models_ms"), "rpc get_available_models"),
)


def dig(row, path):
    cur = row
    for key in path:
        if not isinstance(cur, dict):
            return None
        cur = cur.get(key)
    return cur if isinstance(cur, (int, float)) else None


def load_run(path):
    """The last stdout line that parses as our summary object, or None."""
    found = None
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if not line.startswith("{"):
                    continue
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict) and "prompt_ms" in row and "ready_ms" in row:
                    found = row
    except OSError:
        return None
    return found


def report_failure(json_path):
    err_path = json_path[: -len(".json")] + ".err"
    print(f"run FAILED (no summary line): {os.path.basename(json_path)}", file=sys.stderr)
    if os.path.exists(err_path):
        with open(err_path, encoding="utf-8", errors="replace") as fh:
            tail = fh.read().strip().splitlines()[-15:]
        for line in tail:
            print(f"    {line}", file=sys.stderr)


def main(argv):
    dirs = argv[1:] or ["."]
    files = []
    for directory in dirs:
        files.extend(sorted(glob.glob(os.path.join(directory, "run-*.json"))))
    if not files:
        print(f"aggregate: no run-*.json under {' '.join(dirs)}", file=sys.stderr)
        return 1

    rows = []
    for path in files:
        row = load_run(path)
        if row is None:
            report_failure(path)
        else:
            rows.append(row)

    if not rows:
        print(f"aggregate: all {len(files)} run(s) failed", file=sys.stderr)
        return 1

    print(f"pi.nvim startup bench — {len(rows)} of {len(files)} run(s) measured (ms)")
    print(f"  {'phase':<30} {'min':>8} {'median':>8} {'max':>8} {'n':>3}")
    print(f"  {'-' * 30} {'-' * 8} {'-' * 8} {'-' * 8} {'-' * 3}")
    for path, label in PHASES:
        values = [v for v in (dig(row, path) for row in rows) if v is not None]
        if not values:
            print(f"  {label:<30} {'-':>8} {'-':>8} {'-':>8} {0:>3}")
            continue
        print(f"  {label:<30} {min(values):8.1f} {statistics.median(values):8.1f} {max(values):8.1f} {len(values):3d}")
    print("  (- = phase absent in every run; n = runs that reported it)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

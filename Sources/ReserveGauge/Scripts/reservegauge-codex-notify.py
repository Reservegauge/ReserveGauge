#!/usr/bin/env python3
"""
ReserveGauge Codex notify wrapper.

Codex calls its configured `notify` program with a single JSON argument when a
turn finishes. ReserveGauge sets `notify = ["<this script>"]` so it can record
that Codex finished, then forwards to whatever notify program was configured
before (e.g. a Computer Use client) so the user's existing behaviour is kept.

The previous notify argv is read from a sidecar JSON in ReserveGauge storage:
    <AppSupport>/ReserveGauge/codex-prev-notify.json  ->  {"argv": [...]}

Design rules:
  - Never crash Codex: all work is wrapped in try/except and we exit 0.
  - Forward ALL args to the previous program unchanged.
"""

import json
import os
import sys
import time
import tempfile
import subprocess

HOME = os.path.expanduser("~")
BASE = os.path.join(HOME, "Library", "Application Support", "ReserveGauge")
ACTIVITY = os.path.join(BASE, "activity")
PREV = os.path.join(BASE, "codex-prev-notify.json")


def write_done():
    os.makedirs(ACTIVITY, exist_ok=True)
    path = os.path.join(ACTIVITY, "codex.json")
    payload = {"state": "done", "ts": time.time()}
    tmp = None
    try:
        # Unique, private temporary files keep concurrent hooks independent.
        # The same-directory replacement is atomic, as in the status-line bridge.
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=os.path.dirname(path),
                                         prefix=os.path.basename(path) + ".", suffix=".tmp", delete=False) as f:
            tmp = f.name
            json.dump(payload, f)
        os.replace(tmp, path)
    finally:
        if tmp is not None:
            try:
                os.unlink(tmp)
            except FileNotFoundError:
                pass  # replacement succeeded; never unlink another writer's file


def forward_previous():
    """Run the previously configured notify program, forwarding all args."""
    try:
        with open(PREV, "r", encoding="utf-8") as f:
            argv = json.load(f).get("argv")
    except Exception:
        return
    if not argv or not isinstance(argv, list):
        return
    try:
        subprocess.run(list(argv) + sys.argv[1:], check=False)
    except Exception:
        pass


def main():
    try:
        write_done()
    except Exception:
        pass
    forward_previous()


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
    sys.exit(0)

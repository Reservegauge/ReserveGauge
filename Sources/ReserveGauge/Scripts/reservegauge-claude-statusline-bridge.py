#!/usr/bin/env python3
"""
ReserveGauge Claude Code status-line bridge.

Claude Code invokes the configured statusLine command on each render, passing a
JSON document on stdin. This bridge extracts only metadata and rate-limit fields,
appends a privacy-safe usage snapshot to ReserveGauge local storage, and (if a
previous statusLine command was wrapped) forwards the same stdin to it and prints
its output so the user's existing status line is preserved.

Design rules:
  - Never write transcript contents.
  - Never store the raw payload by default.
  - Never crash Claude Code's status line: all work is wrapped in try/except and
    failures are logged locally, then we exit 0 with (at most) a minimal line.
  - Time out a wrapped previous command so a hang cannot stall the status line.
"""

import json
import os
import sys
import uuid
import subprocess
import fcntl
import time
import math
import tempfile
from contextlib import contextmanager
from datetime import datetime, timezone

HOME = os.path.expanduser("~")
BASE = os.path.join(HOME, "Library", "Application Support", "ReserveGauge")
SNAPSHOTS = os.path.join(BASE, "snapshots.ndjson")
META = os.path.join(BASE, "claude-meta.json")
LOG = os.path.join(BASE, "logs", "bridge.log")
PREV = os.path.join(BASE, "claude-prev-statusline.json")

PREV_TIMEOUT_SECONDS = 3.0


# RESERVEGAUGE_SNAPSHOT_LOCK_V1: the app checks copied bridges before pruning.
@contextmanager
def snapshot_lock():
    """Share the app's stable sidecar lock; never stall Claude's status line."""
    fd = os.open(SNAPSHOTS + ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        deadline = time.monotonic() + 0.25
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except (BlockingIOError, InterruptedError):
                if time.monotonic() >= deadline:
                    raise TimeoutError("snapshot store busy")
                time.sleep(0.01)
        yield
    finally:
        # close releases the lock even if encoding/writing failed. Never unlink:
        # another writer may already be waiting on this exact lock inode.
        os.close(fd)


def log(msg):
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write("[%s] %s\n" % (datetime.now().isoformat(timespec="seconds"), msg))
    except Exception:
        pass


def iso(value):
    """Normalise a reset timestamp to ISO-8601, or return None."""
    if value is None:
        return None
    if isinstance(value, (int, float)):
        secs = value / 1000.0 if value > 5_000_000_000 else value
        return datetime.fromtimestamp(secs, tz=timezone.utc).isoformat()
    if isinstance(value, str) and value:
        return value  # assume already ISO-8601
    return None


def session_fields(payload):
    """Optional settings cannot make an otherwise valid quota unreadable."""
    model = payload.get("model")
    model = model if isinstance(model, dict) else {}
    effort = payload.get("effort")
    effort = effort if isinstance(effort, dict) else {}
    thinking = payload.get("thinking")
    thinking = thinking if isinstance(thinking, dict) else {}
    level = effort.get("level")
    return {
        "modelId": model.get("id") if isinstance(model.get("id"), str) else None,
        "modelDisplayName": model.get("display_name") if isinstance(model.get("display_name"), str) else None,
        "effortLevel": level if level in ("low", "medium", "high", "xhigh", "max") else None,
        "thinkingEnabled": thinking.get("enabled") if isinstance(thinking.get("enabled"), bool) else None,
        "speedMode": ("fast" if payload["fast_mode"] else "standard")
            if isinstance(payload.get("fast_mode"), bool) else None,
    }


def snapshot(window_kind, duration_mins, used, resets_at, payload):
    if isinstance(used, bool):
        raise ValueError("boolean is not a usage percentage")
    used = float(used)
    if not math.isfinite(used):
        raise ValueError("usage percentage must be finite")
    used = max(0.0, min(100.0, used))
    at = datetime.now(tz=timezone.utc).replace(microsecond=0).isoformat()
    return {
        "id": str(uuid.uuid4()),
        "provider": "claude",
        "timestamp": at,
        "windowKind": window_kind,
        "usedPercent": used,
        "remainingPercent": max(0.0, 100.0 - used),
        "resetAt": iso(resets_at),
        "windowDurationMins": duration_mins,
        "limitId": "claude-" + window_kind,
        "limitName": window_kind,
        **session_fields(payload),
        "metadataSource": "claude.statusline",
        "metadataAt": at,
        "planType": None,
        "rateLimitReachedType": None,
        "source": "claude.statusline",
        "sourceConfidence": "high",
    }


def write_snapshots(payload):
    rl = payload.get("rate_limits") or {}
    rows = []

    for field, kind, minutes in (("five_hour", "fiveHour", 300), ("seven_day", "sevenDay", 10080)):
        window = rl.get(field)
        if not isinstance(window, dict) or window.get("used_percentage") is None:
            continue
        try:
            rows.append(snapshot(kind, minutes, window["used_percentage"], window.get("resets_at"), payload))
        except (ValueError, TypeError, OverflowError):
            # A malformed window must not hide another valid allowance reading.
            continue

    if not rows:
        return 0

    os.makedirs(BASE, exist_ok=True)
    with snapshot_lock():
        # Open after locking; opening earlier can append to the old, unlinked
        # inode after the app atomically compacts the file. Close/flush before unlock.
        with open(SNAPSHOTS, "a", encoding="utf-8") as f:
            for row in rows:
                f.write(json.dumps(row) + "\n")
    return len(rows)


def write_meta(payload):
    """Persist the CURRENT model/effort/thinking on every render, even when no
    rate_limits are present, so the app always reflects the live settings (and
    can adjust the forecast when you change effort). Overwrites, doesn't append."""
    meta = {
        **session_fields(payload),
        "capturedAt": datetime.now(tz=timezone.utc).replace(microsecond=0).isoformat(),
        "metadataSource": "claude.statusline",
    }
    # Nothing useful to record (e.g. empty payload) — leave the last value intact.
    if not (meta["modelId"] or meta["modelDisplayName"] or meta["effortLevel"]
            or meta["thinkingEnabled"] is not None or meta["speedMode"] is not None):
        return
    os.makedirs(BASE, exist_ok=True)
    tmp = None
    try:
        # Concurrent status lines must never share/truncate a temporary file.
        # Keep it beside META so replacement remains atomic on the same volume.
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=os.path.dirname(META),
                                         prefix=os.path.basename(META) + ".", suffix=".tmp", delete=False) as f:
            tmp = f.name
            json.dump(meta, f)
        os.replace(tmp, META)
    finally:
        if tmp is not None:
            try:
                os.unlink(tmp)
            except FileNotFoundError:
                pass  # successfully replaced; never remove another writer's file


def forward_previous(raw_stdin):
    """If a previous statusLine command was wrapped, run it and return its stdout."""
    try:
        with open(PREV, "r", encoding="utf-8") as f:
            command = json.load(f).get("command")
    except Exception:
        return None
    if not command:
        return None
    try:
        result = subprocess.run(
            command, shell=True, input=raw_stdin,
            capture_output=True, text=True, timeout=PREV_TIMEOUT_SECONDS,
        )
        return result.stdout
    except Exception as exc:
        log("previous command failed: %s" % type(exc).__name__)
        return None


def minimal_line(payload):
    """A short status line (model + reserve) shown when no previous command was wrapped."""
    model = (payload.get("model") or {}).get("display_name") or ""
    rl = payload.get("rate_limits") or {}
    parts = []
    if model:
        parts.append(model)
    fh = rl.get("five_hour") or {}
    if isinstance(fh.get("used_percentage"), (int, float)):
        parts.append("5h %d%%" % round(100 - fh["used_percentage"]))
    sd = rl.get("seven_day") or {}
    if isinstance(sd.get("used_percentage"), (int, float)):
        parts.append("7d %d%%" % round(100 - sd["used_percentage"]))
    return " · ".join(parts)


def main():
    raw = ""
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
    except Exception as exc:
        log("stdin parse failed: %s" % type(exc).__name__)
        payload = {}

    # Diagnostic: one privacy-safe line per render, so we can confirm which
    # surfaces actually invoke the status line and whether rate_limits arrive.
    try:
        rl = payload.get("rate_limits") or {}
        model = (payload.get("model") or {}).get("display_name") or "?"
        effort = (payload.get("effort") or {}).get("level") or "?"
        if isinstance(rl, dict) and rl:
            def pct(w):
                v = (rl.get(w) or {}).get("used_percentage")
                return "%d%%" % v if isinstance(v, (int, float)) else "-"
            rlsummary = "5h=%s 7d=%s" % (pct("five_hour"), pct("seven_day"))
        else:
            rlsummary = "absent"
        log("render: model=%s effort=%s rate_limits=%s" % (model, effort, rlsummary))
    except Exception:
        pass

    try:
        n = write_snapshots(payload)
        if n:
            log("wrote %d snapshot(s)" % n)
    except Exception as exc:
        log("write failed: %s" % type(exc).__name__)

    try:
        write_meta(payload)
    except Exception as exc:
        log("meta write failed: %s" % type(exc).__name__)

    forwarded = forward_previous(raw)
    if forwarded is not None:
        sys.stdout.write(forwarded)
    else:
        # No wrapped command: show a short reserve line instead of going blank.
        try:
            sys.stdout.write(minimal_line(payload))
        except Exception:
            pass

    sys.exit(0)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        # Absolute last resort: never break the status line.
        sys.exit(0)
